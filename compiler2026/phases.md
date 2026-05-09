下面给出 **不超过 8 个 Phase** 的完整实施计划，目标是把方案落地成一个强大的 **SySY2022 → ARMv8-A / Cortex-A53 编译器**，覆盖前端、三层 IR、优化、后端、寄存器分配、NEON、多面体和双核并行。依据你上传的整体方案整理。

# Phase 1：最小可用编译器骨架

目标：先跑通 `source.sy → AST → HIR → MIR → LIR → AArch64 assembly` 的完整链路。

交付物：

1. 仓库结构与 CMake。
2. `compiler` 主程序入口。
3. Lexer / Parser / AST。
4. 基础 Sema：类型检查、符号表、数组维度、常量表达式。
5. HIR / MIR / LIR 最小数据结构。
6. AArch64 汇编输出框架。
7. 支持 `int / float / void / if / while / return / array / func call`。
8. 输出 GNU AArch64 汇编，能被：

```bash
gcc -march=armv8-a testcase.s
```

编译链接。

验收标准：

```text
能通过基础功能测试。
-O0 能正确生成 main。
能调用 sylib。
能处理全局变量、局部变量、数组访问和函数调用。
```

---

# Phase 2：PassManager + Analysis 基础设施

目标：建立后续所有优化的“地基”。

交付物：

1. CRTP Pass 基类。
2. `PassManager<IRUnit>`。
3. `AnalysisManager<IRUnit>`。
4. `PreservedAnalyses` 与 invalidation 机制。
5. Pass instrumentation：打印 pass 名称、耗时、IR dump。
6. 基础分析：

```text
DominatorTree
PostDominatorTree
LoopInfo
CallGraph
AliasAnalysis
LiveVariables
ScalarEvolution 简化版
```

验收标准：

```text
每个 pass 可独立启停。
HIR / MIR / LIR 都能挂 pass。
能 dump before/after IR。
LoopInfo 能识别自然循环。
DominatorTree 查询正确。
```

---

# Phase 3：HIR 完整化与前端高级 Lowering

目标：让 HIR 保留高层语义，为多面体和数组优化服务。

交付物：

1. 完整 HIR 类型系统：

```text
void
i32
f32
array
pointer
function
index
```

2. HIR 指令：

```text
arith
cmp
cast
load/store
array.load/store
affine.load/store
scf.for / scf.while / scf.if
affine.for
call
return
```

3. AST → HIR Lowering。
4. while 循环识别为 affine.for：

```c
i = 0;
while (i < N) {
    ...
    i = i + 1;
}
```

降低为：

```text
affine.for %i = 0 to N step 1
```

5. HIR 优化：

```text
HIRConstantFold
HIRSimplify
HIRArrayFlatten
HIREarlyInline
HIRGlobalPromotion
```

验收标准：

```text
简单矩阵循环能生成 affine.for。
多维数组访问能保持 affine access。
HIR dump 可读。
-O0 不依赖复杂优化也能正确。
```

---

# Phase 4：MIR SSA 与核心标量优化

目标：把编译器提升到“真正优化器”级别。

交付物：

1. HIR → MIR Lowering。
2. MIR SSA 构建。
3. MIR 指令系统：

```text
add/sub/mul/div/rem
icmp/fcmp
br/condbr
phi
call
load/store
gep
select
vector op placeholder
```

4. 标量优化 pass：

```text
Mem2Reg
SROA
SCCP
InstCombine
GVN
CSE
DCE
ADCE
CopyPropagation
SimplifyCFG
JumpThreading 简化版
TailCallElim 简化版
```

5. 基础 IPO：

```text
FunctionAttrs
IPConstantProp
FunctionInline
GlobalDCE
GlobalOpt
```

验收标准：

```text
局部变量大部分从 load/store 变成 SSA value。
常量分支可删除。
重复表达式可合并。
无用函数和无用全局可删除。
-O1 标量程序性能明显好于 -O0。
```

---

# Phase 5：循环优化与多面体优化

目标：针对 SySY 性能测试中的数组、矩阵、卷积、循环密集程序做核心优化。

交付物：

1. MIR Loop pass：

```text
LoopSimplify
LCSSA
LICM
IndVarSimplify
LoopStrengthReduce
LoopRotate
LoopUnroll
LoopDeletion
LoopIdiomRecognize 简化版
```

2. DependenceAnalysis：

```text
GCD test
Banerjee test
简化 Omega / integer constraint test
```

3. ScalarEvolution 完整化：

```text
AddRec
TripCount
range
affine subscript
```

4. HIR 多面体系统：

```text
ScopDetection
ScopInfo
DependenceInfo
ScheduleOptimizer
PolyhedralCodeGeneration
LoopTiling
LoopInterchange
LoopFusion
LoopFission
```

5. A53 默认策略：

```text
矩阵/二维数组默认 tile = 32
小循环保守展开
优先优化内层连续访问
```

验收标准：

```text
matmul 类循环可 tile。
循环不变代码被提升。
内层循环中的重复乘法被 LSR 消除。
循环展开不会造成明显代码膨胀。
```

---

# Phase 6：AArch64 后端与指令选择

目标：生成高质量 ARMv8-A 汇编。

交付物：

1. MIR → LIR Lowering。
2. AArch64 指令描述：

```text
ADD/SUB/MUL/SDIV/MSUB/MADD
LDR/STR/LDP/STP
CMP/B.cond/CBZ/CBNZ
CSEL/CSET
FMUL/FADD/FDIV/FMLA
NEON vector instructions
CALL/RET
```

3. 指令选择模式：

```text
add (mul a, b), c -> MADD
a % b -> SDIV + MSUB
icmp + br -> CMP + B.cond
cmp x, 0 + branch -> CBZ / CBNZ
gep + load -> LDR [base, offset]
```

4. ABI 支持：

```text
AAPCS64
X0-X7 参数
S0-S7 浮点参数
X0/S0 返回值
callee-saved 保存
16 字节栈对齐
```

5. 栈帧布局：

```text
FrameLowering
Prologue
Epilogue
Spill slot
Callee-saved save/restore
```

验收标准：

```text
生成标准 GNU AArch64 汇编。
能被 gcc -march=armv8-a 汇编链接。
函数调用、递归、数组参数、浮点调用正确。
汇编中能看到 MADD / CBZ / CBNZ 等优化模式。
```

---

# Phase 7：寄存器分配、机器优化与 Cortex-A53 调度

目标：让生成代码接近手写汇编质量。

交付物：

1. LiveIntervals。
2. SlotIndex。
3. RegAllocFast：给 O0。
4. RegAllocGreedy：给 O1。
5. LinearScan fallback。
6. Spill / reload 插入。
7. StackSlotColoring。
8. PreRA Scheduler。
9. PostRA Scheduler。
10. Machine pass：

```text
MachineCSE
MachineDCE
MachineLICM
MachineSink
PeepholeOptimizer
BranchRelaxation
IfConversion 简化版
TailDuplication 简化版
```

11. Cortex-A53 调度模型：

```text
提前 load
隐藏 load-use latency
乘法/除法与独立指令交错
避免过大 unroll
保护 32KB L1I / 32KB L1D
```

验收标准：

```text
spill 数量可控。
内层循环寄存器分配稳定。
load-use stall 减少。
无意义 mov/add/sub 被 peephole 删除。
callee-saved 使用正确。
```

---

# Phase 8：NEON、多线程、性能工程与最终收敛

目标：完成“强大的编译器”最后一公里。

交付物：

1. NEONVectorizer：

```text
i32 x4
f32 x4
vector load/store
vector add/mul
float FMLA
scalar remainder loop
```

2. VectorCostModel：

```text
A53 vector width = 4
连续内存访问才向量化
小循环不强行向量化
```

3. ParallelRuntime：

```text
pthread
2 workers
绑定 CPU 2 和 CPU 3
sy_parallel_for
```

4. ParallelLoopEmit：

```text
只并行无循环携带依赖的最外层 tile loop
trip count < 4096 不并行
-O1 才启用
SYCC_DISABLE_PARALLEL=1 可关闭
```

5. 完整 pipeline：

```text
-O0：正确性优先
-O1：HIR + Polyhedral + MIR scalar + loop + vector + parallel + machine opt
```

6. 调优工具：

```text
SYCC_DUMP_HIR=1
SYCC_DUMP_MIR=1
SYCC_DUMP_LIR=1
SYCC_DISABLE_POLY=1
SYCC_DISABLE_VECTOR=1
SYCC_DISABLE_PARALLEL=1
pass timing
benchmark report
```

7. Benchmark 收敛：

```text
功能测试全过
性能测试分类调优
matmul / stencil / convolution / sort / recursion / float benchmark 单独分析
```

验收标准：

```text
-O0 功能稳定。
-O1 性能明显提升。
矩阵类 benchmark 出现 tile + vector。
大循环可双核并行。
最终汇编稳定、可链接、可运行、可复现。
```

---

# 总体里程碑顺序

```text
Phase 1：能编译
Phase 2：能组织 pass
Phase 3：能保留高层语义
Phase 4：能做 SSA 标量优化
Phase 5：能优化循环和数组程序
Phase 6：能生成高质量 AArch64
Phase 7：能做好寄存器和机器级优化
Phase 8：能利用 NEON、双核并行并完成性能收敛
```

# 最终建议

不要一开始就做多面体、NEON、并行和复杂寄存器分配。最稳的路线是：

```text
先正确，再 SSA，再循环优化，再后端质量，再性能专项。
```

这个 8 Phase 计划能把原方案拆成可验收、可并行开发、可逐步上线的工程路线。
