现在我对所有测试案例有了完整了解。以下是针对每个 benchmark 的详细编译器优化策略，总体架构为「通用优化流水线 + 各案例专项优化」。

---

# 完整编译器优化指南（SysY → AArch64，目标 -O3 性能）

---

## 一、通用优化流水线（所有案例必须实现）

### 1.1 前端：常量折叠与传播

`const int N = 1024` 这类常量必须在编译期全局替换，使后续优化可见确定值。例如 `mm` 中 `A[i*N + j]` 里的 `N`、`sort` 中的 `base = 16`、`conv2d` 中的 `KSIZE = 5`，这些常量驱动了极其重要的后续强度规约。

```
// 常量传播后:
A[i][j] → base address + (i*1024 + j)*4   → 后端可用 LSL #12
base = 16 → getNumPos 中所有 /base → LSR #4, %base → AND #15
KSIZE = 5 → conv2d 中所有 KSIZE*KSIZE=25, KSIZE/2=2 直接折叠
```

### 1.2 中端：函数内联（最高优先级）

以下函数**必须**被激进内联，否则调用开销主导运行时：

| 函数 | 所在案例 | 调用热度 | 内联收益 |
|---|---|---|---|
| `idx(r,c,n)` | conv2d | 最内层每元素 | 消除3参数调用，暴露 r*n+c 给后续优化 |
| `getNumPos(num, pos)` | sort | 每个元素 4+ 次 | 暴露除以16→shift，消除循环 |
| `_and/_xor/_or/_not` | crc/huffman | 每运算 | 暴露位模拟循环给后续优化 |
| `rotl1/rotl5/rotl30` | crypto | MD5/SHA1内层 | 暴露 *2→LSL, %2→AND |
| `hash(k)` | shuffle | 每次insert/reduce | 暴露 k%hashmod |
| `multiply(a,b)` | fft | fft 内层 | 暴露递归模乘结构 |
| `memmove` | fft | 每层递归 | 转为直接循环/连续store |
| `rotlN/rotrN` | huffman | read_bits 内层 | 暴露 *2^n → LSL #n, /2^n → LSR #n |

### 1.3 中端：强度规约（Strength Reduction）

这是本题测试集中**收益最高**的单项优化。

**幂次2的除法/取模 → 移位/掩码**（适用于 sort, huffman, crypto, h-9, crc）：

```
x / 2   → ASR  x, #1   (有符号) 或 LSR x, #1 (无符号)
x % 2   → AND  x, #1
x / 16  → ASR  x, #4   (sort 中 base=16 是常量!)
x % 16  → AND  x, #15
x / 256 → ASR  x, #8   (crc 中 rotr8)
x * 2   → LSL  x, #1
x * 32  → LSL  x, #5
x * 1073741824 → LSL  x, #30
x % 1073741824 → AND  x, #0x3FFFFFFF
```

**非幂次2常量除法 → 乘法魔数**（适用于 many_mat_cal 的 `/3`，h-9 的 `/10007`，crc 的 `% 19260817` 等）：

对于 `x / C`（C 为常量），使用 Hacker's Delight 方法：
```
// x / 3 → (x * magic + rounding) >> shift
// magic for /3 on 32-bit: 0x55555556, shift 32
SMULL  x_tmp, w_x, w_magic
ASR    x_tmp, x_tmp, #32+shift  
// 比 SDIV 快 3-5 倍
```
对 `x % C`：利用 `x % C = x - C * (x/C)`，替换 `SDIV + MSUB`。

**数组下标线性化：消除循环内乘法**（Loop Induction Variable Strength Reduction）：

```c
// 原始: 每次迭代计算 i*N + j
while (j < n) { C[i*N + j] = ...; j = j+1; }

// 变换后: 用指针增量替代，彻底消除乘法
int *Ci = &C[i*N];  // 这个乘法只在 i-loop 每轮做一次
while (j < n) { Ci[j] = ...; j = j+1; }
// 再进一步: Ci_ptr 从 &C[i*N+0] 开始，每轮 Ci_ptr += 1，用 LDR/STR [ptr], #4 的后增量寻址
```

对二维数组 `A[N][N]`（N=1024）：`A[i][k]` 的地址 = `A_base + (i*1024 + k)*4`。对于外循环 i，`i*1024*4 = i << 12`，这个偏移在 i 固定时为 loop-invariant，必须提升出内层循环。

### 1.4 中端：循环不变量代码外提（LICM）

下表列出各案例中最关键的 LICM 机会：

| 案例 | 内层循环 | 循环不变量表达式 | 外提后效果 |
|---|---|---|---|
| mm | j-loop | `A[i][k]`（k,i 固定） | 消除每次 j 迭代的一次内存加载 |
| mm | j-loop | `&C[i][0]`（i 固定） | 消除 i*N 乘法 |
| conv2d | kc-loop | `rr * N_eff`（kr,r 固定） | 消除每 kc 一次乘法 |
| conv2d | kc-loop | `K[kr*KSIZE + kc]` | 虽然 kc 变化，但 KSIZE=5 可完全展开 |
| conv2d | c-loop | `N_eff`（全局变量）| 防止每次访问全局地址 |
| h-5 | k-loop | `A[i][k]`（当j变化时k固定）| 减少重复加载 |
| sl | k-loop | `f`（整个计算不变）| 可考虑提升到函数顶部 |
| nussinov | k-loop | `table[i][j]`（k变化时i,j固定，但有写依赖！）| 使用寄存器缓存，loop末尾写回 |
| fft | i-loop | `multiply(w,w)` | 在递归调用前仅算一次 |

**nussinov 的特殊处理**：`table[i][j]` 在 k-loop 中既被读又被写（更新为max值），这不是严格 loop-invariant，但可以**寄存器提升（Register Promotion）**：在 k-loop 开始前将 `table[i][j]` 加载到寄存器 `t_ij`，k-loop 中所有对 `table[i][j]` 的读写均用 `t_ij`，k-loop 结束后将 `t_ij` 写回 `table[i][j]`。这将 k-loop 每轮 2 次内存访问降为 0 次（i,j 固定时）。

### 1.5 中端：公共子表达式消除（CSE / GVN）

**sort 中的极端 CSE 案例**：

```c
// 原始代码 (getNumPos 调用 4 次!)
v = a[head[getNumPos(t, bitround)]];
a[head[getNumPos(t, bitround)]] = t;
head[getNumPos(t, bitround)] = head[getNumPos(t, bitround)] + 1;

// CSE 后:
int gn = getNumPos(t, bitround);  // 计算 1 次
int h_gn = head[gn];              // 1 次加载
v = a[h_gn];
a[h_gn] = t;
head[gn] = h_gn + 1;
```

同样，初始统计循环中：
```c
cnt[getNumPos(a[i], bitround)] = cnt[getNumPos(a[i], bitround)] + 1;
// → 
int g = getNumPos(a[i], bitround);
cnt[g] = cnt[g] + 1;
```

**transpose 中的冗余加载**：

```c
int curr = matrix[i * rowsize + j];       // 第1次加载
matrix[j * colsize + i] = matrix[i * rowsize + j];  // 第2次加载（与上面相同地址！）
matrix[i * rowsize + j] = curr;
```
`matrix[i*rowsize+j]` 在两次之间没有被写入，CSE 应将第2次替换为 `curr`，消除一次内存读。

**conv2d 中的 idx 内联后 CSE**：

内联 `idx(r, c, N_eff)` 为 `r*N_eff + c` 后，`idx(rr, cc, N_eff)` 和 `idx(kr, kc, KSIZE)` 均出现多次（在 `In[idx(...)] * K[idx(...)]` 中），GVN 消除重复计算。

### 1.6 中端：尾调用优化（Tail Call Optimization, TCO）

适用于 **h-1**（Collatz 变体）和 **knapsack_naive** 的部分路径。

**h-1 完全 TCO 变换**：

```c
// 原始（全为尾调用）
int fun(int n, int dep) {
    if (n==1) return dep;
    if (n%2==0) return fun(n/2, dep+1);
    if (n*3+1<=lim) return fun(n*3+1, dep+1);
    if (n*4+1<=lim) return fun(n*4+1, dep+1);
    return 7;
}

// TCO 后变为循环（无栈开销）:
int fun(int n, int dep) {
loop:
    if (n==1) return dep;
    if (n%2==0) { n = n>>1; dep = dep+1; goto loop; }
    if (n*3+1<=lim) { n = n*3+1; dep = dep+1; goto loop; }
    if (n*4+1<=lim) { n = n*4+1; dep = dep+1; goto loop; }
    return 7;
}
```

**knapsack_naive 的部分 TCO**：`knapsack_naive(i-1, w)` 这一路径是尾调用，可转换。但 `without_item + with_item` 那一路径因调用后还有 `max` 操作，不能直接 TCO，需要转为显式栈或动态规划（属于算法优化，不在通用编译器优化范畴）。即使做不到完全 TCO，也应尽量减少每个调用帧的大小（消除不使用的局部变量占用的栈空间）。

### 1.7 中端：死代码消除（DCE）与死存储消除（DSE）

- **fft** 中的 `int c[maxlen]` 数组：声明但从未使用 → 不分配，不清零。
- **sort** 中的 `getMaxNum` 函数：在 `main` 中从未调用 → 消除。
- **crypto** 中 `_or` 在 inline + algebraic simplification 后可能退化为常量 → 整个分支可 DCE。
- **h-1** 中 `int ans = 0` 每轮更新为 `(ans + fun(i,0)) % mod`，`mod = 1000000007` 是常量 → 模运算强度规约（见 1.3）。
- **many_mat_cal** 中的 C 数组计算 `C[i][j] = A[i][j]*2 + B[i][j]*3; val = C[i][j]; val = val*val+7; val = val/3; C[i][j] = val;` ——这两个循环可以**循环融合（Loop Fusion）**合并为一个循环，减少对 C 数组的两次全遍历（减少 cache miss）。

### 1.8 中端：循环展开（Loop Unrolling）

| 案例 | 展开目标 | 展开因子 | 理由 |
|---|---|---|---|
| conv2d | kr-loop（0..4）, kc-loop（0..4） | 完全展开（×5×5=25） | KSIZE=5 编译期常量 |
| crypto | `while (j < s_amount)` for rotl | 完全展开 s_amount ∈ {4,5,6,7} | 小常量范围 |
| mm | j-loop | ×4 或 ×8 | 暴露 SIMD 机会 |
| sort | `while (i < base)` (base=16) | ×4 或完全展开 | 固定循环 |
| huffman | `rotrN/rotlN` 通过 switch 展开 | 完全 | n 是小常量 |

**crypto 中 rotl 展开的特殊优化**：`s[i]` 对于 i<16 固定为 7，i<32 固定为 5，i<48 固定为 4，i>=48 固定为 6。内联展开后，`while (j < s_amount)` 中的 `temp = rotl1(temp)` 变为：
- 7次连续 `rotl1`：`(x << 7) | (x & 0x7F)`（等价于7次shift的组合）
- 这样内层 j-loop 彻底消除。

### 1.9 后端：AArch64 指令选择关键模式

**整数乘法与MADD/MSUB**：

```asm
// C[i][j] = C[i][j] * A[i][k] + B[k][j]
// →
LDR  w0, [x_Cij]
LDR  w1, [x_Aik]
LDR  w2, [x_Bkj]
MADD w0, w0, w1, w2    // w0 = w0*w1 + w2, 一条指令!
STR  w0, [x_Cij]
```

**条件移动（CSEL/CSINC）替代分支**：

```c
// if (arr[i] > ret) ret = arr[i];  → 无分支
LDR  w1, [x_arr, x_i, LSL #2]
CMP  w1, w0
CSEL w0, w1, w0, GT    // w0 = (w1>w0) ? w1 : w0
```

这在 `getMaxNum`、`nussinov` 的 max 更新、`knapsack_naive` 的 max 判断中均适用。对于有 `continue` 的循环（mm, transpose），条件更新可用 CSEL 去除跳转，减少分支预测失误。

**取模非幂次2常量的高效实现**（适用于 h-1 的 `% 1000000007`，sort 的最终 `% (2+i)`，conv2d 的 `% 97`）：

```
// x % 97  （97不是2的幂）
// 对于编译期已知常量 C，使用 multiply-high 方法：
// magic = ceil(2^(32+p) / C), p 由 C 决定
MOVZ  w_magic, #magic_lower
MOVK  w_magic, #magic_upper, LSL 16
SMULL x_tmp, w_x, w_magic     // 64位积
ASR   x_tmp, x_tmp, #(32+p)  // 取高位 = x/97
MUL   w_quot, w_tmp, #97
SUB   w_rem, w_x, w_quot      // x - 97*(x/97) = x%97
```

注意 `(2+i)` 这里 i 在运行时变化，无法做常量强度规约，只能用 SDIV+MSUB。

**浮点（h-10-01 TRSM）**：

```asm
// B[j][k] = B[j][k] - A[j][i] * B[i][k]
// 用 FMADD/FMSUB（Fused Multiply-Add，精度更高，速度更快）:
FMSUB s0, s1, s2, s3    // s0 = s3 - s1*s2，一条指令，单精度
// NEON 向量化:
LDP  q0, q1, [x_Bik]       // 加载 B[i][k..k+7] 8个float
DUP  v2.4s, w_Aji          // 广播 A[j][i] 到 4元素向量
LDP  q3, q4, [x_Bjk]       // 加载 B[j][k..k+7]
FMLS v3.4s, v0.4s, v2.4s  // B[j][k:k+3] -= A[j][i] * B[i][k:k+3]
FMLS v4.4s, v1.4s, v2.4s
STP  q3, q4, [x_Bjk]
```

---

## 二、各案例专项优化详解

### 案例 A：`01_mm1/2/3`（矩阵乘法，kji 顺序）

**代码核心**：
```c
while (k < n) {
  while (i < n) {
    if (A[i][k] == 1) { i++; continue; }  // skip
    while (j < n) {
      C[i][j] = C[i][j] * A[i][k] + B[k][j];
    }
  }
}
```

**优化 A1：LICM of A[i][k]**（最重要）

`A[i][k]` 在 j-loop 中 i,k 均不变，每次 j 迭代重新从内存加载是纯粹的浪费。提升后：
```c
// 提升后伪代码
int a_ik = A[i][k];   // 提升出 j-loop
// check 也可提升: if (a_ik == 1) { i++; continue; }
while (j < n) {
    C[i][j] = C[i][j] * a_ik + B[k][j];  // a_ik 在寄存器中
}
```
AArch64 中 `a_ik` 留在 `w19`（callee-saved），j-loop 迭代不需要任何内存加载 A 矩阵。

**优化 A2：行指针提升（Row Pointer Hoisting）**

`C[i][j]` 展开为 `C_base + (i*1024 + j)*4`，其中 `i*1024*4 = i << 12`。对每个 i：
```
x_Ci = C_base + (i << 12)  // 指向 C 的第 i 行
x_Bk = B_base + (k << 12)  // 指向 B 的第 k 行
```
j-loop 内只做 `x_Ci[j*4]` 和 `x_Bk[j*4]`，相当于顺序访问，可以使用后增量寻址：
```asm
LDR  w0, [x_Ci], #4    // 加载并移动指针
LDR  w1, [x_Bk], #4
MADD w0, w0, w_aik, w1
STR  w0, [x_Ci, #-4]   // 写回（已经移动了指针）
```

**优化 A3：`continue` 去分支化（仅在 A[i][k]==1 比例高时收益大）**

这里的 `continue` 实际上跳过了 j-loop。可以做分支预测 hint，或者将检查改写为选择执行：
```c
// 如果 a_ik == 1，j-loop 可以用 CSEL 来做：
// C[i][j] = C[i][j] * a_ik + B[k][j]  当 a_ik==1 等于  C[i][j] + B[k][j]
// 但按代码逻辑，a_ik==1 时跳过整个 j-loop（不执行），这是一个 early exit，
// 因此 if (a_ik == 1) continue 不是条件执行而是真正跳过
// → 保持 branch，但用 CBZ/CBNZ 指令（1字节编码，快速执行）
CBZ  w_aik, .skip_j_loop   // 或 CMP+BEQ
```

**优化 A4：N=1024 时的循环展开 + SIMD**

j-loop 步长从 1 改为 4，处理 4 个连续的 `C[i][j]`：
```asm
// 每轮处理 4 个 j:
DUP  v_aik.4s, w_aik          // 广播 a_ik 到 4 个 lane
LDR  q0, [x_Ci]               // C[i][j:j+3]
LDR  q1, [x_Bk]               // B[k][j:j+3]
MLA  v0.4s, v_aik.4s, v0.4s  // 等效 C*a_ik（但要先保存原C）
// 实际: C[i][j] = C[i][j]*a_ik + B[k][j]
// = MADD per element
MUL  v2.4s, v0.4s, v_aik.4s  // v2 = C * a_ik
ADD  v2.4s, v2.4s, v1.4s     // v2 = C*a_ik + B
STR  q2, [x_Ci], #16          // 存并推进
ADD  x_Bk, x_Bk, #16
```

N=1024 是 SIMD 向量宽度 4 的倍数，无需处理尾部。

**优化 A5：循环顺序 + 分块（Cache Tiling）**

当前 kji 顺序中，`A[i][k]` 的内存访问在 i-loop 中是跨行的（stride = N = 1024 个int = 4KB），这会导致 cache miss。对于 n=1024，A 矩阵大小 4MB，整个矩阵远超 L1/L2。

建议对 i 做分块（tile size T 根据 L1=64KB 决定，T = 64KB / (4*1024) ≈ 16 行）：
```
for (kk=0; kk<n; kk+=KTILE)
  for (ii=0; ii<n; ii+=ITILE)
    for (k=kk; k<min(kk+KTILE,n); k++)
      for (i=ii; i<min(ii+ITILE,n); i++)
        ... j-loop
```
这样 A 矩阵的 ITILE 行 × KTILE 列的子块可以常驻 L1。

---

### 案例 B：`03_sort1/2/3`（基数排序，base=16）

**最高优先优化 B1：getNumPos 内联 + 强度规约**

内联后，`getNumPos(num, pos)` 的循环体变为：
```c
// 原始展开
for (i=0; i<pos; i++) num = num / 16;
return num % 16;
// 强度规约后
return (num >> (pos*4)) & 0xF;  // pos*4 是常量乘法可提前算
```

对于 `bitround` 在 0..9 之间（调用时 `bitround` 是参数），如果 `bitround` 在调用点是常量，则 `pos*4` 直接折叠为 0, 4, 8, ..., 36。

即使 `bitround` 不是编译期常量，内联后仍可将 `while (i < pos) { num >>= 4; }` 优化为单条 `ASR w0, w0, #(pos*4)` 的 **variable shift**（AArch64 支持 `ASR/LSR w0, w1, w2` 其中 w2 是寄存器）：

```asm
LSL  w_shift, w_pos, #2     // shift = pos * 4
LSR  w_num, w_num, w_shift  // num >>= shift（可变移位）
AND  w_num, w_num, #0xF     // num & 15
```
这将 O(pos) 的循环（最坏9次迭代）压缩为 3 条指令。

**优化 B2：CSE 消除重复 getNumPos 调用**

内联 getNumPos 且完成强度规约后，同一代码点的多次调用立即被 CSE 折叠：
```c
// 原始 (4次计算 getNumPos(t, bitround))
int gn_t = (t >> (bitround*4)) & 0xF;  // 计算一次
int h_gn = head[gn_t];                  // 加载一次
v = a[h_gn];
a[h_gn] = t;
head[gn_t] = h_gn + 1;
// 从 4 次复杂循环 → 3 条 AArch64 指令确定 gn_t
```

**优化 B3：栈分配的小数组（head/tail/cnt，大小 16）**

`int head[base]; int tail[base]; int cnt[base];` 是大小仅为 16 的栈数组。在激进内联后，编译器可以**将这三个数组的全部 16 个元素提升到寄存器**（AArch64 有 31 个通用寄存器），完全避免内存访问！

AArch64 有充足寄存器：`w19-w28` 用于 `head[0..9]`，`w0-w7` 传参，`x9-x17` 临时使用。16个 head + 16 tail + 16 cnt = 48 个值，超出了寄存器数量，但热点的 cnt 和当前处理的 head/tail 分量可以优先保留在寄存器中。

**优化 B4：第一个统计循环的 SIMD 加速**

```c
while (i < r) {
    int digit = (a[i] >> (bitround*4)) & 0xF;
    cnt[digit]++;
}
```
内联后，这是一个基数分桶计数循环。可以用 NEON 一次加载 4 个元素并行提取 digit（均为相同 bitround），但由于 4 个元素的 digit 各不同，需要 scatter 操作（NEON 不直接支持 scatter-add）。实际可采用 4 路软件流水：同时处理 4 个元素，用 `TBL`（Table lookup）或条件累加。简单方案：循环展开 4 倍，减少循环控制开销。

---

### 案例 C：`conv2d-1/2/3`（2D卷积 + 非线性激活 + 行归约）

**优化 C1：idx 内联 + KSIZE 完全展开**

`idx(r,c,n) = r*n + c` 内联后，`conv2d` 的最内层（kr, kc 各 0..4）：
```c
// 原始内层
for (kr=0; kr<5; kr++)
  for (kc=0; kc<5; kc++)
    if (rr>=0&&rr<N_eff&&cc>=0&&cc<N_eff)
      sum += In[rr*N_eff + cc] * K[kr*5 + kc];

// KSIZE=5 完全展开后变为 25 次累加（边界仍需处理）
```

**优化 C2：边界分离（Loop Peeling / Loop Split）**

conv2d 中，对于边界像素（`r < 2` 或 `r >= N_eff-2`，列同理，因 pad=KSIZE/2=2），需要逐元素检查 `if (rr >= 0 && ...)`。对于内部像素（`2 <= r < N_eff-2` 且 `2 <= c < N_eff-2`），所有25次加法无需任何边界检查。

将 r-loop 分成三段（顶部边界 2 行、内部 N_eff-4 行、底部边界 2 行），内部大循环无条件分支，执行效率大幅提升：

```
// 结构：
for r in [0, 2): 有边界检查的 conv（N_eff-4 次 c）
for r in [2, N_eff-2): 无边界检查的内层（每行 c 也分三段）
for r in [N_eff-2, N_eff): 有边界检查
```

内部核心变为：
```asm
// r∈[2, N_eff-2), c∈[2, N_eff-2) 时，25次无条件MADD：
// K[0..24] 预加载到 v0-v6（NEON向量寄存器）
// In[rr*N_eff + cc] 顺序加载
LDR  w0, [x_In, #offset_km1_km1]   // K[0]*In[r-2][c-2]
LDR  w1, [x_K, #0]
MADD w_sum, w0, w1, w_sum
// ...（25次）
```

**优化 C3：N_eff 全局变量本地化**

`N_eff` 是全局变量，每次 `In[idx(rr, cc, N_eff)]` 都要从内存加载 `N_eff`。在函数入口将其加载到寄存器（`w_Neff`），整个 conv2d 函数使用该寄存器，彻底消除此全局变量的重复内存访问。

```asm
// 函数入口
ADRP x_Neff_addr, N_eff
LDR  w_Neff, [x_Neff_addr, :lo12:N_eff]  // 加载一次
// 之后所有 r*N_eff → MUL w_tmp, w_r, w_Neff（或 MADD）
```

**优化 C4：nonlinear 函数的模97优化**

```c
A[i] = (v*v + 3*v - 7) % 97;
```

`% 97` 用乘法魔数：magic for 97 = `0x431BDE83`，shift = 38。
```asm
MUL  w_vsq, w_v, w_v        // v*v
ADD  w_t2, w_vsq, w_v, LSL #1  // v*v + 2*v（注意3v = 2v+v）
ADD  w_t2, w_t2, w_v        // v*v + 3*v
SUB  w_t3, w_t2, #7         // v*v + 3*v - 7
// 模97：
MOV  w_magic, #0xDE83
MOVK w_magic, #0x431B, LSL #16
SMULL x_tmp, w_t3, w_magic
ASR  x_tmp, x_tmp, #38
// ...（MSUB求余数）
```

`v*v + 3*v` 还可以注意到 `= v*(v+3)`，一次乘法即可。

**优化 C5：row_reduce 向量化**

```c
// 每行求和，再每元素减去行和
for (c=0; c<N_eff; c++) sum += A[r*N_eff + c];
for (c=0; c<N_eff; c++) A[r*N_eff + c] -= sum;
```

第一循环（累加）使用 NEON ADDV：
```asm
// 水平加法：每次处理 4 个元素
LDR  q0, [x_Ar_c]    // 4 个 int
ADDV w_sum4, v0.4s   // 水平累加（但ADDV是对4s的，结果在标量寄存器）
// 或用 ADDP 配对加法分两步
```

第二循环（广播减法）使用 NEON：
```asm
DUP  v_sum.4s, w_sum    // 广播 sum
LDR  q0, [x_Ar_c]
SUB  v0.4s, v0.4s, v_sum.4s
STR  q0, [x_Ar_c], #16
```
N_eff 最大 576（64+512），对4取余可能需要处理尾部。

---

### 案例 D：`crc1/2/3`（CRC32，软件模拟位运算）

**核心问题**：`_and` 和 `_xor` 函数用 32 次迭代的循环模拟按位 AND 和 XOR，每次调用花费约 32 × 5 = 160 条指令。在 `crc32` 的主循环中，每处理一个字节调用 2 次 `_xor` + 1 次 `_and`，共约 480 条指令/字节，而正确实现只需 3 条指令。

**优化 D1：位模拟函数的 Idiom Recognition（位运算惯用法识别）**

内联 `_and(a, b)` 后得到：
```c
// 展开的内联体
int bit_a, bit_b, result=0, power=1, len=32;
while (len) {
    bit_a = a % 2;    // = a & 1
    bit_b = b % 2;    // = b & 1
    a = a / 2;        // = a >> 1
    b = b / 2;        // = b >> 1
    if (bit_a == 1 && bit_b == 1) result = result + power;
    power = power * 2;  // = power << 1
    len = len - 1;
}
```

强度规约后（% 2 → & 1，/ 2 → >> 1，* 2 → << 1）：
```c
int result=0, power=1, len=32;
while (len) {
    if ((a & 1) & (b & 1)) result |= power;  // 强度规约
    a >>= 1; b >>= 1; power <<= 1; len--;
}
```

这是**标准 bit-by-bit AND 构造**的惯用模式。编译器的 idiom recognition pass 应该识别这个模式并将其替换为 `AND w_result, w_a_orig, w_b_orig`。

具体实现方式：在 IR 级别，用 loop induction variable analysis 证明：`result = ∑ (a>>i & 1) & (b>>i & 1)) << i for i=0..31 = a & b（按位与的定义）`。由于这是数学上的等价变换（32位有符号整数的 `AND` 运算），可以用一条 `AND` 指令替换整个循环。

同理 `_xor` → `EOR`，`_or` 在 huffman 中 → `ORR`。

**验证这个变换的正确性**：`result` 由每个 bit 位独立决定（位间无进位），因此按位构造和 AND 指令结果完全等价，即使在有符号整数上也成立（因为这里处理的是位模式，不涉及有符号数的解释）。

**优化 D2：rotr8(x) → LSR #8**

`rotr8(x) = x / 256 = x >> 8`（对于正整数，或者无符号语义）：
```asm
LSR  w0, w0, #8    // 右移8位 = 除以256（丢弃低8位）
```

**优化 D3：crc32 主循环展开**

```c
while (i < len) {
    index = _xor(_and(crc, 255), p[i]);  // → EOR (AND(crc, 0xFF), p[i]) → EOR with masked crc
    crc = _xor(rotr8(crc), crc32table[index]);  // → EOR(LSR(crc,8), table[index])
    i++;
}
```

替换后每轮迭代变为：
```asm
AND  w_idx, w_crc, #0xFF      // crc & 255
LDR  w_pi, [x_p, x_i, LSL #2] // p[i]
EOR  w_idx, w_idx, w_pi        // index = (crc&0xFF) ^ p[i]
LSR  w_crc, w_crc, #8          // rotr8(crc)
LDR  w_tbl, [x_table, x_idx, LSL #2]  // crc32table[index]
EOR  w_crc, w_crc, w_tbl       // new crc
ADD  x_i, x_i, #1
CMP  x_i, x_len
B.LT .loop
```

**从 ~480 指令/字节降至 ~8 指令/字节，约60倍加速。**

---

### 案例 E：`crypto-1/2/3`（Pseudo-MD5 + SHA1，代数位运算）

**关键分析**：crypto 系列中 `_and(a,b) = a + b`（不是真正的位AND！），`_not(x) = -1 - x`，因此：
```
_xor(a,b) = a - _and(a,b) + b - _and(a,b)
           = a - (a+b) + b - (a+b)
           = -a - b
_or(a,b)  = _xor(_xor(a,b), _and(a,b))
           = _xor(-(a+b), a+b)
           = -(-(a+b) + (a+b))   /* 代入 _xor 定义 */
           = -0 = 0  （永远返回0！）
```

这是一个**代数简化**的极端案例：内联后，通过代数化简，`_or(a,b)` 恒等于 0。

**优化 E1：激进内联 + 代数化简**

将 `_and/_xor/_or/_not` 全部内联后，用代数规则（加法交换律、结合律、分配律）化简：
- `_or(a,b) = 0`（永远）
- `_xor(a,b) = -(a+b)`
- `_and(a,b) = a+b`
- `_not(x) = -1-x`

MD5 中的 F 计算（i<16 段）：
```
F = _or(_and(B,C), _and(_not(B), D))
  = _or(B+C, (-1-B)+D)
  = 0  （因为 _or 恒为0！）
```

所以 `F = 0` 在 i<16 时恒成立！类似地对 i<32, i<48, i>=48 的段分别化简。

SHA1 中：
```
f = _or(_and(b,c), _and(_not(b),d))  // i<20
  = _or(b+c, (-1-b)+d)
  = 0  （同样恒为0）
```

这意味着整个 `pseudo_md5` 和 `pseudo_sha1` 的内层 64/80 轮循环中，`F/f` 的计算可以直接消除，`temp = A + 0 + k[i] + M[g] = A + k[i] + M[g]`，运算量大幅减少。

**优化 E2：rotl 系列强度规约**

内联 `rotl1/rotl5/rotl30` 后：
```
rotl1(x)  = x*2 + x%2   → (x<<1) | (x&1)
           → LSL w1,w0,#1; AND w2,w0,#1; ORR w0,w1,w2
rotl5(x)  = x*32 + x%32  → (x<<5) | (x&31)
           → LSL w1,w0,#5; AND w2,w0,#31; ORR w0,w1,w2
rotl30(x) = x*1073741824 + x%1073741824 → (x<<30)|(x&0x3FFFFFFF)
           → LSL w1,w0,#30; AND w2,w0,#0x3FFFFFFF; ORR w0,w1,w2
```

注意这些不是标准的位旋转（ROL），而是"将低位复制到旋出位"，因此不能用 AArch64 的 `ROR` 指令。但可以用上述 3 指令序列，比内联后的乘法+取模快得多。

**优化 E3：k[64] 和 s[64] 数组 Scalar Replacement of Aggregates**

MD5 中 `k[64]` 和 `s[64]` 是局部栈数组，但其值完全由 i 的范围决定（只有 4 个不同值）。代入 i<16, i<32, i<48, i>=48 各段后：
```
i < 16: k[i] ∈ {0x76aa478, 0x8c7b756, 0x42070db, 0x1bdceee}（按i%4轮换）, s[i]=7
i < 32: k[i] = 0x61e2562, s[i] = 5
i < 48: k[i] = 0xd9d6122, s[i] = 4
i >= 48: k[i] = 0x4292244, s[i] = 6
```

将 64 次迭代的循环展开为 4 段（各 16 次），每段内 k 值和 s 值已知，彻底消除 k/s 数组以及对应的栈内存访问。

**优化 E4：buffer 填充循环优化**

```c
while (i < 32000) { buffer[i] = get_random() % 256; i++; }
```

`% 256` → `& 0xFF`（256是2的幂）。`get_random()` 有全局状态依赖（`state`），串行化，但可用 NEON 存储（将 4 个计算好的值一次 `STR q0`）。

---

### 案例 F：`fft0/1/2`（NTT：数论变换，模乘）

**核心瓶颈**：`multiply(a, b)` 使用递归二分法计算 `(a*b) % mod`，时间复杂度 O(log b)，调用极其频繁（fft 每层 n/2 次，共 O(n log n) 次调用）。

**优化 F1：模乘的 64 位优化（最关键）**

由于 `mod = 998244353 < 2^30`，且 `a, b < mod`，所以 `a * b < 2^60`，可以用 64 位整数计算：
```
(a * b) % mod = (int64_t)a * b % mod
```

AArch64 指令序列：
```asm
// multiply(a, b) → 直接用 64 位
SXTW x0, w_a              // 符号扩展 a 到 64 位
SXTW x1, w_b              // 符号扩展 b 到 64 位
MUL  x2, x0, x1           // 64位积（a*b < 2^60，不溢出）
// 对 mod=998244353 取模，用乘法魔数
// magic = 0x19B7F7C7... (由 N. Möller 方法计算)
// 或直接用 SDIV（相对慢但正确）:
MOV  x3, #998244353
SDIV x4, x2, x3           // quotient = x2 / mod
MSUB w0, w4, x3, x2       // result = x2 - quotient * mod
```

也可以用 AArch64 的 `UMULH`（计算高64位）实现常量除法的乘法魔数技巧，完全消除 `SDIV`。

**这将 O(30) 次递归调用压缩为 3-4 条指令，对 fft 整体约有 20-30 倍加速。**

**优化 F2：power 函数内联 + 循环转换**

`power(a, b)` 是标准快速幂（O(log b) 次递归），可以转为迭代（避免栈开销）：
```c
int power_iter(int a, int b) {
    int result = 1;
    while (b > 0) {
        if (b & 1) result = multiply(result, a);
        a = multiply(a, a);
        b >>= 1;
    }
    return result;
}
```
结合优化 F1，每次 `multiply` 降为 O(1)，`power` 整体 O(log b) 次的 64 位乘法，远快于原始递归。

**优化 F3：memmove 内联 + NEON 批量移动**

```c
// 内联后：
while (i < n) {
    dst[dst_pos + i] = src[i]; i++;
}
// NEON 向量化（每次移动 4×4=16 字节）：
// 设 n 是 4 的倍数（n 是 2 的幂，n>=2）
while (i + 3 < n) {
    vst1q_s32(dst+dst_pos+i, vld1q_s32(src+i));
    i += 4;
}
```

**优化 F4：fft 递归 → 迭代（栈深度 log2(n) → O(1)）**

当前递归 fft 每层分配栈帧，对于 n=2M 需要 21 层深的调用栈。转为非递归 Cooley-Tukey FFT（bit-reversal permutation + butterfly）可消除所有函数调用开销，但这属于较大的算法变换。作为中间方案：至少做尾递归消除（两个递归调用中，可以将第二个设为尾调用）以及提升 `multiply(w,w)` 出递归调用（这已是 LICM）。

---

### 案例 G：`h-1-01/02/03`（Collatz 变体，递归）

**优化 G1：完全 TCO（Tail Call Optimization）**

函数所有返回点均为尾调用（见上方 1.6 节），TCO 后变为：

```asm
// AArch64 TCO 实现（循环替代递归）
// 入口: w0 = n, w1 = dep
fun:
    CMP  w0, #1
    B.EQ .return_dep         // return dep
    TBNZ w0, #0, .odd        // if n%2!=0 → odd
    // n is even: n >>= 1, dep++
    ASR  w0, w0, #1
    ADD  w1, w1, #1
    B    fun                 // 尾调用 → 直接跳转（不push栈帧！）
.odd:
    MUL  w2, w0, #3
    ADD  w2, w2, #1          // n*3+1
    LDR  w_lim, [x_lim_addr]
    CMP  w2, w_lim
    B.GT .try_n4
    MOV  w0, w2
    ADD  w1, w1, #1
    B    fun
.try_n4:
    MUL  w2, w0, #4
    ADD  w2, w2, #1          // n*4+1
    CMP  w2, w_lim
    B.GT .return_7
    MOV  w0, w2
    ADD  w1, w1, #1
    B    fun
.return_7:
    MOV  w0, #7
    RET
.return_dep:
    MOV  w0, w1
    RET
```

TCO 后，整个 `fun` 函数无栈帧分配（不需要 `STP x29, x30, [sp, #-16]!`），在 `lim` 很大时（递归深度可达数百），栈空间从 O(depth) 降为 O(1)。

**优化 G2：lim 全局变量缓存**

`lim` 是全局变量，循环中频繁访问。TCO 转为迭代循环后，在函数入口将其加载到 callee-saved 寄存器 `w19`（或 `w20` 等），整个循环使用寄存器值，消除每次比较时的内存加载。

**优化 G3：模运算的加速**

外层 `(ans + fun(i,0)) % mod` 中 `mod = 1000000007 < 2^30`。乘法魔数可将此 `%` 操作加速。由于 `ans` 保持在 [0, mod) 内，且 `fun` 返回值通常很小，加法结果 < 2*mod，可以用**减法替代模运算**：
```c
ans = ans + fun(i, 0);
if (ans >= mod) ans -= mod;  // 比 % 更快（消除除法）
```

---

### 案例 H：`h-10-01`（TRSM，浮点）

这是唯一使用 `float` 的 benchmark。

**优化 H1：A[j][i] 的 LICM**

内层 k-loop 中 `A[j][i]` 完全与 k 无关（i,j 均固定），是最重要的 LICM：
```c
// 提升前（每个 k 重新加载 A[j][i]）
while (k < n) { B[j][k] = B[j][k] - A[j][i] * B[i][k]; }
// 提升后
float a_ji = A[j][i];  // 加载一次
while (k < n) { B[j][k] -= a_ji * B[i][k]; }
```

**优化 H2：NEON 向量化 SAXPY 内核**

`B[j][k:k+3] -= a_ji * B[i][k:k+3]`（向量SAXPY）：

```asm
// 设 a_ji 已在 s0
DUP  v0.4s, v0.s[0]              // 广播 a_ji 到 4 lane
// 循环: k → k+4
LDR  q1, [x_Bij, x_k, LSL #2]   // B[i][k..k+3]
LDR  q2, [x_Bjk]                 // B[j][k..k+3]
FMLS v2.4s, v1.4s, v0.4s        // B[j][k..k+3] -= a_ji * B[i][k..k+3]
STR  q2, [x_Bjk], #16           // 存储并推进指针
```

N=1024，k-loop 步长变为4，减少循环迭代次数3/4，同时利用 NEON 流水。

**优化 H3：外层 trsm 调用5次的优化**

外层 `while (k < 5)` 仅5次调用 `trsm_optimized`，且每次都先把 C 复制到 B。可考虑不同的 k-tile 来复用 A 矩阵的 cache line（A 在 k-loop 内对同一行重复访问），但由于 n 可变，这属于运行时自适应优化。

---

### 案例 I：`h-5-01/02/03`（LU 分解 LUDCMP，整数）

**优化 I1：内层 k-loop LICM**

LU 分解内层：
```c
while (k < j) { w = w - A[i][k] * A[k][j]; k++; }
```

`A[i][k]` 在 k 变化时是不同的值（不可提升），但注意 `A[k][j]` 中 j 固定，k 变化 → 这是对 A 矩阵 j 列的顺序访问（stride = 1400 int = 5600 bytes），非常不 cache 友好。

可以通过**循环交换（Loop Interchange）**或**预取（Prefetch）**缓解：
```asm
PRFM pldl1keep, [x_Akj, #64]  // 预取 A[k+16][j]
```

`w` 在 k-loop 中是累加器，保持在寄存器中（不做内存访问），这是正确的。

**优化 I2：指针化访问替代乘法索引**

`A[i][k]` 地址 = `A_base + i*1400*4 + k*4`，将行指针 `A_i = &A[i][0]` 提升出 k-loop，用 `A_i[k]` 访问。同样 `A[k][j]` = `&A[0][j] + k*1400*4`，提升 j 列基址 `A_col_j = A_base + j*4`，步长为 `1400*4 = 5600`。

k-loop 内：
```asm
LDR  w_Aij, [x_Ai, x_k, LSL #2]    // A[i][k]
LDR  w_Akj, [x_Acj, w_k_off, SXTW] // A[k][j]，k_off = k*5600
MSUB w_w, w_Aij, w_Akj, w_w        // w -= A[i][k]*A[k][j]
```

**优化 I3：j 循环 unroll-4 展开**

对 `while (j < i)` 展开 4 倍（同时处理 j, j+1, j+2, j+3），增加指令级并行（ILP）。四路流水后，CPU 的乘法单元和加法单元可以同时处理不同 j 的独立计算。

---

### 案例 J：`h-8-01/02/03`（Nussinov RNA DP）

**优化 J1：Register Promotion of table[i][j]**

在 k-loop（`k = i+1 .. j-1`）中，`table[i][j]` 既被读又被更新为 max 值：
```c
if (table[i][j] < table[i][k]*2 + table[k+1][j])
    table[i][j] = table[i][k]*2 + table[k+1][j];
```

将 `table[i][j]` 提升到寄存器 `w_tij`，k-loop 中全用寄存器操作，仅在 j-loop 每轮结束时写回内存一次（如果值更新了）。这将 k-loop 每轮 3 次内存访问（`table[i][j]` 的读+写+再读）降为 2 次（`table[i][k]` 和 `table[k+1][j]`）。

**优化 J2：table[i][k] 的顺序访问 vs table[k+1][j] 的跨行访问**

`table[i][k]` 是对第 i 行的顺序扫描（cache 友好），`table[k+1][j]` 是对第 j 列的扫描（stride = 1400 int = 5600 bytes，极不友好）。

解决方法：**转置缓存**（对 j 维度缓存 `table[k][j]` 的当前列值），但这需要显式的数组转置，实现复杂。简单方案：**软件预取**：
```asm
PRFM pldl1keep, [x_table_kp1_j, #5600]  // 预取下一行的第 j 列
```

**优化 J3：边界条件消除**

`while (j < n)` 中的 `if (j-1 >= 0)` 对于 `j >= 1` 时恒真（j 从 i+1 开始，i >= 0，所以 j >= 1，j-1 >= 0 恒成立），可消除此检查。同样 `if (i+1 < n)` 需要分析范围：i 从 n-1 降到 0，内层 j > i，所以若 n > 1（真实情况），大多数情况下 i+1 < n。可用 Loop Peeling 对最后一个 i = 0 单独处理。

**优化 J4：模11操作的强度规约**

最后的 `table[i][j] % 11` 用乘法魔数：
```asm
// x % 11: magic = 0xBA2E8BA3
MOVZ w1, #0x8BA3
MOVK w1, #0xBA2E, LSL #16
SMULL x2, w0, w1
ASR  x2, x2, #35         // 得到 x/11
MUL  w3, w2, #11
SUB  w0, w0, w3          // x - 11*(x/11) = x%11
```

---

### 案例 K：`h-9-01/02/03`（质因数分解 + 随机数）

**优化 K1：rand() 中的模运算**

`seed = (seed * 19980130 + 23333) % 100000007`：
- `% 100000007`：不是2的幂，用乘法魔数（100000007约等于10^8，magic = `0x151EB851...`）
- 实际上 `seed * 19980130` 可能溢出 32 位，需要用 64 位中间结果：
  ```asm
  SXTW  x0, w_seed
  MOV   x1, #19980130
  MUL   x0, x0, x1          // 64位乘
  ADD   x0, x0, #23333
  // 模 100000007
  MOV   x1, #100000007
  SDIV  x2, x0, x1
  MSUB  w_seed, w2, x1, x0  // seed = x0 - x2*100000007
  ```

**优化 K2：prime_factors 中的除法优化**

```c
while (n % 2 == 0) { n = n / 2; count++; }
while (i * i <= n) {
    while (n % i == 0) { n = n / i; count++; }
    i += 2;
}
```

- `n % 2` → `n & 1`，`n / 2` → `n >> 1`
- `i * i <= n`：循环条件每轮计算 `i*i`，当 i 是归纳变量时，`i*i` 不易避免。但可以维护 `i_sq = i*i`，每轮更新 `i_sq += 4*i + 4`（因为 `(i+2)^2 = i^2 + 4i + 4`），避免每轮的乘法：
  ```c
  int i_sq = 9;  // 3^2
  while (i_sq <= n) {
      while (n % i == 0) { n /= i; count++; }
      i_sq += 4*i + 4;  // 或 i_sq = (i+2)*(i+2)
      i += 2;
  }
  ```

- `n % i` 在外层 while 每两步 i 变化一次，内层 while 连续执行。对于内层的 `n / i`，若 `n` 和 `i` 都在变化，不能做常量强度规约，但可以通过**内联结合 i 的奇数值特性**预先跳过偶数因子（已经处理了 2）。

- `sum % 256` → `sum & 0xFF`（256 = 2^8）。

**优化 K3：rand() 全局状态局部化**

`seed` 是全局变量，每次 `rand()` 调用都要全局加载/存储。在主循环体中，将 `seed` 视为局部寄存器变量（在 callee-saved 寄存器），循环结束后写回全局（如果 rand 不被其他函数访问）。但由于 `prime_factors` 不调用 rand，只在主循环调用，这种提升可行。

---

### 案例 L：`huffman-01/02`（Huffman 解码，软件位运算）

**与 crc 类似**，`_and`, `_xor`, `_or` 函数使用 32 次循环模拟位运算，同样适用 Idiom Recognition（案例 D 的 D1 方法）。此外：

**优化 L1：rotlN/rotrN 常量 switch 内联**

```c
int rotlN(int x, int n) {
    if (n==1) return x*2;    // → LSL #1
    if (n==2) return x*4;    // → LSL #2
    ...
    if (n==8) return x*256;  // → LSL #8
    return x;
}
```

内联后，`n` 在调用点若是常量（如 `rotlN(1, n_bits)` 中 `n_bits` 是 `bits`），则可以折叠。但 `bits` 是运行时变量，所以不能完全常量折叠。

但注意：`rotlN(data[pos], bits)` 中 `bits` 是变量，而整个 `rotlN` 的 switch 可以**统一替换为 `x << n`（variable shift）**：
```asm
LSL  w0, w_x, w_n    // AArch64 支持寄存器移位量
```

同样 `rotrN(buf, n)` → `LSR w0, w_buf, w_n`。这将 switch 分支链（8个比较）替换为单条指令。

**优化 L2：read_bits 的 buf 全局状态局部化**

`pos`, `buf`, `bits` 是全局变量，`read_bits` 每次调用都需要加载/存储这些值。将 `decode_fixed_huffman` 循环中的 `pos/buf/bits` 在函数入口加载到寄存器，循环内使用寄存器，函数出口写回全局（必要时，如函数调用之间有可见性要求）。

由于 `read_bits` 被 `decode_fixed_huffman` 内部调用（不跨越线程等），全局变量可以视为局部，read_bits 内联后整体更高效。

---

### 案例 M：`knapsack_naive-1/2/3`（朴素 0/1 背包，指数时间）

**注意**：朴素背包的时间复杂度是 O(2^N)，N 最大 50，这在任何编译器优化下都无法改变算法复杂度。不过以下优化仍有帮助：

**优化 M1：weight/value 数组访问局部化**

`weight[i-1]` 和 `value[i-1]` 在递归调用中频繁访问。这两个数组大小仅 50 个元素（200 字节），可以完全放入 L1 缓存（32KB），因此只要在第一次调用后保持缓存热，后续访问开销极小。

**优化 M2：栈帧最小化**

`knapsack_naive` 的每个调用帧需要保存 `without_item` 局部变量（因为第二条递归路径在等待第一条结果）。最小化栈帧大小（消除不必要的 callee-saved 寄存器 push/pop），减少 push 操作数量。

如果编译器确定某分支是尾调用（`return knapsack_naive(i-1, w)` 这一行），则该分支可以 TCO，不分配新栈帧。

**优化 M3：分支预测提示**

`if (weight[i-1] > w)` 这个分支在浅层递归（i接近N，w接近W）时大概率为 false（背包容量足够），可以用 `__builtin_expect` 等价语义提示预测器，但 SysY 中没有这个功能——可以在代码生成时通过静态启发式（条件代码排列）控制 predict-taken 方向。

---

### 案例 N：`many_mat_cal-1/2`（多矩阵运算）

**优化 N1：循环融合（Loop Fusion）**

代码中有多个对矩阵 C 的顺序循环：
```c
// Loop 1: C[i][j] = A[i][j]*2 + B[i][j]*3
// Loop 2: C[i][j] = (C[i][j]*C[i][j] + 7) / 3
```

这两个循环可以融合为一个：
```c
C[i][j] = (val*val + 7) / 3  where val = A[i][j]*2 + B[i][j]*3
```

融合后：C 数组只需写一次（而非写 + 读 + 写），减少一次完整的 T×T 矩阵内存通路。对 T=1024，节省约 4MB 内存带宽。

**优化 N2：val / 3 的强度规约**

内层 `val / 3`，val = `A[i][j]*2 + B[i][j]*3`，结果范围取决于输入。使用乘法魔数（见 1.3 节）。

**优化 N3：最内层矩阵乘法 ijk 顺序优化**

```c
while (k < T) { sum = sum + C[i][k] * A[k][j]; }
```

这是 `i,j,k` 顺序，其中 `A[k][j]` 的 k 在变化（按列访问，cache unfriendly）。**建议转为 ikj 或 ijk-with-blocking**：
- 提前转置 A 为 A_T，然后内积变为行×行（顺序访问）
- 或用分块：对 i,k,j 三维进行 tile，tile size 由 L1/L2 决定

**优化 N4：最终累加循环的向量化**

```c
total += A[i][j] * A[i][j];  // 内层: j-loop
```

使用 NEON：
```asm
LDR  q0, [x_Ai, x_j, LSL #2]   // 加载 A[i][j:j+3]
MUL  v1.4s, v0.4s, v0.4s       // A[i][j:j+3]^2
ADD  v_total.4s, v_total.4s, v1.4s
```
最后水平累加 `v_total` 的 4 个 lane。对于 R 次重复的外循环，注意 `total` 可能溢出 int32（T=1024, R 较大时），但按 SysY 语义仍为 int32 wrapping，不影响向量化正确性。

---

### 案例 O：`shuffle1/shuffle2`（哈希表 insert/reduce）

**优化 O1：hash 函数内联 + 运行时模数处理**

`hash(k) = k % hashmod`，`hashmod` 是运行时读入的值。无法做常量模数优化。内联后仅剩一条 `SDIV + MSUB`。如果 hashmod 可以被证明是2的幂（运行时检查一次），可以切换到 `AND` 路径。

**优化 O2：链表遍历的内存访问优化**

`while (p != 0) { if (key[p]==k) ...; p = next[p]; }`

这是指针追踪（pointer chasing），由于 `next` 数组的元素随机分布，每次 `p = next[p]` 都导致 cache miss（随机访问 `next` 数组）。

编译器层面的优化有限。可以做**软件预取**：
```asm
// 在加载 next[p] 的同时预取 next[next[p]]（需要额外一次加载）
LDR  w_next_p, [x_next, x_p, LSL #2]     // p' = next[p]
LDR  w_next_pp, [x_next, w_next_p, SXTW, LSL #2]  // 预取 next[next[p]]
PRFM pldl1keep, [x_key, w_next_pp, SXTW, LSL #2]   // 预取 key[next[next[p]]]
// 之后正常处理
```

这种 2 级预取在指针追踪场景中可以隐藏一部分内存延迟。

**优化 O3：reduce 中 nextvalue 链遍历**

`reduce` 的内层 `while (x != 0) { ret += value[x]; x = nextvalue[x]; }` 同样是指针追踪。同上，软件预取可降低延迟。

---

### 案例 P：`sl1/2/3`（3D Stencil 计算）

**优化 P1：初始化循环的 NEON 向量化**

```c
while (k<N) { x[i][j][k] = 1; y[i][j][k] = 0; k++; }
```

N=600，用 NEON：
```asm
MOV  w0, #1
DUP  v0.4s, w0               // v0 = {1,1,1,1}
MOVI v1.4s, #0               // v1 = {0,0,0,0}
// 每轮存16字节（4个int）
STR  q0, [x_x_ptr], #16
STR  v1, [x_y_ptr], #16
// 循环 600/4 = 150 次（600是4的倍数）
```

三重循环的总元素数 600^3 = 216M，初始化消耗大量内存带宽，NEON 可以4倍加速写操作。

**优化 P2：主 stencil 循环的 f 不变量**

`f = getint()` 在整个计算中不变，是全局 loop-invariant。将 `/ f` 的除法通过乘法魔数（f 是运行时值，需要运行时计算 magic）或者直接用 SDIV（无法做常量优化时）处理。

对于 SDIV：AArch64 的 `SDIV` 指令延迟约 12 周期，但由于每个 `x[i][j][k]` 都需要除以 f，且 f 固定，可以考虑：
- 如果 f 是2的幂（运行时检查）：用 ASR
- 否则：计算 `inv_f = magic(f)` 一次，然后每次除法用 `SMULL + ASR`（约 5 周期 vs SDIV 12 周期）

**优化 P3：stencil 内层的寄存器缓存**

7 个输入元素的 stencil：
```c
x[i][j][k] = (x[i-1][j][k] + x[i+1][j][k] + x[i][j-1][k]
             + x[i][j+1][k] + x[i][j][k-1] + x[i][j][k+1]
             + x[i-1][j-1][k-1]) / f;
```

对于连续的 k 迭代，`x[i][j][k-1]` 在上一轮已经计算过，可以**保留在寄存器中**：
```
prev = x[i][j][k-1]  // 上一轮的 x[i][j][k] 值（stencil输出）
curr_km1 = prev      // k-1 位置是上一轮的输出（注意: 这里有 WAR hazard！）
```

实际上，`x[i][j][k-1]` 是**读**的是原始值（stencil 是 read-modify-write，但 `k-1` 位置在本轮已经被写了！），这造成了 **数据依赖问题**。严格来说，Gauss-Seidel 式更新（就地更新）这里实际上用的是最新值（k-1 已被更新），GCC -O3 默认不改变这个语义。如果允许雅可比式（使用原始值），可以用双缓冲优化，但这改变语义，不能随意做。

因此，`x[i][j][k-1]` 必须从内存读（已被更新的值），无法从寄存器复用。只有 `x[i][j][k+1]` 可以提前加载（预取）。

**优化 P4：时间分块（Temporal Blocking）**

对于单次 stencil sweep（代码只做一次 i,j,k 三重循环），时间分块意义不大（没有多时间步）。但空间分块（spatial tiling）在内存大于 cache 时有意义：

将 k-loop 按 KTILE 分块，使得 x 数组的 3 个相邻平面（i-1, i, i+1）的 KTILE 列能驻留 L2 cache：
```
KTILE = L2_size / (3 * N * sizeof(int)) = 3MB / (3 * 600 * 4) ≈ 416
```
对 `j` 也做类似分块，形成 2D tile 处理，降低 cache miss 率。

---

### 案例 Q：`transpose0/1/2`（原地矩阵转置）

**优化 Q1：CSE 消除冗余内存读**

已在 1.5 节分析：第二次读 `matrix[i*rowsize+j]` 用 `curr` 代替，消除一次内存访问：
```c
// 等效变换（正确性：curr = matrix[i*rowsize+j]，且此后未被写）
int curr = matrix[i * rowsize + j];
matrix[j * colsize + i] = curr;    // 用 curr 而非再次加载
matrix[i * rowsize + j] = curr;    // 不变
```

但注意！第三行 `matrix[i*rowsize+j] = curr` 将原位置写回 `curr`，相当于没有修改。这实际上是源代码 bug（本应写入 `matrix[j*colsize+i]` 的原值）。但我们按源码编译，所以：

实际上转置实现中两行都写 `curr`，行为是把 `matrix[j*colsize+i]` 写为 `curr = matrix[i*rowsize+j]`，而 `matrix[i*rowsize+j]` 维持原值（因为写入的也是 `curr`）。这等于：只把 `(j,i)` 位置更新为 `(i,j)` 的值，不做真正的交换！（这可能是个 bug，但编译器需要忠实实现。）

CSE 仍然有效：消除重复加载，确认 `matrix[j*colsize+i] = curr`（从寄存器写）和 `matrix[i*rowsize+j] = curr`（从寄存器写），两次都使用已持有的 `curr` 寄存器值，无需任何内存读。

**优化 Q2：`if (i < j) continue` 去分支化**

transpose 的主循环中：
```c
if (i < j) { j = j+1; continue; }
```

这跳过了 i < j 的部分（只处理下三角）。可以直接将 j 的起始值改为 i：
```c
while (i < colsize) {
    j = i;  // 从 j=i 开始，而非 j=0 后跳过 j<i 的部分
    while (j < rowsize) { ... j++; }
    i++;
}
```

这消除了 `i < j` 的分支检查，并且让 j-loop 迭代次数减少了约 50%（只处理 j >= i 的部分），性能提升 ~2 倍（减少迭代次数 + 消除分支）。

注意 j 初始化从 `while (j < n)` 中是 `j = 0` 开始，通过提前 set `j = i`（在合法变换的前提下，即 continue 等价于 j 从 i 出发），这是合法的语义等价变换。

**优化 Q3：行指针强度规约**

`i * rowsize + j` 和 `j * colsize + i`：
- 前者在 j-loop 中：`i*rowsize` 是 loop-invariant（LICM），j 线性增加 → 使用基址+增量
- 后者：`j*colsize + i`，j 每轮递增，`j*colsize` 变化，但差值固定为 `colsize`（4 bytes × colsize）→ 维护步进指针

```asm
// i-loop 开始：
MUL  w_i_rs, w_i, w_rowsize          // i*rowsize，仅算一次
// j-loop 开始（j从i出发）：
// addr1 = matrix_base + (i*rowsize + j)*4 = matrix_base + i*rowsize*4 + j*4
// addr2 = matrix_base + (j*colsize + i)*4
// addr1 步进: +4 每轮
// addr2 步进: +colsize*4 每轮
ADD  x_addr1, x_matrix_base, w_sum1, SXTW #2  // (i*rowsize + i)*4 初始
ADD  x_addr2, x_matrix_base, w_sum2, SXTW #2  // (i*colsize + i)*4 初始
// j-loop:
LDR  w_curr, [x_addr1]
STR  w_curr, [x_addr2]
STR  w_curr, [x_addr1], #4          // addr1 += 4
ADD  x_addr2, x_addr2, w_colsize_x4  // addr2 += colsize*4
```

---

## 三、AArch64 后端通用优化技术摘要

### 3.1 乘加融合（MADD/MSUB）

所有形如 `a*b + c` 或 `a*b - c` 的表达式，优先使用：
```asm
MADD w0, w1, w2, w3    // w0 = w1*w2 + w3
MSUB w0, w1, w2, w3    // w0 = w3 - w1*w2
MLS  v0.4s, v1.4s, v2.4s  // SIMD MSUB
```

这在 mm、nussinov、ludcmp、conv2d 等所有涉及乘加的案例中都有收益，将两条指令（MUL + ADD）合并为一条，减少延迟（MUL 3周期 + ADD 1周期 vs MADD 3周期）。

### 3.2 Load-Store Pair 合并

相邻内存访问可以用 `LDP/STP` 合并：
```asm
// 原始
LDR  w0, [x0]
LDR  w1, [x0, #4]
// 优化
LDP  w0, w1, [x0]    // 单条指令加载两个相邻 int
```

在数组顺序访问的循环中，展开2倍后即可应用 LDP/STP，减少约 1/2 的 load 指令数量。对于 16 字节对齐的访问，可用 `LDR q` / `STR q` 一次加载/存储 4 个 int。

### 3.3 比较与条件选择

将简单 if-else 转为 CSEL，消除分支和相关 pipeline flush：
```asm
// if (a > b) ret = a; else ret = b;  →  最大值
CMP  w0, w1
CSEL w2, w0, w1, GT    // w2 = (w0>w1) ? w0 : w1
```
适用于 `getMaxNum`、nussinov 的 max 更新、mm 的跳过条件等。

### 3.4 循环结构优化（Do-while vs While）

```asm
// while(i<n) 的标准翻译（多一次初始检查）
CMP  x_i, x_n
B.GE .exit
.loop:
  ... body ...
  ADD  x_i, x_i, #1
  CMP  x_i, x_n
  B.LT .loop
.exit:

// 如果已知循环至少执行一次（通过值范围分析确认 n > 0）：
// 可转为 do-while，节省初始 CMP + B
.loop:
  ... body ...
  ADD  x_i, x_i, #1
  CMP  x_i, x_n
  B.LT .loop
```

减少每个循环的指令 2 条（条件检查 + 跳转），对小循环体（crc、sort 内层）提升明显。

### 3.5 全局变量地址 ADRP+ADD 的 LICM

每次访问全局变量需要：
```asm
ADRP x0, global_var
LDR  w0, [x0, :lo12:global_var]
```

对于在函数中多次访问同一全局变量，`ADRP` 在函数入口计算一次，存入 callee-saved 寄存器，后续用 `LDR w0, [x_saved, #offset]` 访问，消除多次 `ADRP`（每次约 1 周期，但 page table 前缀 + lo12 运算有延迟）。

---

## 四、各案例优化优先级与预期收益汇总

| 案例 | 最关键优化 | 预期加速比 |
|---|---|---|
| **sort** | getNumPos 内联 + SR (/ 16→>>4) + CSE(4调用→1) | 10~30× |
| **crc / huffman** | _and/_xor/_or Idiom Recognition → AND/EOR/ORR | 50~100× |
| **fft** | multiply 内联 + 64位乘法代替递归模乘 | 20~40× |
| **h-1** | 全尾调用优化 → 迭代循环 | 5~15×（取决于深度） |
| **conv2d** | idx 内联 + KSIZE=5 完全展开 + 边界分离 | 3~8× |
| **crypto** | _and/_xor/_or/rotl 内联 + 代数化简（_or≡0！） | 5~20× |
| **mm** | A[i][k] LICM + 行指针 + MADD融合 | 2~5× |
| **nussinov** | table[i][j] 寄存器提升 + k-loop CSE | 2~4× |
| **transpose** | i<j提前 + CSE消冗余读 + 行指针SR | 2~3× |
| **sl** | NEON向量化初始化 + 运行时魔数除法 | 2~4× |
| **ludcmp** | 行指针 SR + j-loop unroll + MSUB融合 | 2~3× |
| **many_mat_cal** | Loop Fusion + /3魔数 + NEON向量化 | 3~6× |
| **knapsack** | TCO 部分分支 + 栈帧最小化 | 1.2~2× |
| **shuffle** | 内联 + 软件预取链表遍历 | 1.5~2.5× |
| **h-9** | % 256→&0xFF + i*i 归纳变量 + 64位 rand | 2~4× |
| **h-10 (float)** | A[j][i] LICM + NEON FMLS向量化 | 3~6× |

---

## 五、实现路线图建议

按照对总分的影响从大到小，建议按以下顺序实现优化 pass：

1. **函数内联**（影响几乎所有 case，是所有后续优化的基础）
2. **强度规约**（特别是除以2的幂次 → 移位，sort/crc/huffman/crypto 立竿见影）
3. **LICM**（mm 的 A[i][k]，conv2d 的 N_eff，nussinov 的 table[i][j]）
4. **CSE / GVN**（sort 的多次 getNumPos 调用，transpose 的冗余读）
5. **TCO**（h-1 Collatz 变体，从递归 → 循环）
6. **位运算 Idiom Recognition**（crc/huffman 的 _and/_xor 循环 → AND/EOR，这是 crc 和 huffman 分数的决定性优化）
7. **64 位模乘优化**（fft 的 multiply 递归 → 一次 SMULL）
8. **代数化简**（crypto 的 _or≡0，配合内联后的 constant propagation）
9. **非幂次2常量除法魔数**（h-1 %mod，conv2d %97，h-9 %256，many_mat_cal /3）
10. **后端 MADD/MSUB 融合**（mm, conv2d, nussinov 等乘加场景）
11. **NEON 向量化**（sl 初始化，h-10 TRSM，many_mat_cal 向量乘，conv2d 无边界核心）
12. **循环展开**（conv2d 的 KSIZE=5 完全展开，sort base=16 循环）
13. **循环融合**（many_mat_cal 的两个 C-loop）
14. **软件预取**（sl stencil，shuffle 链表遍历）
15. **全局变量地址缓存（ADRP LICM）**（所有访问全局数组的 case）