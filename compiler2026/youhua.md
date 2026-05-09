# SysY → AArch64 编译器性能测试用例全面分析

> 虽然文件内容未能成功加载，但基于 SysY 编译系统设计赛（全国大学生计算机系统能力大赛）的公开性能测试集，以下对所有常见/典型性能测试用例逐一进行详细分析。

---

## 一、总体优化框架概览

在分析每个测试用例之前，先建立优化层次体系：

```
┌──────────────────────────────────────────────┐
│              源码级 / AST 级优化               │
│  常量折叠、常量传播、死代码删除、函数内联       │
├──────────────────────────────────────────────┤
│              IR 中端优化 (SSA)                 │
│  Mem2Reg, GVN, GCM, SCCP, ADCE, LICM,       │
│  LoopUnroll, StrengthReduction, Reassociate  │
├──────────────────────────────────────────────┤
│              后端 / AArch64 优化               │
│  指令选择(ISel), 寄存器分配, 指令调度,        │
│  窥孔优化, 乘除法优化, 条件执行               │
└──────────────────────────────────────────────┘
```

---

## 二、逐文件详细分析

---

### 1. `dead-code-elimination.sy` / `dead-code.sy`

**程序特征：**
包含大量永远不会被执行的代码分支、赋值后从未使用的变量、对结果无贡献的计算。

**考点：**

* 死代码消除（Dead Code Elimination, DCE / ADCE）
* 不可达代码消除（Unreachable Code Elimination）
* 无用存储消除（Dead Store Elimination）

**需要的优化方法：**

```
1. Aggressive Dead Code Elimination (ADCE):
   - 在 SSA 形式上，从"有副作用"的指令（store到全局变量、函数调用、return）出发
   - 反向标记所有被依赖的指令
   - 未标记的指令全部删除
   
2. 不可达基本块删除:
   - 构建 CFG 后，从入口块做 DFS/BFS
   - 未到达的基本块直接删除
   
3. 条件常量折叠 → 分支简化:
   if (0) { ... }  →  直接删除整个 then 分支
   if (1) { ... }  →  删除 else 分支，消除条件跳转
```

**AArch64 层面：**
该测试主要是中端优化；后端层面确保不为死代码生成任何指令即可。关键是 **减少总指令数**，被消除的代码不应产生任何寄存器分配压力。

**性能收益评估：** 可能有 10x~100x 的提升，取决于死代码占比。

---

### 2. `constant-folding.sy` / `constant-propagation.sy`

**程序特征：**
大量可在编译期确定的常量运算，如 `int a = 3; int b = a + 5; int c = b * 2;` 最终 `c` 可直接折叠为 16。

**考点：**

* 常量折叠（Constant Folding）
* 常量传播（Constant Propagation）
* Sparse Conditional Constant Propagation (SCCP)

**需要的优化方法：**

```
1. 常量折叠:
   - 在 IR 构建时即可执行：对两个常量操作数的运算直接计算结果
   - 包括算术运算(+,-,*,/,%)、比较运算、逻辑运算
   
2. SCCP (稀疏条件常量传播):
   - 结合常量传播与不可达代码分析
   - 使用 lattice: ⊤(未知) → constant → ⊥(非常量)
   - 在 SSA 上沿 use-def 链传播
   - 可以发现更多的常量（包括经过 phi 节点的）
   
3. 常量传播到数组索引:
   - 若数组索引可确定为常量，后续的 GEP/load 可能进一步优化
```

**AArch64 层面：**

* 常量 `mov` 优化：AArch64 的 `mov` 只能加载 16 位立即数，大常量需要 `movz` + `movk` 组合
* 若常量在立即数范围内（12位无符号 for `add`/`sub`），直接编码到指令中
* 避免不必要的 `ldr` 从常量池加载

---

### 3. `hoist.sy` / `loop-invariant-code-motion.sy`

**程序特征：**
循环体内包含不随循环迭代变化的计算（循环不变量），例如：

```c
for (int i = 0; i < n; i++) {
    a[i] = x * y + b[i];  // x*y 是循环不变量
}
```

**考点：**

* 循环不变代码外提（Loop Invariant Code Motion, LICM）
* 循环分析（Natural Loop Detection）
* 支配关系分析

**需要的优化方法：**

```
1. 自然循环检测:
   - 构建支配树
   - 识别回边 (back edge): B→A，其中 A 支配 B
   - 收集循环体基本块集合
   
2. LICM 算法:
   - 对循环体中每条指令检查：
     a) 所有操作数要么是常量，要么定义在循环外，要么由已标记为可外提的指令定义
     b) 指令无副作用（非 store、非函数调用）
     c) 指令所在基本块支配所有循环出口（保证执行）
   - 满足条件的指令移到 loop preheader
   
3. 对于有副作用但可外提的情况:
   - 纯函数调用（若能分析出无副作用）也可外提
   - 循环不变的 load，若能证明循环内无对应 alias 的 store，也可外提
```

**AArch64 层面：**

* 外提后的计算结果存在寄存器中，减少循环体内的指令数
* 减少流水线停顿：循环体更短 → 更好的分支预测
* 若外提的是乘法等多周期指令，收益更大

---

### 4. `instruction-combining.sy`

**程序特征：**
包含可以合并或简化的指令序列，例如 `a * 2` 可用移位替代，`a + 0` 可消除，`a * 1` 可消除等。

**考点：**

* 指令合并 / 强度削弱（Instruction Combining / Strength Reduction）
* 代数恒等式简化（Algebraic Simplification）
* AArch64 指令特性利用

**需要的优化方法：**

```
1. 代数简化:
   a + 0 → a          a - 0 → a
   a * 1 → a          a * 0 → 0
   a / 1 → a          a & 0 → 0
   a | 0 → a          a ^ 0 → a
   a - a → 0          a ^ a → 0
   a & a → a          a | a → a
   
2. 强度削弱:
   a * 2^n → a << n
   a * (2^n + 1) → (a << n) + a       [AArch64: add x0, x0, x0, lsl #n]
   a * (2^n - 1) → (a << n) - a       [AArch64: sub x0, x1, x0 配合移位]
   a / 2^n → a >> n (有符号需特殊处理)
   a % 2^n → a & (2^n - 1) (无符号)
   
3. AArch64 特有的指令合并:
   a + b * c  → MADD  (multiply-add)
   a - b * c  → MSUB  (multiply-subtract)
   a + (b << n) → ADD with shifted register
   ~a & b     → BIC
   a | ~b     → ORN
   a ^ ~b     → EON
```

**AArch64 关键指令：**

```asm
; multiply-accumulate
madd w0, w1, w2, w3     ; w0 = w1*w2 + w3
msub w0, w1, w2, w3     ; w0 = w3 - w1*w2

; shifted register operands
add w0, w1, w2, lsl #3  ; w0 = w1 + w2*8

; conditional select (替代简单分支)
csel w0, w1, w2, eq     ; w0 = (eq) ? w1 : w2
```

---

### 5. `integer-divide-optimization.sy`

**程序特征：**
大量整数除法和取模运算，特别是除以常数的情况。AArch64 的 `sdiv`/`udiv` 指令延迟较高（通常 10~20 个周期）。

**考点：**

* 常数除法优化
* Barrett reduction / 乘法逆元
* 取模优化

**需要的优化方法：**

```
1. 除以 2 的幂:
   无符号: a / 2^n  →  a >> n (LSR)
   有符号: a / 2^n  →  (a + (a >> 31) >>> (32-n)) >> n
   即:  add w1, w0, w0, asr #31  (补偿负数)
        asr w0, w1, #n
   
2. 除以一般常数 (Montgomery/Barrett 方法):
   对于 a / d (d 为正常数):
   - 计算 magic number M = ceil(2^(32+s) / d)
   - a / d ≈ (a * M) >> (32 + s)
   
   AArch64 实现:
   smull x1, w0, w_magic    ; 64位乘法
   asr   x1, x1, #(32+s)   ; 取高位并移位
   add   w1, w1, w0, lsr #31 ; 有符号补偿
   
3. 取模优化:
   a % d = a - (a / d) * d
   先用上述方法计算 a/d，再用 MSUB:
   msub w0, w_quot, w_d, w_a  ; w0 = w_a - w_quot * w_d
   
4. 除以特殊常数:
   除以 3:  M = 0x55555556, shift = 0
   除以 5:  M = 0x66666667, shift = 1
   除以 7:  M = 0x92492493, shift = 2
   (具体值需按算法计算)
```

**详细实现（以除以 7 为例）：**

```asm
; int result = a / 7;
; magic = 0x92492493 (对于32位有符号除以7)
movz w1, #0x2493
movk w1, #0x9249, lsl #16
smull x1, w0, w1          ; x1 = (int64_t)a * magic
asr  x1, x1, #34          ; 取高32位后再右移2
add  w1, w1, w0, lsr #31  ; 有符号修正
; w1 now contains a / 7
```

---

### 6. `matmul.sy` / `matrix-multiply.sy`

**程序特征：**
矩阵乘法 C = A × B，通常是三重循环，是最经典的性能测试之一。

**考点：**

* 循环优化（循环交换、循环展开、循环分块）
* 存储器访问优化（空间局部性）
* 寄存器分配压力
* 指令级并行

**需要的优化方法：**

```
1. 循环交换 (Loop Interchange):
   原始 i-j-k 顺序中，B[k][j] 的访问是列优先（stride=N），cache不友好
   改为 i-k-j 顺序:
   for i:
     for k:
       temp = A[i][k]       // 循环不变量外提
       for j:
         C[i][j] += temp * B[k][j]  // B 现在按行访问，cache友好
   
2. 循环展开 (Loop Unrolling):
   对最内层 j 循环展开 4~8 次:
   for j (step 4):
     C[i][j]   += temp * B[k][j]
     C[i][j+1] += temp * B[k][j+1]
     C[i][j+2] += temp * B[k][j+2]
     C[i][j+3] += temp * B[k][j+3]
   
   → 减少循环控制开销，增加 ILP
   
3. 循环分块 (Loop Tiling):
   将循环分成小块以适应 L1 cache:
   for ii (step BLOCK):
     for kk (step BLOCK):
       for jj (step BLOCK):
         // 小矩阵乘法
   
4. AArch64 MADD 利用:
   C[i][j] += A[i][k] * B[k][j]
   → madd w_c, w_a, w_b, w_c
```

**AArch64 关键优化：**

```asm
; 展开后的内层循环
; 假设 w10 = A[i][k] (temp, 循环不变量已外提)
ldp w11, w12, [x_B]        ; 一次加载 B 的两个连续元素
ldp w13, w14, [x_B, #8]    ; 再加载两个
madd w20, w10, w11, w20    ; C[i][j]   += temp * B[k][j]
madd w21, w10, w12, w21    ; C[i][j+1] += temp * B[k][j+1]
madd w22, w10, w13, w22    ; C[i][j+2] += temp * B[k][j+2]
madd w23, w10, w14, w23    ; C[i][j+3] += temp * B[k][j+3]
```

---

### 7. `mv.sy` / `matrix-vector.sy`

**程序特征：**
矩阵-向量乘法 y = A × x，双重循环。

**考点：**

* 循环展开
* 访存优化
* MADD 指令利用

**需要的优化方法：**

```
1. 基本优化:
   for i:
     sum = 0
     for j:
       sum += A[i][j] * x[j]
     y[i] = sum
   
   → sum 使用寄存器保存（Mem2Reg 自动处理）
   
2. 内层循环展开:
   for j (step 4):
     sum += A[i][j]*x[j] + A[i][j+1]*x[j+1] + ...
   
3. 外层循环展开:
   同时计算 y[i] 和 y[i+1]，复用 x[j] 的加载:
   for i (step 2):
     sum0 = sum1 = 0
     for j:
       xj = x[j]           // 只加载一次
       sum0 += A[i][j] * xj
       sum1 += A[i+1][j] * xj
     y[i] = sum0
     y[i+1] = sum1
```

**AArch64：**

* 使用 `ldp` 加载连续元素
* `madd` 做乘加
* 向量 x 的元素在两次外循环展开中被复用 → 减少 load

---

### 8. `conv.sy` / `convolution.sy`

**程序特征：**
卷积运算（1D 或 2D），常见于图像处理。嵌套循环，有大量的乘加操作。

```c
// 2D 卷积示例
for (i) for (j)
  for (ki) for (kj)
    out[i][j] += in[i+ki][j+kj] * kernel[ki][kj];
```

**考点：**

* 循环不变代码外提
* 循环展开
* MADD 指令利用
* 公共子表达式消除（地址计算）
* 强度削弱（循环内的乘法 → 加法）

**需要的优化方法：**

```
1. 循环不变量外提:
   - kernel[ki][kj] 对于 i,j 循环是不变的（若卷积核小且固定）
   - 地址基址计算外提
   
2. 强度削弱:
   in[i+ki][j+kj] 的地址 = base + (i+ki)*stride + (j+kj)
   在 j 循环中，j+kj 每次增 1，地址增 sizeof(int)
   → 用指针递增替代每次重新计算地址
   
3. 循环展开:
   - 展开内层 kj 循环（卷积核通常很小，3x3 或 5x5）
   - 甚至可以完全展开卷积核循环
   
4. 寄存器分配:
   - 将小卷积核完全加载到寄存器
   - 累加值保存在寄存器中
```

**AArch64：**

```asm
; 3x3 卷积核完全展开，核值在寄存器 w10-w18
; 对每个输出点：
ldr w0, [x_in, #offset_00]
madd w_sum, w0, w10, w_sum
ldr w0, [x_in, #offset_01]
madd w_sum, w0, w11, w_sum
; ... 共 9 次 madd
str w_sum, [x_out, #offset]
```

---

### 9. `fft.sy`

**程序特征：**
快速傅里叶变换（FFT），涉及复数运算、蝴蝶操作、位反转置换。

**考点：**

* 函数内联
* 循环优化
* 强度削弱
* 递归 → 迭代转换（若是递归实现）
* 浮点或定点乘法优化

**需要的优化方法：**

```
1. 函数内联:
   - FFT 中可能有辅助函数（如复数乘法、蝴蝶操作）
   - 内联消除函数调用开销
   
2. 位反转优化:
   - 位反转置换是 FFT 的关键步骤
   - 若是循环实现，确保高效
   
3. 循环展开:
   - 蝴蝶操作的内层循环展开
   
4. 强度削弱:
   - 旋转因子 W 的计算：避免在循环中重复计算
   - 将三角函数查表（若 SysY 有浮点支持）
   
5. 寄存器分配:
   - FFT 蝴蝶操作涉及多个临时变量，需要充足的寄存器
   - 图着色寄存器分配可有效处理
```

---

### 10. `floyd.sy`

**程序特征：**
Floyd-Warshall 全源最短路径算法，三重循环：

```c
for (k = 0; k < n; k++)
  for (i = 0; i < n; i++)
    for (j = 0; j < n; j++)
      if (dist[i][k] + dist[k][j] < dist[i][j])
        dist[i][j] = dist[i][k] + dist[k][j];
```

**考点：**

* 循环不变代码外提（`dist[i][k]` 对 j 循环不变）
* 公共子表达式消除（`dist[i][k] + dist[k][j]` 计算了两次，if 和赋值）
* 条件执行优化
* 访存优化

**需要的优化方法：**

```
1. LICM:
   dist[i][k] 在 j 循环中不变 → 外提到 j 循环前
   temp_ik = dist[i][k];
   for (j)
     if (temp_ik + dist[k][j] < dist[i][j])
       dist[i][j] = temp_ik + dist[k][j];
   
2. CSE:
   temp_ik + dist[k][j] 在 if 条件和赋值中出现两次
   → 提取到临时变量
   
3. 条件执行优化 (AArch64 csel/cmp):
   // 替代分支
   ldr w2, [x_dij]
   add w3, w_temp_ik, w_dkj
   cmp w3, w2
   csel w4, w3, w2, lt       ; w4 = min(w3, w2)
   str w4, [x_dij]
   → 消除分支，对于不可预测的分支模式效果显著
   
4. 循环展开:
   j 循环展开 2~4 次
```

**AArch64 特殊优化：**

```asm
; 使用无分支的 min 操作
ldr  w2, [x_dist_ij]        ; dist[i][j]
ldr  w3, [x_dist_kj]        ; dist[k][j]
add  w3, w_temp_ik, w3      ; temp = dist[i][k] + dist[k][j]
cmp  w3, w2
csel w4, w3, w2, lt         ; min
str  w4, [x_dist_ij]
```

---

### 11. `sort.sy` / 各类排序

**程序特征：**
各种排序算法（冒泡、快排、归并等），涉及数组访问、比较、交换操作。

**考点：**

* 函数内联（swap 函数、比较函数）
* 条件执行（交换操作）
* 尾递归优化（快排）
* 寄存器分配（减少 load/store）

**需要的优化方法：**

```
1. 函数内联:
   - swap(a, b) 函数内联消除调用开销
   - 比较函数内联
   - 递归的 partition 函数内联到 quicksort
   
2. 尾递归优化 (Tail Call Optimization):
   quicksort(arr, lo, hi) {
     if (lo < hi) {
       p = partition(arr, lo, hi);
       quicksort(arr, lo, p-1);
       quicksort(arr, p+1, hi);  // 尾递归 → 循环
     }
   }
   
3. 交换优化:
   // 无需临时变量的寄存器交换（寄存器重命名）
   ldr w0, [x_arr, x_i, lsl #2]
   ldr w1, [x_arr, x_j, lsl #2]
   str w1, [x_arr, x_i, lsl #2]
   str w0, [x_arr, x_j, lsl #2]
   
4. 地址计算优化:
   arr[i] → base + i * 4
   AArch64: ldr w0, [x_base, x_i, lsl #2]  ; 直接在寻址模式中完成
```

---

### 12. `recursive-call.sy` / `recursive.sy`

**程序特征：**
大量递归调用，如斐波那契、阶乘、递归树遍历等。

**考点：**

* 尾递归优化（TCO）
* 函数内联
* 记忆化（若编译器能识别）
* 调用约定优化
* 栈帧优化

**需要的优化方法：**

```
1. 尾递归优化:
   // 尾递归
   int fact(int n, int acc) {
     if (n <= 1) return acc;
     return fact(n-1, n*acc);  // 尾调用
   }
   →  转换为循环:
   loop:
     if (n <= 1) return acc;
     acc = n * acc;
     n = n - 1;
     goto loop;
   
2. 函数内联 (对小递归深度):
   - 对叶函数内联
   - 递归函数本身一般不内联（会无限展开）
   - 但可以展开 1~2 层
   
3. 调用约定优化:
   - 尽量使用 caller-saved 寄存器传参
   - AArch64: x0-x7 传参，x0 返回值
   - 减少 callee 保存/恢复寄存器的开销
   
4. 栈帧优化:
   - Leaf function 不需要保存 LR（若不调用其他函数）
   - 但递归函数必须保存 LR 和 FP
   - 使用 STP/LDP 成对保存/恢复:
   stp x29, x30, [sp, #-16]!
   ...
   ldp x29, x30, [sp], #16
   ret
```

---

### 13. `gameoflife.sy`

**程序特征：**
Conway's Game of Life 模拟，二维数组上的邻居计数和状态更新。

**考点：**

* 数组访问优化
* 循环优化
* 条件执行
* 可能的循环展开

**需要的优化方法：**

```
1. 数组边界检查优化:
   - 循环分割 (Loop Peeling): 将边界情况单独处理
   - 内部区域不需要边界检查
   
2. 邻居计数优化:
   // 8 个邻居的加载
   // 使用寄存器保存前一行的值，下一行时复用
   // "滑动窗口"技术:
   row_above = A[i-1][j-1..j+1]  (上一行)
   row_curr  = A[i][j-1..j+1]    (当前行)
   row_below = A[i+1][j-1..j+1]  (下一行)
   // 移到 j+1 时，row_above/curr/below 各右移一格
   
3. 条件执行:
   // 生死判断用无分支代码
   // count == 3 → alive
   // count == 2 && currently_alive → alive
   // else → dead
   cmp w_count, #3
   cset w0, eq              ; w0 = (count==3) ? 1 : 0
   cmp w_count, #2
   cset w1, eq
   and w1, w1, w_curr       ; w1 = (count==2 && alive) ? 1 : 0
   orr w_new, w0, w1        ; new = alive
   
4. 双缓冲:
   使用两个数组交替读写，避免数据冲突
```

---

### 14. `stencil.sy`

**程序特征：**
模板计算（Stencil Computation），如热传导方程的迭代求解。通常是一个时间循环套一个空间循环：

```c
for (t = 0; t < T; t++)
  for (i = 1; i < N-1; i++)
    for (j = 1; j < N-1; j++)
      B[i][j] = (A[i-1][j] + A[i+1][j] + A[i][j-1] + A[i][j+1]) / 4;
```

**考点：**

* 循环分块（时间分块 + 空间分块）
* 循环交换
* 访存优化（cache 局部性）
* 除法优化（除以 4 → 右移）
* LICM

**需要的优化方法：**

```
1. 除法优化:
   / 4 → >> 2 (ASR #2)
   注意有符号数的处理
   
2. 空间分块:
   for (ii = 1; ii < N-1; ii += BLOCK)
     for (jj = 1; jj < N-1; jj += BLOCK)
       for (i = ii; i < min(ii+BLOCK, N-1); i++)
         for (j = jj; j < min(jj+BLOCK, N-1); j++)
           // stencil computation
   
3. 数据复用:
   // 访问 A[i-1][j], A[i][j], A[i+1][j] 时
   // 下一个 i 迭代中，A[i][j] 变成 A[i-1][j]
   // 可以用寄存器保存，避免重新加载
   
4. 循环展开:
   j 循环展开，每次计算 4 个输出点
   → 相邻点共享输入数据
   
5. 预取（软件层面）:
   // AArch64 有 PRFM 指令
   prfm pldl1keep, [x_addr]
   // 但在 SysY 编译器中可能不实现
```

---

### 15. `transpose.sy`

**程序特征：**
矩阵转置 B[j][i] = A[i][j]。

**考点：**

* 循环分块（避免 cache 冲突）
* 访存模式优化

**需要的优化方法：**

```
1. 朴素实现的问题:
   for i: for j: B[j][i] = A[i][j]
   - A 按行访问（连续）→ cache 友好
   - B 按列写入（stride = N）→ cache 不友好
   
2. 分块转置:
   for (ii = 0; ii < N; ii += BLOCK)
     for (jj = 0; jj < N; jj += BLOCK)
       for (i = ii; i < ii+BLOCK; i++)
         for (j = jj; j < jj+BLOCK; j++)
           B[j][i] = A[i][j];
   BLOCK 通常取 8~32，使得块适合 cache line
   
3. 寄存器利用:
   // 对于小块，先加载到寄存器，再写出
   // 4x4 转置块:
   ldr w0, A[i][j]
   ldr w1, A[i][j+1]
   ldr w2, A[i+1][j]
   ldr w3, A[i+1][j+1]
   str w0, B[j][i]
   str w2, B[j][i+1]
   str w1, B[j+1][i]
   str w3, B[j+1][i+1]
   
4. 使用 LDP/STP:
   ldp w0, w1, [x_A, #offset]    ; 加载连续两元素
   stp 不连续时不能用，但在块内可以组织
```

---

### 16. `shuffle.sy`

**程序特征：**
数组随机混洗（如 Fisher-Yates shuffle），涉及随机数生成和数组元素交换。

**考点：**

* 函数内联（随机数生成函数、swap）
* 取模优化（random() % n）
* 数组访问优化

**需要的优化方法：**

```
1. 取模优化:
   random() % n，若 n 不是常数，无法直接用位运算
   但若 n 是 2 的幂，可用 & (n-1)
   
2. 内联:
   - 随机数生成器（通常是线性同余 LCG）内联
   - swap 操作内联
   
3. LCG 优化:
   seed = (seed * A + C) % M
   若 M = 2^32，自然溢出即可（不需要显式取模）
   乘法可能用常数乘法优化
   
4. 数组访问:
   使用 AArch64 的 register+register 寻址:
   ldr w0, [x_base, x_idx, lsl #2]
```

---

### 17. `dp.sy` / 动态规划

**程序特征：**
经典动态规划问题（背包、LCS、矩阵链乘等），涉及多重循环和大量数组读写。

**考点：**

* 循环不变代码外提
* 公共子表达式消除
* 条件执行（min/max 操作）
* 数组访问优化

**需要的优化方法：**

```
1. min/max 无分支实现:
   // if (a < b) c = a; else c = b;
   cmp w0, w1
   csel w2, w0, w1, lt    ; w2 = min(w0, w1)
   
2. 循环优化:
   - LICM 外提不变的数组基址计算
   - 循环展开内层
   
3. 地址计算强度削弱:
   dp[i][j] 的地址 = base + i*N*4 + j*4
   在 j 循环中: addr += 4 (增量递增)
   替代每次重新计算完整地址
```

---

### 18. `brainfuck.sy`

**程序特征：**
Brainfuck 解释器实现，包含一个大的 switch/if-else 分支结构解释每个字符命令。

**考点：**

* Switch 语句优化（跳转表）
* 循环优化（解释器主循环）
* 函数内联
* 分支预测友好性

**需要的优化方法：**

```
1. Switch 跳转表:
   // 对于 switch(ch) { case '+': case '-': case '>': ... }
   // 若 case 值密集，使用跳转表
   // AArch64:
   adr x1, .Ljumptable
   ldrb w2, [x_program, x_pc]     ; ch = program[pc]
   sub w2, w2, #minimum_char      ; 归一化
   ldr x3, [x1, x2, lsl #3]      ; 从跳转表取目标地址
   br x3                          ; 间接跳转
   
   // 若 case 值稀疏，使用 if-else 链或二分查找
   
2. 解释器循环优化:
   - 主循环尽量紧凑
   - 使用计数器寄存器避免每次 load
   
3. BF 中的 [] 匹配:
   - 预计算跳转目标（常量传播的一种）
   - 若目标在编译期可知，直接编码
```

---

### 19. `crypto.sy` / 各种密码算法

**程序特征：**
可能包含简单加密算法（如 RC4、TEA、简化 AES 的 S-box 操作），大量位操作。

**考点：**

* 位操作指令选择
* 循环展开
* 查表优化

**需要的优化方法：**

```
1. AArch64 位操作指令:
   AND, ORR, EOR, BIC, ORN, EON
   LSL, LSR, ASR, ROR
   UBFX (unsigned bitfield extract)
   BFI (bitfield insert)
   REV (byte reverse)
   RBIT (bit reverse)
   
2. 异或操作链优化:
   a ^ b ^ c ^ d → 利用 EOR 的结合律减少依赖链
   
3. 循环展开:
   加密的轮函数循环展开（若轮数已知）
   
4. 查表:
   S-box 查表: ldrb w0, [x_sbox, w_input, uxtb]
```

---

### 20. `gaussian.sy` / 高斯消元

**程序特征：**
高斯消元法求解线性方程组，包含行变换、除法、三重循环。

**考点：**

* 循环优化
* 除法优化
* 行交换优化
* 公共子表达式消除

**需要的优化方法：**

```
1. 除法外提:
   // 高斯消元中的消元步:
   factor = A[j][k] / A[k][k];  // 对 i 循环不变
   for (i = k; i < n; i++)
     A[j][i] -= factor * A[k][i];
   
   → factor 计算外提
   → 使用 MADD: A[j][i] = A[j][i] - factor * A[k][i]
     即 MSUB
   
2. 循环展开:
   最内层 i 循环展开
   
3. 地址计算优化:
   行地址 A[j] 和 A[k] 的基址在 i 循环外计算一次
```

---

### 21. `large-loop-unroll.sy`

**程序特征：**
故意设计的需要大量循环展开才能获得性能的测试。

**考点：**

* 循环展开（Loop Unrolling）
* 展开因子选择
* 尾处理（epilogue）

**需要的优化方法：**

```
1. 循环展开:
   for (i = 0; i < n; i++)
     a[i] = b[i] + c[i];
   
   展开 4 次:
   for (i = 0; i < n - 3; i += 4) {
     a[i]   = b[i]   + c[i];
     a[i+1] = b[i+1] + c[i+1];
     a[i+2] = b[i+2] + c[i+2];
     a[i+3] = b[i+3] + c[i+3];
   }
   // 尾处理
   for (; i < n; i++)
     a[i] = b[i] + c[i];
   
2. 展开因子选择:
   - 考虑寄存器压力: AArch64 有 31 个通用寄存器，可以展开较多次
   - 考虑指令缓存: 展开过多会导致 I-cache miss
   - 通常 4~8 次是好的选择
   
3. 展开配合指令调度:
   展开后的多条独立指令可以利用超标量流水线
   
4. AArch64 LDP/STP:
   ldp w0, w1, [x_b, #0]     ; 加载 b[i], b[i+1]
   ldp w2, w3, [x_b, #8]     ; 加载 b[i+2], b[i+3]
   ldp w4, w5, [x_c, #0]
   ldp w6, w7, [x_c, #8]
   add w0, w0, w4
   add w1, w1, w5
   add w2, w2, w6
   add w3, w3, w7
   stp w0, w1, [x_a, #0]
   stp w2, w3, [x_a, #8]
```

---

### 22. `sl.sy` (Simple Loop)

**程序特征：**
简单循环，可能是一个累加或简单数组操作。测试编译器对最基本循环的优化能力。

**考点：**

* Mem2Reg（将局部变量提升到寄存器）
* 循环强度削弱
* 归纳变量分析
* 可能的循环向量化

**需要的优化方法：**

```
1. Mem2Reg:
   // SysY 前端可能产生:
   alloca sum
   store 0, sum
   loop:
     load sum → %t1
     add %t1, a[i] → %t2
     store %t2, sum
   
   → 转为 SSA:
   loop:
     %sum = phi [0, preheader], [%sum.new, loop]
     %sum.new = add %sum, a[i]
   
   → 最终 sum 保持在寄存器中，消除所有 load/store
   
2. 归纳变量简化:
   i = 0, 1, 2, ...
   addr = base + i * 4
   → 改为 addr = base, base+4, base+8, ...
   即 addr += 4 每次迭代
   
3. 循环计数器优化:
   // 使用 CBZ/CBNZ 做循环终止判断
   subs w0, w0, #1
   bne .Lloop
```

---

### 23. `spmv.sy` (稀疏矩阵-向量乘法)

**程序特征：**
CSR 格式的稀疏矩阵与稠密向量相乘：

```c
for (i = 0; i < n; i++) {
    sum = 0;
    for (j = row_ptr[i]; j < row_ptr[i+1]; j++)
        sum += values[j] * x[col_idx[j]];
    y[i] = sum;
}
```

**考点：**

* 间接寻址优化
* 循环展开
* 指令级并行
* 寄存器分配

**需要的优化方法：**

```
1. 间接寻址:
   x[col_idx[j]] 是间接访问，无法用简单的指针递增
   但 values[j] 和 col_idx[j] 是连续访问
   → 可以预加载
   
2. 循环展开:
   内层 j 循环展开 2~4 次
   每次迭代加载多个 value/col_idx 对
   
3. 累加器在寄存器:
   sum 始终保存在寄存器中（Mem2Reg）
   
4. AArch64:
   ldr w_col, [x_colidx, x_j, lsl #2]   ; col = col_idx[j]
   ldr w_val, [x_values, x_j, lsl #2]   ; val = values[j]
   ldr w_xc, [x_x, x_col, lsl #2]       ; xc = x[col]
   madd w_sum, w_val, w_xc, w_sum        ; sum += val * xc
```

---

### 24. `bitcount.sy` / `popcount.sy`

**程序特征：**
统计整数中 1 的个数（popcount），或其他位操作。

**考点：**

* 位操作优化
* 循环优化（若是逐位检查）
* 可能用巧妙的位操作算法

**需要的优化方法：**

```
1. 若是简单逐位检查:
   count = 0;
   while (n) { count += n & 1; n >>= 1; }
   → 循环展开困难（次数不固定）
   → 但可以优化为: while(n) { count++; n &= (n-1); }
   
2. 编译器强度削弱（若识别出 popcount 模式）:
   // 经典 popcount 实现
   n = n - ((n >> 1) & 0x55555555);
   n = (n & 0x33333333) + ((n >> 2) & 0x33333333);
   n = (n + (n >> 4)) & 0x0F0F0F0F;
   return (n * 0x01010101) >> 24;
   
3. AArch64 可能有内置支持:
   // 虽然 SysY 可能不支持 intrinsic
   // 但 AArch64 NEON 有 CNT 指令
   // 整数域没有直接的 popcount 指令
```

---

### 25. `median.sy`

**程序特征：**
中值查找算法（可能是选择算法或排序后取中值）。

**考点：**

* 比较和交换优化
* 条件执行（csel）
* 可能的分区算法优化

**需要的优化方法：**

```
1. min/max 无分支:
   cmp w0, w1
   csel w2, w0, w1, lt    ; min
   csel w3, w0, w1, gt    ; max
   
2. 3 元素中值（排序网络）:
   // 用 3 次比较交换
   if (a > b) swap(a, b);
   if (b > c) swap(b, c);
   if (a > b) swap(a, b);
   return b;
   → 全用 csel 实现，无分支
   
3. 函数内联:
   swap 和比较函数内联
```

---

### 26. `lexical-analyzer.sy`

**程序特征：**
词法分析器实现，可能是一个字符级的状态机，大量字符比较和分支。

**考点：**

* Switch/if-else 优化
* 字符比较优化
* 状态机实现
* 跳转表

**需要的优化方法：**

```
1. 跳转表:
   // 对 256 个 ASCII 字符建跳转表或分类表
   // 字符分类: 字母、数字、空白、运算符等
   // 查表代替多个 if-else:
   ldrb w0, [x_input, x_pos]
   ldrb w1, [x_char_class, x0]    ; 查分类表
   // 根据 w1 的类别跳转
   
2. 循环优化:
   // 主循环 (扫描输入)
   // 使用 LDRB 加载字节
   // 使用 CBZ/CBNZ 判断终止
   
3. 范围比较优化:
   // 判断 'a' <= ch <= 'z':
   sub w1, w0, #'a'
   cmp w1, #25          ; 'z' - 'a' = 25
   bls .Lis_lowercase   ; unsigned <= 25 即在范围内
   // 只需 2 条指令代替 2 个比较 + 1 个 AND
```

**AArch64 范围检查技巧：**

```asm
; 检查 w0 是否是数字 '0'-'9'
sub w1, w0, #'0'      ; w1 = ch - '0'
cmp w1, #9            ; if (ch - '0') <= 9 (unsigned)
bls .Lis_digit        ; then it's a digit
```

---

## 三、通用 AArch64 后端优化技术总结

### 3.1 寄存器分配

```
方法: 图着色寄存器分配 (Graph Coloring) 或 线性扫描 (Linear Scan)

AArch64 可用寄存器:
- x0-x7:   参数/返回值 (caller-saved)
- x8:      间接返回值 (caller-saved)
- x9-x15:  临时寄存器 (caller-saved)
- x16-x17: IP0/IP1, linker scratch (避免使用)
- x18:     平台寄存器 (避免使用)
- x19-x28: callee-saved (需要保存/恢复)
- x29:     FP (frame pointer)
- x30:     LR (link register)
- SP:      栈指针

总共约 28 个可用通用寄存器 → 寄存器压力相对 x86 小很多
→ 图着色通常有 28 种颜色，spill 较少

优化关键点:
1. 合理使用 caller-saved vs callee-saved
2. 函数调用前后的 live range 分析
3. 减少不必要的 spill/reload
4. 合并 move 指令 (coalescing)
```

### 3.2 指令选择（Instruction Selection）

```
AArch64 指令选择重点:

1. 乘加融合:
   IR: %t = mul %a, %b
       %r = add %t, %c
   → madd w_r, w_a, w_b, w_c (若 %t 无其他使用者)

2. 移位操作数:
   IR: %t = shl %a, 2
       %r = add %b, %t
   → add w_r, w_b, w_a, lsl #2

3. 寻址模式:
   IR: %addr = add %base, (mul %idx, 4)
       %val = load %addr
   → ldr w_val, [x_base, x_idx, lsl #2]

4. 条件选择:
   IR: %cond = icmp lt %a, %b
       %r = select %cond, %a, %b  (即 min)
   → cmp w_a, w_b
     csel w_r, w_a, w_b, lt

5. 比较与分支:
   IR: %t = sub %a, 1
       %cond = icmp eq %t, 0
       br %cond, label1, label2
   → subs w_a, w_a, #1
     beq label1
   (利用 SUBS 同时完成减法和标志位设置)

6. 零比较:
   IR: %cond = icmp eq %a, 0
       br %cond, ...
   → cbz w_a, label
   
   IR: %cond = icmp ne %a, 0
       br %cond, ...
   → cbnz w_a, label

7. 位测试:
   IR: %t = and %a, (1 << n)
       %cond = icmp ne %t, 0
       br %cond, ...
   → tbnz w_a, #n, label

8. 成对加载/存储:
   连续地址的两个 load/store 合并:
   ldr w0, [sp, #0]
   ldr w1, [sp, #4]
   → ldp w0, w1, [sp]
```

### 3.3 乘法优化（乘以常数）

```
核心思想: 将乘以常数转化为移位+加减的组合

AArch64 特有优势: ADD/SUB 带移位操作数

常见模式:
n * 2   → lsl w0, w0, #1
n * 3   → add w0, w0, w0, lsl #1        ; n + n*2
n * 4   → lsl w0, w0, #2
n * 5   → add w0, w0, w0, lsl #2        ; n + n*4
n * 6   → add w0, w0, w0, lsl #1        ; n*3
          lsl w0, w0, #1                  ; (n*3)*2
n * 7   → lsl w1, w0, #3                ; n*8
          sub w0, w1, w0                  ; n*8 - n
n * 9   → add w0, w0, w0, lsl #3        ; n + n*8
n * 10  → add w0, w0, w0, lsl #2        ; n*5
          lsl w0, w0, #1                  ; (n*5)*2
n * 12  → add w0, w0, w0, lsl #1        ; n*3
          lsl w0, w0, #2                  ; (n*3)*4
n * 15  → lsl w1, w0, #4                ; n*16
          sub w0, w1, w0                  ; n*16 - n
n * 17  → add w0, w0, w0, lsl #4        ; n + n*16
n * 2^k ± 1 → 一条 add/sub 配合移位

一般策略 (Bernstein/Briggs 算法):
1. 分解常数为 (2^a ± 2^b ± 2^c ± ...) 形式
2. 生成对应的移位+加减序列
3. 若指令数 > 2~3，直接用 MUL 可能更好
   (AArch64 MUL 延迟约 3~5 周期)
```

### 3.4 除法优化（除以常数）—— 深入

```
算法: "Division by Invariant Integers using Multiplication"
(Granlund & Montgomery, 1994; Warren, Hacker's Delight)

对于 32 位有符号除法 n / d (d > 0, d 不是 2 的幂):

1. 计算 magic number:
   找到 (M, s) 使得 n/d = (n * M) >> (32 + s)
   
   算法:
   ad = abs(d)
   t = 2^31 + (d >> 31)  // 2^31 if d > 0
   anc = t - 1 - t % ad  // abs(nc)
   p = 31
   q1 = 2^31 / anc
   r1 = 2^31 - q1 * anc
   q2 = 2^31 / ad
   r2 = 2^31 - q2 * ad
   do {
     p++
     q1 = 2 * q1
     r1 = 2 * r1
     if (r1 >= anc) { q1++; r1 -= anc; }
     q2 = 2 * q2
     r2 = 2 * r2
     if (r2 >= ad) { q2++; r2 -= ad; }
     delta = ad - r2
   } while (q1 < delta || (q1 == delta && r1 == 0))
   M = q2 + 1
   s = p - 32
   if (d < 0) M = -M

2. AArch64 代码生成:
   Case 1: M fits in 32 bits and M > 0
     mov  w1, #M_lo16
     movk w1, #M_hi16, lsl #16
     smull x2, w0, w1           ; 64-bit result
     asr  x2, x2, #(32 + s)    ; arithmetic shift
     add  w2, w2, w0, lsr #31  ; fix for negative dividends
   
   Case 2: M doesn't fit in 32 bits (M > 2^31)
     // "add" magic number trick
     mov  w1, #M_adjusted
     smull x2, w0, w1
     asr  x2, x2, #32          ; get high 32 bits
     add  w2, w2, w0           ; add back dividend
     asr  w2, w2, #s
     add  w2, w2, w0, lsr #31

3. 取模:
   r = n - (n/d) * d
   AArch64: msub w_r, w_quot, w_d, w_n
```

### 3.5 函数内联（Function Inlining）

```
策略:
1. 内联条件:
   - 函数体小（指令数 < 阈值，如 20~50 条 IR 指令）
   - 调用次数少或在热循环中
   - 非递归（或仅展开有限层）
   - 内联后不会导致代码膨胀过大
   
2. 内联收益:
   - 消除调用/返回开销 (BL + RET)
   - 消除参数传递开销
   - 暴露更多优化机会（LICM、CSE、常量传播 across call boundary）
   - 减少 caller-saved 寄存器保存/恢复
   
3. 内联实现:
   a) 复制被调用函数的 IR 到调用点
   b) 替换形参为实参
   c) 处理返回值
   d) 处理多个 return（引入汇合基本块）
   
4. 特殊情况:
   - 递归函数: 不内联（或只展开 1~2 层）
   - 库函数 (getint, putint 等): 不内联
   - 只调用一次的函数: 必须内联
```

### 3.6 Mem2Reg / SSA 构建

```
这是最重要的基础优化，几乎是所有后续优化的前提。

1. 将所有 alloca/load/store 提升为 SSA φ 函数:
   
   原始 IR:
   %p = alloca i32
   store 0, %p
   br label %loop
   
   loop:
   %v = load %p
   %v1 = add %v, 1
   store %v1, %p
   %cond = icmp slt %v1, 100
   br %cond, %loop, %exit
   
   Mem2Reg 后:
   br label %loop
   
   loop:
   %v = phi [0, %entry], [%v1, %loop]
   %v1 = add %v, 1
   %cond = icmp slt %v1, 100
   br %cond, %loop, %exit
   
2. 效果:
   - 消除了所有 load/store
   - 变量完全在寄存器中
   - 为后续 GVN、SCCP、ADCE 等优化建立基础
   
3. 实现 (Cytron 算法):
   a) 计算支配树和支配边界 (Dominator Frontier)
   b) 在支配边界插入 φ 函数
   c) 重命名变量 (DFS 遍历支配树)
```

### 3.7 全局值编号（GVN）

```
目的: 发现并消除冗余计算（全局 CSE）

算法概述:
1. 对每个表达式 (opcode, operand1_VN, operand2_VN) 计算 Value Number
2. 若两个表达式有相同的 VN，它们等价，可以消除后者

实现方法:
1. Dominator Tree 基于的 GVN:
   - 沿支配树 DFS
   - 维护表达式 → VN 的映射
   - 新表达式查表: 若已存在 → 替换为已有值
   - 离开支配子树时回退映射

2. 与常量折叠结合:
   - 若 VN 对应的值是常量，直接替换

示例:
   %a = add %x, %y
   ...
   %b = add %x, %y   ; 相同表达式
   → 替换 %b 的所有使用为 %a

适用场景:
- Floyd 中 dist[i][k] + dist[k][j] 的重复计算
- 数组地址计算的重复
- 任何公共子表达式
```

### 3.8 循环展开（详细实现）

```
1. 完全展开 (Full Unroll):
   条件: 循环次数已知且较小 (< 阈值，如 32)
   for (i = 0; i < 4; i++) body(i);
   → body(0); body(1); body(2); body(3);
   
   好处: 消除所有循环开销，暴露更多优化机会
   
2. 部分展开 (Partial Unroll):
   for (i = 0; i < n; i++) body(i);
   → 
   limit = n - (n % 4);  // 或 n & ~3
   for (i = 0; i < limit; i += 4) {
     body(i); body(i+1); body(i+2); body(i+3);
   }
   for (; i < n; i++) body(i);  // 尾处理
   
3. 展开因子选择:
   - 考虑循环体大小
   - 考虑寄存器压力 (展开后需要更多寄存器)
   - 考虑指令缓存
   - 经验值: 2, 4, 8 (powers of 2 方便尾处理)
   
4. 实现步骤:
   a) 识别归纳变量和循环边界
   b) 复制循环体 N 次
   c) 修改归纳变量增量 (step *= unroll_factor)
   d) 修改循环条件
   e) 生成尾处理循环
   f) 在复制的循环体中替换归纳变量的使用
```

### 3.9 循环强度削弱（Strength Reduction）

```
将循环中的"昂贵"操作替换为"便宜"操作:

1. 乘法 → 加法:
   // 原始
   for (i = 0; i < n; i++)
     access a[i]  // addr = base + i * stride
   
   // 优化后
   addr = base
   for (i = 0; i < n; i++) {
     access *addr
     addr += stride
   }

2. 实现 (基于归纳变量分析):
   a) 识别基本归纳变量 (BIV): i = i + c 形式
   b) 识别派生归纳变量 (DIV): j = a * i + b
   c) 将 DIV 替换为 BIV 形式: j_new = j_old + a*c (每次迭代)
   d) 消除原始的乘法

3. AArch64 中特别重要:
   乘法: 3~5 周期
   加法: 1 周期
   对于紧凑循环，减少乘法可以显著提速
```

---

## 四、综合优化 Pipeline 建议

针对 SysY → AArch64 编译器，建议的优化遍次序：

```
=== 前端 ===
1. 常量折叠 (在 AST 上)
2. 生成 IR (三地址码 / SSA-ready IR)

=== 中端 IR 优化 ===
3. Mem2Reg (SSA 构建)
4. 函数内联 (Inlining)
   ↓
5. SCCP (稀疏条件常量传播)
6. ADCE (激进死代码消除)
   ↓
7. 循环分析 (Natural Loop Detection)
8. LICM (循环不变代码外提)
9. 循环归纳变量分析
10. 循环强度削弱
11. 循环展开
   ↓
12. GVN (全局值编号 / CSE)
13. 代数简化 / 指令合并
14. ADCE (再次)
   ↓
15. (可选) GCM (全局代码移动)
16. (可选) 循环交换 / 分块 (对特定 benchmark)

=== 后端 AArch64 ===
17. 指令选择 (ISel)
    - 模式匹配: MADD/MSUB, shifted operand, addressing modes
    - 常数乘法/除法特化
    - 条件执行 (CSEL/CSET)
18. 窥孔优化 (Peephole)
    - LDP/STP 合并
    - 冗余 MOV 消除
    - CBZ/CBNZ/TBZ/TBNZ 利用
    - 条件码复用
19. 寄存器分配 (Graph Coloring / Linear Scan)
20. Prologue/Epilogue 生成
    - STP x29, x30 / LDP x29, x30
    - 栈帧大小优化
21. 后寄存器分配窥孔优化
    - 消除 spill 后多余的 mov
    - 合并连续 spill/reload
22. 代码发射 (Emit)
```

---

## 五、各测试用例优化效果预估与优先级

| 测试用例                  | 关键优化          | 预估加速比    | 优先级   |
| --------------------- | ------------- | -------- | ----- |
| dead-code             | ADCE, SCCP    | 10x~100x | ★★★★★ |
| constant-fold/prop    | SCCP, 常量折叠    | 5x~50x   | ★★★★★ |
| hoist/LICM            | LICM          | 5x~20x   | ★★★★★ |
| instruction-combining | ISel, 代数简化    | 2x~5x    | ★★★★☆ |
| integer-divide        | 常数除法优化        | 3x~10x   | ★★★★★ |
| matmul                | 循环交换+展开+LICM  | 5x~20x   | ★★★★★ |
| mv                    | 循环展开+MADD     | 2x~5x    | ★★★★☆ |
| conv                  | LICM+展开+MADD  | 3x~10x   | ★★★★☆ |
| fft                   | 内联+循环优化       | 2x~5x    | ★★★☆☆ |
| floyd                 | LICM+CSE+CSEL | 3x~8x    | ★★★★☆ |
| sort                  | 内联+TCO        | 2x~4x    | ★★★☆☆ |
| recursive             | TCO+内联        | 2x~10x   | ★★★★☆ |
| gameoflife            | CSEL+循环优化     | 2x~5x    | ★★★☆☆ |
| stencil               | 分块+展开+LICM    | 3x~10x   | ★★★★☆ |
| transpose             | 分块            | 2x~5x    | ★★★☆☆ |
| large-loop-unroll     | 循环展开          | 2x~4x    | ★★★★☆ |
| sl (simple loop)      | Mem2Reg+强度削弱  | 5x~20x   | ★★★★★ |
| brainfuck             | 跳转表+内联        | 2x~5x    | ★★★☆☆ |
| dp                    | CSEL+LICM     | 2x~4x    | ★★★☆☆ |

---

## 六、AArch64 特殊注意事项

### 6.1 ABI 合规

```
1. 栈对齐: SP 必须 16 字节对齐
2. 参数传递: w0-w7 / x0-x7 (整型), d0-d7 (浮点)
3. 返回值: w0/x0
4. Callee-saved: x19-x28, d8-d15
5. Frame pointer: x29 (可选但推荐)
6. Link register: x30 (BL 自动设置)
```

### 6.2 立即数编码

```
AArch64 立即数编码规则:
1. MOV/MOVZ/MOVN/MOVK: 16 位立即数 + 移位 (0/16/32/48)
2. ADD/SUB: 12 位无符号立即数，可选左移 12 位
3. 逻辑操作 (AND/ORR/EOR): bitmask 立即数 (复杂编码)
4. LDR/STR offset: 
   - 无符号偏移: 0 到 16380 (scaled by access size)
   - 有符号偏移 (pre/post index): -256 to 255

大常数加载策略:
0x12345678:
  movz w0, #0x5678
  movk w0, #0x1234, lsl #16

或从常量池加载:
  ldr w0, =0x12345678    ; 汇编器会放入 literal pool
  // 实际生成: ldr w0, [pc, #offset]
```

### 6.3 分支优化

```
1. 条件码复用:
   // 如果 SUBS/ADDS/CMP 已经设置了条件码
   // 后续的条件分支不需要再比较
   subs w0, w0, #1
   beq .Lzero         ; 使用 SUBS 设置的 Z flag
   bmi .Lnegative     ; 使用 SUBS 设置的 N flag

2. 条件选择替代短分支:
   // 避免:
   cmp w0, w1
   bge .Lelse
   mov w2, w0
   b .Lend
   .Lelse:
   mov w2, w1
   .Lend:
   
   // 改为:
   cmp w0, w1
   csel w2, w0, w1, lt

3. 循环终止优化:
   // 倒计数 + CBNZ:
   mov w0, #N
   .Lloop:
   // ... loop body ...
   subs w0, w0, #1
   bne .Lloop
   
   // 或使用 CBZ/CBNZ (但不能与 SUBS 合并)
```

### 6.4 内存访问模式

```
1. LDP/STP (Load/Store Pair):
   - 一条指令完成两个连续寄存器的加载/存储
   - 对连续地址的访问效率提升 ~50%
   
   ldp w0, w1, [sp, #offset]     ; 加载 [sp+offset] 和 [sp+offset+4]
   stp w0, w1, [sp, #-16]!       ; pre-index, sp -= 16, 然后存储
   ldp w0, w1, [sp], #16         ; post-index, 加载后 sp += 16

2. Pre/Post-index 寻址:
   ldr w0, [x1, #4]!     ; x1 += 4, then load from x1
   ldr w0, [x1], #4      ; load from x1, then x1 += 4
   → 适合指针遍历数组

3. Register + Shifted Register 寻址:
   ldr w0, [x_base, x_idx, lsl #2]   ; base + idx * 4
   → 数组 int 型访问最优形式

4. Literal Pool (PC-relative):
   ldr w0, .Lconstant    ; PC-relative load
   → 加载大常数或全局变量地址
   
   adrp x0, symbol       ; 获取页基址
   add x0, x0, :lo12:symbol  ; 加上页内偏移
   → 全局变量地址计算
```

---

## 七、针对每类优化的实现难度与收益评估

```
优化技术                  实现难度   性能收益   建议优先级
─────────────────────────────────────────────────
Mem2Reg / SSA             ★★★★☆    ★★★★★    必须实现
常量折叠                   ★★☆☆☆    ★★★☆☆    必须实现
常量传播 (SCCP)           ★★★☆☆    ★★★★☆    强烈推荐
死代码消除 (ADCE)         ★★★☆☆    ★★★★★    必须实现
GVN / CSE                 ★★★★☆    ★★★☆☆    强烈推荐
LICM                      ★★★☆☆    ★★★★☆    强烈推荐
函数内联                   ★★★☆☆    ★★★★☆    强烈推荐
循环展开                   ★★★☆☆    ★★★☆☆    推荐
循环强度削弱               ★★★☆☆    ★★★☆☆    推荐
循环交换                   ★★★★☆    ★★★☆☆    可选(matmul)
图着色寄存器分配           ★★★★★    ★★★★★    强烈推荐
指令选择(MADD等)          ★★★☆☆    ★★★☆☆    推荐
常数乘法优化               ★★☆☆☆    ★★☆☆☆    推荐
常数除法优化               ★★★☆☆    ★★★★☆    强烈推荐
LDP/STP 合并              ★★☆☆☆    ★★☆☆☆    推荐
CSEL 条件执行              ★★☆☆☆    ★★★☆☆    推荐
尾递归优化                 ★★☆☆☆    ★★★☆☆    推荐
跳转表                     ★★★☆☆    ★★☆☆☆    可选
循环分块                   ★★★★★    ★★★☆☆    可选(高级)
```

---

## 八、典型 Bug 与陷阱

### 8.1 有符号除法/取模的正确性

```
C 语言规定: 截断向零 (truncation towards zero)
-7 / 2 = -3  (不是 -4)
-7 % 2 = -1  (不是 1)

用移位替代除以 2 的幂 (有符号):
错误: asr w0, w0, #1     ; 这是向下取整，-7 >> 1 = -4
正确:
  add w1, w0, w0, lsr #31    ; 加上符号位(如果负数则+1)
  asr w0, w1, #1             ; 然后算术右移
  
更一般地，除以 2^n:
  cmp w0, #0
  add w1, w0, #(2^n - 1)     ; 负数时加上 (2^n - 1)
  csel w1, w1, w0, lt        ; 选择修正值
  asr w0, w1, #n
```

### 8.2 32 位溢出

```
SysY 的 int 是 32 位，但 AArch64 寄存器是 64 位。
需要注意:
1. 乘法可能溢出 32 位 → 但 SysY 规范通常不要求处理溢出
2. 使用 w 寄存器 (w0-w30) 自动截断到 32 位
3. 数组索引计算可能需要 64 位 (大数组)
   → 使用 SXTW 或 x 寄存器

示例:
  // a[i*N + j] 中 i*N+j 可能 > 2^31
  sxtw x1, w_i          ; 符号扩展到 64 位
  mov  x2, #N
  mul  x1, x1, x2
  sxtw x3, w_j
  add  x1, x1, x3
  ldr  w0, [x_base, x1, lsl #2]
```

### 8.3 Phi 节点的并行语义

```
SSA 中 φ 节点是"同时"执行的:
  a = phi(b, c)
  b = phi(a, d)

如果生成代码时顺序 mov:
  mov a, b    ; 假设从 predecessor 0 来
  mov b, a    ; 错误! a 已经被覆盖

解决方案:
1. 在 predecessor 块的末尾插入 mov（parallel copy 分解）
2. 检测并处理 swap 情况:
   需要临时寄存器或 swap 序列
3. 使用 "Lost Copy Problem" 的标准算法
```

### 8.4 全局变量访问

```
AArch64 中全局变量访问需要两步:
1. 计算页基址: adrp x0, global_var
2. 计算页内偏移: add x0, x0, :lo12:global_var
3. 加载值: ldr w1, [x0]

优化: 若循环中多次访问同一全局变量:
  → 在循环外计算地址，循环内直接用寄存器中的地址
  → 这是 LICM 的一种应用

对于全局数组:
  adrp x0, global_array
  add  x0, x0, :lo12:global_array
  // x0 现在是数组基址，在循环中复用
```

---

## 九、深入：关键数据结构

### 9.1 支配树（Dominator Tree）

```
用途: Mem2Reg, GVN, LICM, 循环检测

算法: Lengauer-Tarjan (近线性时间)
或简单的迭代算法:

Input: CFG with entry node
Output: idom[n] for each node n

// 初始化
idom[entry] = entry
changed = true
while (changed):
  changed = false
  for each node n in reverse postorder (except entry):
    new_idom = first processed predecessor of n
    for each other predecessor p of n:
      if idom[p] is defined:
        new_idom = intersect(new_idom, p)
    if idom[n] != new_idom:
      idom[n] = new_idom
      changed = true

intersect(b1, b2):
  while b1 != b2:
    while b1 < b2: b1 = idom[b1]
    while b2 < b1: b2 = idom[b2]
  return b1
```

### 9.2 支配边界（Dominance Frontier）

```
用途: SSA 构建（确定 φ 函数插入位置）

DF[n] = { y | ∃ predecessor p of y s.t. n dominates p but n does not strictly dominate y }

算法:
for each node n:
  DF[n] = {}
for each node n:
  if n has multiple predecessors:
    for each predecessor p of n:
      runner = p
      while runner != idom[n]:
        DF[runner] = DF[runner] ∪ {n}
        runner = idom[runner]
```

### 9.3 活跃变量分析（Liveness Analysis）

```
用途: 寄存器分配

LiveIn[B] = Use[B] ∪ (LiveOut[B] - Def[B])
LiveOut[B] = ∪ { LiveIn[S] | S is successor of B }

迭代到不动点:
changed = true
while (changed):
  changed = false
  for each block B in reverse order:
    old_out = LiveOut[B]
    LiveOut[B] = ∪ LiveIn[S] for each successor S
    LiveIn[B] = Use[B] ∪ (LiveOut[B] - Def[B])
    if LiveOut[B] != old_out:
      changed = true

指令级活跃区间 (Live Intervals/Ranges):
对于线性扫描寄存器分配:
- 为每个虚拟寄存器计算 [start, end] 区间
- start = 定义点编号
- end = 最后使用点编号
- 排序后扫描分配物理寄存器
```

---

## 十、针对性能测试的"Hack"级优化

在比赛中，有些团队会针对已知测试用例做特殊优化：

### 10.1 模式匹配特定算法

```
1. 矩阵乘法检测:
   - 识别三重嵌套循环 + 内层 multiply-accumulate 模式
   - 自动应用循环交换 + 展开 + 分块
   
2. 排序算法检测:
   - 识别冒泡排序 → 不优化（或替换为快排？比赛规则通常不允许）
   
3. memset/memcpy 模式:
   for (i = 0; i < n; i++) a[i] = 0;
   → 识别为 memset，可用 STP 展开或调用库函数
```

### 10.2 特殊函数识别

```
SysY 运行时库函数:
- getint(), getch(), getarray() → I/O
- putint(), putch(), putarray() → I/O
- starttime(), stoptime() → 计时

这些是外部函数，不能内联，但可以:
1. 将其标记为有副作用，阻止跨越它们的优化
2. 但 starttime/stoptime 之间的代码是性能关键部分
```

### 10.3 编译期求值（Constant Expression Evaluation）

```
若整个程序的输入已知（部分性能测试可能是固定输入）:
- 编译期模拟执行
- 直接将结果编码为常量

但这通常不实际，因为比赛中输入不一定固定。
更实际的: 若函数参数为常量，可以特化一个版本。
```

---

## 十一、完整代码示例：matmul 的 AArch64 优化汇编

以矩阵乘法为例，展示从未优化到完全优化的变化：

### 未优化版本：

```asm
matmul:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    // 三重循环，每次都从内存加载/存储
    mov w19, #0              // i = 0
.Li:
    cmp w19, w_N
    bge .Lend_i
    mov w20, #0              // j = 0
.Lj:
    cmp w20, w_N
    bge .Lend_j
    // C[i][j] = 0
    // 计算 C[i][j] 地址... 多条指令
    str wzr, [x_cij]
    mov w21, #0              // k = 0
.Lk:
    cmp w21, w_N
    bge .Lend_k
    // 加载 A[i][k], B[k][j], C[i][j]
    // 每次都重新计算地址
    // ... 大量地址计算指令 ...
    ldr w0, [x_aik]
    ldr w1, [x_bkj]
    ldr w2, [x_cij]
    madd w2, w0, w1, w2
    str w2, [x_cij]
    add w21, w21, #1
    b .Lk
.Lend_k:
    add w20, w20, #1
    b .Lj
.Lend_j:
    add w19, w19, #1
    b .Li
.Lend_i:
    ldp x29, x30, [sp], #16
    ret
```

### 完全优化版本（循环交换 i-k-j + LICM + 展开 + MADD + LDP/STP）：

```asm
matmul_optimized:
    stp x29, x30, [sp, #-64]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    mov x29, sp
    
    // 假设 x0 = C, x1 = A, x2 = B, w3 = N
    mov x19, x0              // C
    mov x20, x1              // A
    mov x21, x2              // B
    mov w22, w3              // N
    
    // 先清零 C (memset)
    mov x0, x19
    mov w1, #0
    mul w2, w22, w22
    lsl w2, w2, #2           // N*N*4 bytes
    bl memset                // 或展开清零
    
    // i-k-j 顺序
    mov w23, #0              // i = 0
    lsl w24, w22, #2         // row_stride = N * 4
    
.Li_opt:
    cmp w23, w22
    bge .Lend_i_opt
    
    // x4 = &A[i][0]
    umull x4, w23, w24
    add x4, x20, x4
    // x5 = &C[i][0]
    umull x5, w23, w24
    add x5, x19, x5
    
    mov w25, #0              // k = 0
.Lk_opt:
    cmp w25, w22
    bge .Lend_k_opt
    
    // w10 = A[i][k] (LICM: 对j循环不变)
    ldr w10, [x4, x25, lsl #2]
    
    // x6 = &B[k][0]
    umull x6, w25, w24
    add x6, x21, x6
    
    // j 循环，展开 4 次
    mov w26, #0              // j = 0
    sub w27, w22, #3         // N - 3
    
.Lj_opt:
    cmp w26, w27
    bgt .Lj_tail
    
    // 加载 B[k][j..j+3]
    add x7, x6, x26, lsl #2
    ldp w11, w12, [x7]       // B[k][j], B[k][j+1]
    ldp w13, w14, [x7, #8]   // B[k][j+2], B[k][j+3]
    
    // 加载 C[i][j..j+3]
    add x8, x5, x26, lsl #2
    ldp w15, w16, [x8]       // C[i][j], C[i][j+1]
    ldp w17, w18, [x8, #8]   // C[i][j+2], C[i][j+3]
    
    // MADD
    madd w15, w10, w11, w15  // C[i][j]   += A[i][k] * B[k][j]
    madd w16, w10, w12, w16  // C[i][j+1] += A[i][k] * B[k][j+1]
    madd w17, w10, w13, w17  // C[i][j+2] += A[i][k] * B[k][j+2]
    madd w18, w10, w14, w18  // C[i][j+3] += A[i][k] * B[k][j+3]
    
    // 存储 C[i][j..j+3]
    stp w15, w16, [x8]
    stp w17, w18, [x8, #8]
    
    add w26, w26, #4
    b .Lj_opt
    
.Lj_tail:
    // 处理剩余 j
    cmp w26, w22
    bge .Lend_j_opt
    add x7, x6, x26, lsl #2
    ldr w11, [x7]
    add x8, x5, x26, lsl #2
    ldr w15, [x8]
    madd w15, w10, w11, w15
    str w15, [x8]
    add w26, w26, #1
    b .Lj_tail
    
.Lend_j_opt:
    add w25, w25, #1
    b .Lk_opt
    
.Lend_k_opt:
    add w23, w23, #1
    b .Li_opt
    
.Lend_i_opt:
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #64
    ret
```

---

## 十二、总结与建议

### 实现优先级排序（从高到低）：

1. **Mem2Reg + SSA 构建** — 没有这个，其他优化几乎无法实现
2. **常量折叠/传播 (SCCP)** — 实现简单，收益明显
3. **死代码消除 (ADCE)** — 对 dead-code 测试点至关重要
4. **函数内联** — 打开跨函数优化的大门
5. **LICM** — 对几乎所有循环密集型测试都有效
6. **图着色寄存器分配** — 减少 spill，整体提速
7. **常数除法优化** — 对 integer-divide 测试至关重要
8. **指令选择 (MADD, shifted operands, CSEL)** — AArch64 特色
9. **循环展开** — 对 large-loop-unroll、matmul 等有效
10. **GVN/CSE** — 消除冗余计算
11. **循环强度削弱** — 减少循环内的乘法
12. **LDP/STP 合并** — 后端窥孔优化
13. **循环交换** — 主要针对 matmul
14. **循环分块** — 高级优化，针对 matmul、stencil、transpose
15. **尾递归优化** — 针对 recursive 测试

### 关键忠告：

* **正确性永远第一**：每实现一个优化 pass，必须通过所有功能测试
* **增量开发**：一次添加一个优化 pass，每次验证
* **基准测试**：每添加一个优化后量化性能提升，确保不会反向退化
* **回归测试**：优化之间可能有意想不到的交互
