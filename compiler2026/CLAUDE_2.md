# CLAUDE.md — SySY→AArch64 编译器开发工作流

本文件指导 Claude 在此项目中的开发行为规范。**请在每次对话开始时完整阅读本文件。**

---

## 项目概览

目标：从零构建 SySY2022 → ARMv8-A (Cortex-A53) 编译器。

架构：三层 IR（HIR → MIR → LIR）+ New PassManager（CRTP）。

测评环境：CG-FPGA15EG，`isolcpus=2,3`，通过 `gcc -march=armv8-a output.s` 汇编链接。

关键文档：
- `plan1.md` — 完整编译器设计方案（含第 1~16 节）
---

## 一、强制工作流程

**在每一轮代码生成或修改结束后，Claude 必须按以下顺序执行：**

### 步骤 1：工作说明

每轮结束时输出一个 `## 本轮工作说明` 块，内容包含：

```
## 本轮工作说明

**本轮目标**：[描述本轮要实现的功能/修复的问题]

**修改的文件**：
- `path/to/file.h` — [具体修改了什么，为什么]
- `path/to/file.cpp` — [具体修改了什么，为什么]

**关键设计决策**：
- [解释任何非显而易见的设计选择]

**已知限制/遗留问题**：
- [本轮未处理但需要后续关注的问题]

**下一步建议**：
- [建议下一轮处理的内容]
```

### 步骤 2：运行测试

修改代码后立即运行对应的测试套件。测试分级如下：

#### 2a. 单元测试（每次修改必须通过）

```bash
cd build && cmake .. -DCMAKE_BUILD_TYPE=Debug && make -j$(nproc) 2>&1 | head -50
# 如果构建失败，立即进入步骤 3（错误诊断）

./bin/compiler_test --gtest_filter="[修改相关的测试名]"
```

#### 2b. 功能测试（每个组件完成后运行）

```bash
# 运行 -O0 功能测试集
cd test/functional
for f in *.sy; do
    ./run_test.sh "$f" -O0 && echo "PASS: $f" || echo "FAIL: $f"
done
```

#### 2c. 性能测试（仅在 O1 优化 Pass 修改后运行）

```bash
# 运行性能测试（需要 ARM 环境 / QEMU）
cd test/performance
./run_perf.sh -O1
```

### 步骤 3：错误诊断与修复（测试失败时）

**如果任何测试失败，禁止进入下一轮开发，必须先完成以下流程：**

#### 3a. 收集诊断信息

```bash
# 开启 IR dump 查看各阶段输出
SYCC_DUMP_HIR=1 SYCC_DUMP_MIR=1 SYCC_DUMP_LIR=1 \
    ./compiler failing_case.sy -S -o /tmp/out.s 2>&1 | tee /tmp/debug.log

# PGO 相关失败额外开启
SYCC_PGO_DUMP_COUNTERS=1 SYCC_PGO_DUMP_HOTNESS=1 \
    ./compiler failing_case.sy -S -o /tmp/out.s --pgo-use=profile.raw 2>&1
```

#### 3b. 错误分类与处理策略

| 错误类型 | 判断依据 | 处理方式 |
|---|---|---|
| 编译错误 | `make` 输出错误 | 直接修复，重新构建 |
| 段错误/断言 | 运行时 crash | 用 debug 模式 + `SYCC_DUMP_*` 定位 |
| 输出错误 | 结果与期望不符 | 对比各层 IR dump，找到引入错误的 Pass |
| 性能回退 | 运行时间变长 | 对比 LIR dump，检查展开/向量化是否退化 |
| PGO 计数器为零 | profile.raw 全零 | 检查插桩 Pass 是否正确注入全局数组 |

#### 3c. 回退机制

```bash
# 每次开始新一轮开发前，先打 tag
git tag -a "round-N-start" -m "开始第 N 轮开发"

# 如果修复失败，或引入了更多错误，执行回退
git stash   # 先暂存当前修改
# 或
git reset --hard "round-N-start"

# 回退后必须说明原因：
# "回退到 round-N-start，因为 [具体原因]，计划改为 [新方案]"
```

**回退决策规则：**
- 超过 **3 次**修复尝试仍无法通过测试 → 必须回退，重新分析问题
- 修复引入了**新的测试失败** → 立即回退
- 修复涉及**架构性改动**（如修改 Pass 接口、IR 数据结构）且失败 → 必须回退重新设计

---

## 二、开发规范

### 2.1 构建系统

```bash
# 标准构建
mkdir -p build && cd build
cmake .. -DCMAKE_BUILD_TYPE=Debug \
         -DCMAKE_CXX_STANDARD=17 \
         -DSYCC_ENABLE_TESTS=ON \
         -DSYCC_ENABLE_PGO=ON
make -j$(nproc)

# Release 构建（性能测试用）
cmake .. -DCMAKE_BUILD_TYPE=Release && make -j$(nproc)

# 单文件重编（加速调试）
make -j$(nproc) compiler_test
```

### 2.2 代码风格

- **命名空间**：`hir::` / `mir::` / `lir::` / `pgo::` / `pass::` / `analysis::` / `aarch64::`
- **头文件保护**：`#pragma once`
- **RTTI**：使用项目自有 `isa<>` / `cast<>` / `dyn_cast<>`（见 `include/Common/Casting.h`）
- **内存**：优先 `BumpAllocator`，堆分配用 `std::unique_ptr`
- **容器**：`SmallVector<T, N>` 替代 `std::vector`，`DenseMap<K,V>` 替代 `std::unordered_map`
- **Pass 定义**：继承 `pass::PassInfoMixin<Derived>`，实现 `run()` 方法

### 2.3 文件对应关系

每个 `.h` 文件在 `src/` 下有对应的 `.cpp`（镜像目录结构）。新增组件时：
1. 先写头文件（接口设计），让 Claude 确认接口合理后再写实现
2. 头文件放 `include/`，实现文件放 `src/`

---

## 三、开发阶段划分

按以下顺序开发，每个阶段完成后必须通过对应测试再进入下一阶段：

```
阶段 0: 公共基础设施
  → include/Common/{Types,Casting,SmallVector,DenseMap,BumpAllocator}.h
  → 测试：unit/test_common.cpp

阶段 1: Pass 基础设施
  → include/PassManager/{Pass,PassManager,AnalysisManager,PassBuilder}.h
  → 测试：unit/test_passmanager.cpp

阶段 2: 前端（Lexer + Parser + Sema）
  → 测试：functional/ 中所有 -O0 用例的词法/语法/语义正确性

阶段 3: HIR 设计与 AST→HIR Lowering
  → 测试：SYCC_DUMP_HIR=1 验证输出结构正确

阶段 4: HIR 优化 Pass（ConstFold, EarlyInline, ArrayFlatten）
  → 测试：functional/ -O0，同时 dump HIR 验证优化效果

阶段 5: 多面体子系统（ScopDetection + ScheduleOptimizer）
  → 测试：性能测试中矩阵乘用例的 HIR dump

阶段 6: MIR 设计与 HIR→MIR Lowering（SSA 构建）
  → 测试：SYCC_DUMP_MIR=1 验证 SSA 性质（每个值恰好一次定义）

阶段 7: MIR 标量优化 Pass（Mem2Reg, SCCP, GVN, DCE...）
  → 测试：functional/ 全部 -O0，性能测试 -O1 标量

阶段 8: MIR 循环优化 Pass（LICM, LoopUnroll, LSR...）
  → 测试：性能测试 -O1，观察循环 dump

阶段 9: IPO Pass（FunctionInline, GlobalDCE...）
  → 测试：功能测试（内联不得改变语义）

阶段 10: LIR 设计与指令选择（MIR→LIR）
  → 测试：SYCC_DUMP_LIR=1 验证指令选择正确

阶段 11: 寄存器分配（RegAllocGreedy）
  → 测试：functional/ 全部，检查生成汇编可被 gcc 汇编

阶段 12: 后端优化（Peephole, Scheduler, NEON）
  → 测试：性能测试 -O1 完整流程

阶段 13: 多线程运行时（parallel_rt）
  → 测试：性能测试 -O1 并行用例，验证绑核正确

---

## 四、测试文件结构

```
test/
├── functional/           # 功能正确性（-O0，比对输出）
│   ├── run_test.sh       # 单用例测试脚本
│   └── *.sy + *.expected # 测试用例 + 期望输出

├── performance/          # 性能测试（-O1，测运行时间）
│   ├── run_perf.sh
│   └── *.sy + *.input

├── unit/                 # 单元测试（GoogleTest）
│   ├── test_common.cpp
│   ├── test_passmanager.cpp
│   ├── test_hir.cpp
│   ├── test_mir.cpp
│   ├── test_lir.cpp
│   
```

### 4.1 run_test.sh 模板

```bash
#!/bin/bash
# test/functional/run_test.sh
SY=$1; OPT=${2:--O0}
COMPILER=../../build/bin/compiler

$COMPILER "$SY" -S -o /tmp/test_out.s $OPT || exit 1
gcc -march=armv8-a /tmp/test_out.s ../../runtime/sylib.c -o /tmp/test_bin || exit 1

EXPECTED="${SY%.sy}.expected"
ACTUAL=$(/tmp/test_bin < "${SY%.sy}.input" 2>&1)

if diff -q <(echo "$ACTUAL") "$EXPECTED" > /dev/null; then
    exit 0
else
    echo "EXPECTED:"; cat "$EXPECTED"
    echo "ACTUAL:  "; echo "$ACTUAL"
    exit 1
fi
```
## 五、常用调试命令速查

```bash
# 查看各层 IR
SYCC_DUMP_HIR=1  ./compiler x.sy -S -o /dev/null 2>&1 | less
SYCC_DUMP_MIR=1  ./compiler x.sy -S -o /dev/null 2>&1 | less
SYCC_DUMP_LIR=1  ./compiler x.sy -S -o /dev/null 2>&1 | less

# 禁用某个子系统（隔离测试）
SYCC_DISABLE_POLY=1     ./compiler x.sy -S -o out.s -O1
SYCC_DISABLE_VECTOR=1   ./compiler x.sy -S -o out.s -O1
SYCC_DISABLE_PARALLEL=1 ./compiler x.sy -S -o out.s -O1


# 检查汇编输出
cat out.s | grep -E "(madd|fmla|ld[1-4]|st[1-4]|cbz|cbnz)"
# 期望：有 madd, fmla 说明融合乘加生效
# 期望：有 cbz/cbnz 说明 compare+branch 合并生效

# QEMU 运行（无真机时）
qemu-aarch64 -L /usr/aarch64-linux-gnu ./test_bin < input.txt

# 对比两个版本的汇编差异
```

---

## 六、错误处理 SOP（标准操作程序）

### 场景 A：构建失败

```
1. 查看 make 输出的第一条错误（不是最后一条）
2. 确认错误文件和行号
3. 检查：
   a. 头文件包含是否正确（命名空间/路径）
   b. 模板实例化是否提供了所需类型
   c. CRTP 继承是否有循环依赖
4. 修复 → 重新 make → 检查是否引入新错误
```

### 场景 B：功能测试失败（输出错误）

```
1. 用 SYCC_DUMP_HIR/MIR/LIR=1 查看失败用例的 IR
2. 二分法：逐个禁用 Pass（SYCC_DISABLE_*），找到引入错误的 Pass
3. 在该 Pass 内部添加 assert 验证 IR 不变量（SSA 性质、Use-Def 链等）
4. 如果是 SSA 破坏，检查 replaceAllUsesWith 是否正确更新 Use 链
5. 如果是 lowering 错误，检查边界情况（空数组、零维度、void 函数等）
```

### 场景 C：性能回退

```
1. 对比 -O1 和 --pgo-use 的 LIR dump
2. 检查关键指标：
   - 热循环的展开因子是否如预期变大
   - 热 BB 布局是否连续（无多余 b 跳转）
   - 内联决策是否符合热度
3. 用 SYCC_PGO_DUMP_HOTNESS=1 确认热度分析结果正确
4. 如果热度数据本身错误，检查 ProfileReader 的 MST 边推导逻辑
```

---

## 七、每轮结束 Checklist

Claude 在每轮结束时，必须确认以下每一项：

- [ ] 所有新增文件都有对应的头文件和实现文件
- [ ] 新增的 Pass 已在 `PassBuilder` 的对应 pipeline 中注册
- [ ] 新增的分析 Pass 已处理 `invalidation` 声明
- [ ] 构建成功（无 warning 视为潜在错误，应修复）
- [ ] 相关功能测试通过
- [ ] 已输出 `## 本轮工作说明` 块
- [ ] 如果测试失败，已完成错误诊断并修复（或已回退并说明原因）

---

## 八、与 Claude 对话的建议方式

- **开始新功能时**：说 "开始阶段 N：[功能名]，按 CLAUDE.md 工作流执行"
- **测试失败时**：粘贴失败的测试输出 + `SYCC_DUMP_*` 的 IR dump，说 "请诊断并修复"
- **需要回退时**：说 "回退到 round-N-start，重新设计 [具体原因]"
