# 从零构建 SySY2022→ARMv8-A 编译器：完整设计方案

---

## 目录

1. [总体架构](#1-总体架构)
2. [代码仓库结构](#2-代码仓库结构)
3. [多层 IR 设计](#3-多层-ir-设计)
4. [Pass 基础设施（New PassManager + CRTP）](#4-pass-基础设施)
5. [前端设计](#5-前端设计)
6. [分析 Pass 详细设计](#6-分析-pass-详细设计)
7. [HIR 层优化 Pass](#7-hir-层优化-pass)
8. [多面体优化子系统（Polly-like）](#8-多面体优化子系统)
9. [MIR 层优化 Pass](#9-mir-层优化-pass)
10. [IR Lowering 设计](#10-ir-lowering-设计)
11. [后端（LIR）设计与 Pass](#11-后端-lir-设计与-pass)
12. [寄存器分配](#12-寄存器分配)
13. [多线程优化方案](#13-多线程优化方案)
14. [ARM Cortex-A53 特定优化](#14-arm-cortex-a53-特定优化)
15. [Pass Pipeline 完整执行顺序](#15-pass-pipeline-完整执行顺序)
16. [性能工程与调优策略](#16-性能工程与调优策略)

---

## 1. 总体架构

### 1.1 编译流水线总览

```
┌─────────────────────────────────────────────────────────────────────┐
│                        SySY Source Code (.sy)                       │
└───────────────────────────────┬─────────────────────────────────────┘
                                │
                    ┌───────────▼───────────┐
                    │   Frontend (Lexer +    │
                    │   Parser + Sema)       │
                    └───────────┬───────────┘
                                │ AST
                    ┌───────────▼───────────┐
                    │   AST → HIR Lowering   │
                    └───────────┬───────────┘
                                │
            ┌───────────────────▼───────────────────┐
            │           HIR (High-level IR)          │
            │   ┌─────────────────────────────────┐  │
            │   │  Affine Sub-IR (Loop/Array)     │  │
            │   │  Structured Control Flow        │  │
            │   │  Array Semantics Preserved      │  │
            │   └─────────────────────────────────┘  │
            │   Passes: ConstFold, Inline(early),    │
            │   ArrayOpt, Polyhedral Transforms      │
            └───────────────────┬───────────────────┘
                                │
                    ┌───────────▼───────────┐
                    │   HIR → MIR Lowering   │
                    │   (SSA Construction)    │
                    └───────────┬───────────┘
                                │
            ┌───────────────────▼───────────────────┐
            │           MIR (Mid-level IR)           │
            │   ┌─────────────────────────────────┐  │
            │   │  SSA Form, CFG-based            │  │
            │   │  Target-Independent             │  │
            │   │  Phi Nodes, Typed Values        │  │
            │   └─────────────────────────────────┘  │
            │   Passes: Mem2Reg, SCCP, GVN, DCE,    │
            │   LICM, LoopUnroll, Inline, TCO,       │
            │   SROA, JumpThread, SimplifyCFG...     │
            └───────────────────┬───────────────────┘
                                │
                    ┌───────────▼───────────┐
                    │   MIR → LIR Lowering   │
                    │   (Instruction Select)  │
                    └───────────┬───────────┘
                                │
            ┌───────────────────▼───────────────────┐
            │       LIR (Low-level Machine IR)       │
            │   ┌─────────────────────────────────┐  │
            │   │  ARM AArch64 Instructions       │  │
            │   │  Virtual Registers → Physical   │  │
            │   │  Frame Layout, ABI              │  │
            │   └─────────────────────────────────┘  │
            │   Passes: PreRA-Sched, RegAlloc,       │
            │   PostRA-Sched, Peephole, MachOutliner │
            └───────────────────┬───────────────────┘
                                │
                    ┌───────────▼───────────┐
                    │   MC Layer (Assembly    │
                    │   Emission)             │
                    └───────────┬───────────┘
                                │
            ┌───────────────────▼───────────────────┐
            │          ARM Assembly (.s file)         │
            └─────────────────────────────────────────┘
```

### 1.2 设计哲学

* **三层 IR**：HIR（保留高层语义,适合多面体优化）→ MIR（SSA,适合标量优化）→ LIR（机器指令,适合后端优化）
* **Pass 基础设施**：采用 LLVM New PassManager 架构思想,CRTP 实现零开销多态
* **分析-变换分离**：分析结果由 AnalysisManager 缓存管理,变换 Pass 声明 invalidation
* **渐进式降低(Progressive Lowering)**：每一层只做该层最擅长的优化,信息逐层降低

---

## 2. 代码仓库结构

```
compiler/
├── CMakeLists.txt
├── README.md
│
├── include/                           # 所有头文件
│   ├── Common/
│   │   ├── Types.h                    # 基础类型定义 (i32, f32, void, array types)
│   │   ├── Casting.h                  # LLVM-style RTTI (isa<>, cast<>, dyn_cast<>)
│   │   ├── SmallVector.h             # 栈上小向量
│   │   ├── StringRef.h               # 非拥有字符串引用
│   │   ├── DenseMap.h                # 开放地址哈希表
│   │   ├── BumpAllocator.h           # Arena 分配器
│   │   ├── GraphTraits.h             # 图遍历 trait
│   │   ├── STLExtras.h              # 辅助工具
│   │   └── Debug.h                   # 调试输出宏
│   │
│   ├── Frontend/
│   │   ├── Token.h                    # Token 类型枚举
│   │   ├── Lexer.h                    # 词法分析器
│   │   ├── AST.h                      # AST 节点定义
│   │   ├── Parser.h                   # 语法分析器
│   │   ├── Sema.h                     # 语义分析(类型检查等)
│   │   └── ASTVisitor.h              # Visitor 模式基类
│   │
│   ├── HIR/                           # High-level IR
│   │   ├── HIRModule.h
│   │   ├── HIRFunction.h
│   │   ├── HIRBasicBlock.h
│   │   ├── HIRInstruction.h           # 所有 HIR 指令定义
│   │   ├── HIRValue.h                 # HIR 值系统
│   │   ├── HIRType.h                  # HIR 类型系统
│   │   ├── HIRBuilder.h               # HIR 构造辅助
│   │   ├── HIRDialect.h              # Affine 方言接口
│   │   ├── AffineExpr.h              # 仿射表达式
│   │   ├── AffineMap.h               # 仿射映射
│   │   └── HIRPrinter.h              # 文本输出
│   │
│   ├── MIR/                           # Mid-level IR (SSA)
│   │   ├── MIRModule.h
│   │   ├── MIRFunction.h
│   │   ├── MIRBasicBlock.h
│   │   ├── MIRInstruction.h
│   │   ├── MIRValue.h
│   │   ├── MIRType.h
│   │   ├── MIRConstant.h
│   │   ├── MIRBuilder.h
│   │   ├── MIRUse.h                  # Use-Def 链
│   │   ├── MIRUser.h                 # User 基类
│   │   └── MIRPrinter.h
│   │
│   ├── LIR/                           # Low-level Machine IR
│   │   ├── MachineModule.h
│   │   ├── MachineFunction.h
│   │   ├── MachineBasicBlock.h
│   │   ├── MachineInstr.h
│   │   ├── MachineOperand.h           # 寄存器/立即数/内存操作数
│   │   ├── MachineRegisterInfo.h      # 虚拟/物理寄存器管理
│   │   ├── TargetInstrInfo.h          # 目标指令信息接口
│   │   ├── TargetRegisterInfo.h       # 目标寄存器信息接口
│   │   ├── MachineFrameInfo.h         # 栈帧信息
│   │   ├── LiveInterval.h            # 活跃区间
│   │   ├── LiveRange.h
│   │   ├── SlotIndex.h               # 指令编号
│   │   └── MachinePrinter.h
│   │
│   ├── Target/                        # 目标相关
│   │   └── AArch64/
│   │       ├── AArch64InstrInfo.h
│   │       ├── AArch64RegisterInfo.h
│   │       ├── AArch64FrameLowering.h
│   │       ├── AArch64ISelDAG.h       # Selection DAG 指令选择
│   │       ├── AArch64ISelPattern.h   # 模式匹配指令选择
│   │       ├── AArch64CallingConv.h   # 调用约定(AAPCS64)
│   │       ├── AArch64MCInst.h        # MC 层指令
│   │       ├── AArch64AsmPrinter.h    # 汇编输出
│   │       └── AArch64Subtarget.h     # Cortex-A53 子目标
│   │
│   ├── PassManager/                   # Pass 基础设施
│   │   ├── Pass.h                     # CRTP Pass 基类
│   │   ├── PassManager.h             # PassManager<IRUnit> 模板
│   │   ├── AnalysisManager.h         # AnalysisManager<IRUnit> 模板
│   │   ├── PassBuilder.h             # Pipeline 构建器
│   │   ├── PassRegistry.h            # Pass 注册
│   │   └── PassInstrumentation.h     # Pass 插桩(调试/计时)
│   │
│   ├── Analysis/                      # 分析 Pass
│   │   ├── DominatorTree.h
│   │   ├── PostDominatorTree.h
│   │   ├── LoopInfo.h
│   │   ├── LoopNestAnalysis.h
│   │   ├── NaturalLoopInfo.h
│   │   ├── AliasAnalysis.h
│   │   ├── BasicAliasAnalysis.h
│   │   ├── GlobalsModRef.h
│   │   ├── LiveVariables.h
│   │   ├── LiveIntervals.h
│   │   ├── ReachingDefinitions.h
│   │   ├── CallGraph.h
│   │   ├── DependenceAnalysis.h
│   │   ├── ScalarEvolution.h
│   │   ├── MemorySSA.h
│   │   ├── BranchProbability.h
│   │   ├── BlockFrequency.h
│   │   └── CostModel.h
│   │
│   ├── Transforms/                    # 变换 Pass
│   │   ├── HIR/
│   │   │   ├── HIRConstantFold.h
│   │   │   ├── HIRArrayFlatten.h
│   │   │   ├── HIRGlobalPromotion.h
│   │   │   ├── HIREarlyInline.h
│   │   │   └── HIRSimplify.h
│   │   │
│   │   ├── Polyhedral/               # 多面体优化
│   │   │   ├── ScopDetection.h
│   │   │   ├── ScopInfo.h
│   │   │   ├── DependenceInfo.h
│   │   │   ├── ScheduleOptimizer.h
│   │   │   ├── CodeGeneration.h
│   │   │   ├── PolyhedralModel.h     # ISL-like 整数集合操作
│   │   │   ├── IslSimplify.h
│   │   │   ├── LoopTiling.h
│   │   │   ├── LoopInterchange.h
│   │   │   ├── LoopFusion.h
│   │   │   ├── LoopFission.h
│   │   │   └── AutoParallelize.h
│   │   │
│   │   ├── Scalar/                    # MIR 标量优化
│   │   │   ├── Mem2Reg.h
│   │   │   ├── SROA.h
│   │   │   ├── SCCP.h
│   │   │   ├── GVN.h
│   │   │   ├── CSE.h
│   │   │   ├── DCE.h
│   │   │   ├── ADCE.h
│   │   │   ├── CopyPropagation.h
│   │   │   ├── ConstantPropagation.h
│   │   │   ├── JumpThreading.h
│   │   │   ├── SimplifyCFG.h
│   │   │   ├── TailCallElim.h
│   │   │   ├── Reassociate.h
│   │   │   ├── InstCombine.h
│   │   │   └── CorrelatedValueProp.h
│   │   │
│   │   ├── Loop/                      # MIR 循环优化
│   │   │   ├── LICM.h
│   │   │   ├── LoopUnroll.h
│   │   │   ├── LoopStrengthReduce.h
│   │   │   ├── LoopRotate.h
│   │   │   ├── LoopSimplify.h
│   │   │   ├── LoopDeletion.h
│   │   │   ├── LoopIdiomRecognize.h
│   │   │   ├── IndVarSimplify.h
│   │   │   └── LoopVectorize.h
│   │   │
│   │   ├── IPO/                       # 过程间优化
│   │   │   ├── FunctionInline.h
│   │   │   ├── GlobalDCE.h
│   │   │   ├── GlobalOpt.h
│   │   │   ├── ArgumentPromotion.h
│   │   │   ├── DeadArgElim.h
│   │   │   ├── FunctionAttrs.h
│   │   │   ├── CallerCalleeOpt.h
│   │   │   └── IPConstantProp.h
│   │   │
│   │   └── Machine/                   # 后端优化
│   │       ├── MachineCSE.h
│   │       ├── MachineDCE.h
│   │       ├── MachineLICM.h
│   │       ├── MachineSink.h
│   │       ├── MachineOutliner.h
│   │       ├── PeepholeOptimizer.h
│   │       ├── BranchRelaxation.h
│   │       ├── IfConversion.h
│   │       ├── TailDuplication.h
│   │       └── StackSlotColoring.h
│   │
│   ├── CodeGen/                       # 代码生成
│   │   ├── SelectionDAG/
│   │   │   ├── SelectionDAG.h
│   │   │   ├── SelectionDAGNode.h
│   │   │   ├── SelectionDAGBuilder.h
│   │   │   ├── DAGCombiner.h
│   │   │   ├── LegalizeDAG.h
│   │   │   └── InstrEmitter.h
│   │   │
│   │   ├── RegAlloc/
│   │   │   ├── RegAllocBase.h
│   │   │   ├── RegAllocFast.h
│   │   │   ├── RegAllocLinearScan.h
│   │   │   ├── RegAllocGraphColoring.h
│   │   │   ├── RegAllocGreedy.h
│   │   │   ├── RegAllocPBQP.h
│   │   │   ├── LiveRangeEdit.h
│   │   │   ├── Spiller.h
│   │   │   ├── SplitKit.h
│   │   │   ├── VirtRegMap.h
│   │   │   └── HopfieldRegAlloc.h     # Hopfield 网络寄存器分配
│   │   │
│   │   ├── Scheduling/
│   │   │   ├── ScheduleDAG.h
│   │   │   ├── SchedStrategy.h
│   │   │   ├── PreRAScheduler.h
│   │   │   ├── PostRAScheduler.h
│   │   │   ├── MachineScheduler.h
│   │   │   └── CortexA53SchedModel.h  # A53 调度模型
│   │   │
│   │   └── Vectorize/
│   │       ├── NEONVectorizer.h
│   │       ├── SLPVectorizer.h
│   │       └── VectorCostModel.h
│   │
│   └── Parallel/                      # 多线程运行时
│       ├── ParallelRuntime.h
│       ├── ThreadPool.h
│       └── ParallelLoopEmit.h
│
├── src/                               # 实现文件 (镜像 include 结构)
│   ├── main.cpp                       # 编译器入口
│   ├── Common/...
│   ├── Frontend/...
│   ├── HIR/...
│   ├── MIR/...
│   ├── LIR/...
│   ├── Target/AArch64/...
│   ├── PassManager/...
│   ├── Analysis/...
│   ├── Transforms/...
│   ├── CodeGen/...
│   └── Parallel/...
│
├── runtime/                           # 运行时库
│   ├── sylib.h                        # SySY 运行时库头文件
│   ├── sylib.c                        # SySY 运行时库实现
│   ├── parallel_rt.c                  # 多线程运行时(pthread)
│   └── parallel_rt.h
│
├── test/
│   ├── functional/                    # 功能测试
│   ├── performance/                   # 性能测试
│   ├── unit/                          # 单元测试
│   └── lit.cfg.py                     # 测试配置
│
└── tools/
    ├── sycc-opt/                      # 独立优化工具(类似 mlir-opt)
    └── sycc-translate/                # IR 翻译工具
```

---

## 3. 多层 IR 设计

### 3.1 HIR（High-level IR）

HIR 保留了源程序的高层语义，特别是循环结构、数组访问模式和函数调用语义。这是进行多面体优化的关键层级。

#### 3.1.1 HIR 类型系统

```cpp
// include/HIR/HIRType.h
namespace hir {

enum class TypeKind {
    Void, Int32, Float32, 
    Array,          // 多维数组 [d1][d2]...[dn] x element_type
    Pointer,        // 指向元素的指针(函数参数中的数组)
    Function,       // 函数类型
    Index           // 循环索引类型(Affine 方言)
};

class HIRType {
    TypeKind kind;
public:
    static HIRType getVoid();
    static HIRType getInt32();
    static HIRType getFloat32();
    static HIRType getIndex();
    bool isInteger() const;
    bool isFloat() const;
};

class ArrayType : public HIRType {
    HIRType elementType;
    SmallVector<int64_t, 4> dimensions; // -1 表示动态维度
public:
    int64_t getDim(unsigned i) const;
    unsigned getNumDims() const;
    HIRType getElementType() const;
    int64_t getTotalElements() const;  // 静态维度总元素数
};

class FunctionType : public HIRType {
    HIRType returnType;
    SmallVector<HIRType, 4> paramTypes;
};
} // namespace hir
```

#### 3.1.2 HIR 值系统

```cpp
// include/HIR/HIRValue.h
namespace hir {

class HIRValue {
    HIRType type;
    std::string name;
    SmallVector<HIRInstruction*, 4> users; // Use 链
public:
    void addUser(HIRInstruction* user);
    void replaceAllUsesWith(HIRValue* newVal);
    iterator_range<user_iterator> users();
};

// 常量值
class HIRConstant : public HIRValue {
public:
    static HIRConstant* getInt(int32_t val);
    static HIRConstant* getFloat(float val);
    static HIRConstant* getZeroInitializer(HIRType ty);
};

// 函数参数
class HIRArgument : public HIRValue {
    unsigned argIndex;
    HIRFunction* parent;
};
} // namespace hir
```

#### 3.1.3 HIR 指令集

HIR 指令分为几大类：

```cpp
// include/HIR/HIRInstruction.h
namespace hir {

enum class HIROpcode {
    // === 算术运算 ===
    IAdd, ISub, IMul, IDiv, IMod,       // 整数
    FAdd, FSub, FMul, FDiv,             // 浮点
    INeg, FNeg,                          // 取负
    
    // === 比较 ===
    ICmpEq, ICmpNe, ICmpLt, ICmpLe, ICmpGt, ICmpGe,
    FCmpEq, FCmpNe, FCmpLt, FCmpLe, FCmpGt, FCmpGe,
    
    // === 类型转换 ===
    IntToFloat, FloatToInt,
    
    // === 逻辑运算 ===
    LogicalAnd, LogicalOr, LogicalNot,
    
    // === 内存操作 ===
    Alloca,                              // 栈分配
    GlobalRef,                           // 全局变量引用
    Load,                                // 加载
    Store,                               // 存储
    
    // === 数组操作 (保留高层语义) ===
    ArrayAlloc,                          // 数组栈分配
    ArrayLoad,                           // array[i][j]... 加载
    ArrayStore,                          // array[i][j]... 存储
    ArrayGEP,                            // 数组元素地址计算(通用)
    
    // === 仿射内存操作 (Affine 方言) ===
    AffineLoad,                          // 仿射加载: affine.load %A[%i + 1, %j * 2]
    AffineStore,                         // 仿射存储
    
    // === 控制流 ===
    Branch,                              // 无条件跳转
    CondBranch,                          // 条件跳转
    Return,                              // 返回
    
    // === 结构化控制流 (SCF 方言) ===
    SCFFor,                              // for %iv = %lb to %ub step %step { ... }
    SCFWhile,                            // while (%cond) { ... }
    SCFIf,                               // if (%cond) { ... } else { ... }
    SCFYield,                            // 结构化区域的 yield
    
    // === 仿射控制流 (Affine 方言) ===
    AffineFor,                           // affine.for %i = 0 to N { ... }
    AffineIf,                            // affine.if (affine_condition) { ... }
    AffineParallelFor,                   // affine.parallel_for (标记可并行)
    
    // === 函数调用 ===
    Call,                                // 函数调用
    
    // === Phi (HIR 也可选支持) ===
    Phi
};

class HIRInstruction {
    HIROpcode opcode;
    HIRBasicBlock* parent;
    SmallVector<HIRValue*, 4> operands;
    HIRValue* result;  // nullptr for void instructions
public:
    // LLVM-style RTTI
    static bool classof(const HIRInstruction* I);
};

// === 仿射 For 循环指令 ===
// 这是 HIR 的核心特征：保留结构化循环信息
class AffineForInst : public HIRInstruction {
    HIRValue* inductionVar;    // 归纳变量
    AffineExpr lowerBound;     // 下界仿射表达式
    AffineExpr upperBound;     // 上界仿射表达式
    int64_t step;              // 步长
    HIRRegion* body;           // 循环体(一个 Region, 包含 BasicBlock 列表)
    
    // 循环可并行性标记
    bool isParallel = false;
    // 循环携带依赖距离向量
    SmallVector<int, 4> dependenceDistances;
public:
    AffineExpr getLowerBound() const;
    AffineExpr getUpperBound() const;
    int64_t getStep() const;
    HIRValue* getInductionVar() const;
    HIRRegion* getBody() const;
    int64_t getTripCount() const; // 静态已知时返回,否则-1
};

// === 仿射加载/存储 ===
class AffineLoadInst : public HIRInstruction {
    HIRValue* memref;           // 数组引用
    AffineMap accessMap;        // 仿射访问映射
    SmallVector<HIRValue*, 4> mapOperands; // 映射操作数(归纳变量等)
};

class AffineStoreInst : public HIRInstruction {
    HIRValue* value;
    HIRValue* memref;
    AffineMap accessMap;
    SmallVector<HIRValue*, 4> mapOperands;
};

// === Region (MLIR-style) ===
// Region 包含一组 BasicBlock,表示结构化控制流
class HIRRegion {
    SmallVector<std::unique_ptr<HIRBasicBlock>, 4> blocks;
    HIRInstruction* parentOp; // 拥有此 Region 的指令
public:
    HIRBasicBlock* getEntryBlock();
    void addBlock(std::unique_ptr<HIRBasicBlock> bb);
};
} // namespace hir
```

#### 3.1.4 仿射表达式与仿射映射

```cpp
// include/HIR/AffineExpr.h
namespace hir {

// 仿射表达式: c0*d0 + c1*d1 + ... + cn*dn + c
// 其中 di 是维度变量(归纳变量), si 是符号变量(循环不变量)
enum class AffineExprKind {
    Constant,       // 常量 c
    DimId,          // 维度 d_i
    SymbolId,       // 符号 s_i
    Add,            // expr + expr
    Mul,            // constant * expr (仿射限制: 乘法一侧必须是常量)
    Mod,            // expr mod constant
    FloorDiv,       // expr floordiv constant
    CeilDiv         // expr ceildiv constant
};

class AffineExpr {
    AffineExprKind kind;
    // union-like storage
public:
    static AffineExpr getConstant(int64_t val);
    static AffineExpr getDim(unsigned pos);
    static AffineExpr getSymbol(unsigned pos);
    
    AffineExpr operator+(const AffineExpr& rhs) const;
    AffineExpr operator*(int64_t rhs) const;
    
    bool isAffine() const;          // 是否严格仿射(线性)
    bool isQuasiAffine() const;     // 是否准仿射(含 mod, floordiv)
    
    int64_t evaluate(ArrayRef<int64_t> dims, ArrayRef<int64_t> symbols) const;
};

// 仿射映射: (d0, d1, ..., dn)[s0, s1, ..., sm] -> (expr0, expr1, ..., exprk)
class AffineMap {
    unsigned numDims;                // 维度数
    unsigned numSymbols;             // 符号数
    SmallVector<AffineExpr, 4> results; // 结果表达式
public:
    static AffineMap get(unsigned numDims, unsigned numSymbols,
                         ArrayRef<AffineExpr> results);
    
    // 例: (d0, d1) -> (d0, d1) 表示 A[i][j]
    // 例: (d0, d1) -> (d1, d0) 表示 A[j][i] (转置访问)
    // 例: (d0, d1) -> (d0 * N + d1) 表示线性化访问
    
    unsigned getNumResults() const;
    AffineExpr getResult(unsigned i) const;
    
    AffineMap compose(const AffineMap& other) const; // 映射复合
};

// 仿射约束集 (用于 Scop 的迭代域)
// { (d0, d1, ...) : A * (d, s, 1)^T >= 0 }
class IntegerSet {
    unsigned numDims;
    unsigned numSymbols;
    // 约束矩阵 A, 每行一个约束
    // 最后一列是常量列
    std::vector<std::vector<int64_t>> constraints;
    std::vector<bool> isEquality; // true = equality, false = inequality(>=0)
public:
    void addInequality(ArrayRef<int64_t> coeffs);    // >= 0
    void addEquality(ArrayRef<int64_t> coeffs);       // == 0
    
    bool isEmpty() const;           // Fourier-Motzkin 判空
    IntegerSet intersect(const IntegerSet& other) const;
    IntegerSet projectOut(unsigned dim) const; // 投影消除一个维度
    
    // 计算整数点数(若有界)
    std::optional<int64_t> countPoints() const;
};
} // namespace hir
```

#### 3.1.5 HIR Module/Function/BasicBlock

```cpp
// include/HIR/HIRModule.h
namespace hir {

class HIRModule {
    std::string name;
    SmallVector<std::unique_ptr<HIRFunction>, 16> functions;
    SmallVector<std::unique_ptr<HIRGlobalVariable>, 16> globals;
    BumpAllocator allocator; // 统一内存管理
public:
    HIRFunction* createFunction(StringRef name, FunctionType* type);
    HIRGlobalVariable* createGlobal(StringRef name, HIRType type, 
                                     HIRConstant* init);
    iterator_range<function_iterator> functions();
    iterator_range<global_iterator> globals();
};

class HIRFunction {
    std::string name;
    FunctionType* type;
    SmallVector<std::unique_ptr<HIRArgument>, 4> args;
    SmallVector<std::unique_ptr<HIRBasicBlock>, 16> blocks;
    HIRModule* parent;
    
    // 函数属性
    bool isDeclaration = false;  // 库函数声明
    bool noReturn = false;
    bool readOnly = false;       // 不修改全局状态
    bool noRecurse = false;
    unsigned inlineCost = 0;     // 内联代价估计
    
    // 嵌套 Region 支持(用于结构化控制流)
    HIRRegion bodyRegion;
public:
    HIRBasicBlock* createBlock(StringRef name = "");
    HIRBasicBlock* getEntryBlock();
};

class HIRBasicBlock {
    std::string name;
    HIRFunction* parent;
    // 使用侵入式链表存储指令
    IntrusiveList<HIRInstruction> instructions;
    SmallVector<HIRBasicBlock*, 4> predecessors;
    SmallVector<HIRBasicBlock*, 4> successors;
public:
    void appendInstruction(HIRInstruction* inst);
    void insertBefore(HIRInstruction* before, HIRInstruction* inst);
    HIRInstruction* getTerminator();
};

class HIRGlobalVariable {
    std::string name;
    HIRType type;
    HIRConstant* initializer; // nullptr for zero-initialized
    bool isConst;
};
} // namespace hir
```

#### 3.1.6 HIR 示例

对于 SySY 源代码:

```c
int A[100][100];
int B[100][100];
int C[100][100];

void matmul() {
    int i = 0;
    while (i < 100) {
        int j = 0;
        while (j < 100) {
            int k = 0;
            while (k < 100) {
                C[i][j] = C[i][j] + A[i][k] * B[k][j];
                k = k + 1;
            }
            j = j + 1;
        }
        i = i + 1;
    }
}
```

HIR 表示（文本格式）:

```
module {
  global @A : memref<100x100xi32> = zeroinitializer
  global @B : memref<100x100xi32> = zeroinitializer
  global @C : memref<100x100xi32> = zeroinitializer

  func @matmul() -> void {
    affine.for %i = 0 to 100 step 1 {
      affine.for %j = 0 to 100 step 1 {
        affine.for %k = 0 to 100 step 1 {
          %0 = affine.load @C[%i, %j]       // map: (d0, d1) -> (d0, d1)
          %1 = affine.load @A[%i, %k]       // map: (d0, d1) -> (d0, d1)
          %2 = affine.load @B[%k, %j]       // map: (d0, d1) -> (d0, d1)
          %3 = muli %1, %2 : i32
          %4 = addi %0, %3 : i32
          affine.store %4, @C[%i, %j]       // map: (d0, d1) -> (d0, d1)
        }
      }
    }
    return
  }
}
```

### 3.2 MIR（Mid-level IR, SSA Form）

MIR 是标准的 SSA 形式 IR，类似 LLVM IR。所有高层结构（循环、数组语义）已被降低为 CFG + 显式地址计算。

#### 3.2.1 MIR 类型系统

```cpp
// include/MIR/MIRType.h
namespace mir {

enum class TypeKind {
    Void, 
    Int1, Int8, Int32, Int64,   // 整数类型
    Float32, Float64,            // 浮点类型
    Pointer,                     // 指针类型
    Array,                       // 数组类型 [N x T]
    Vector                       // SIMD 向量类型 <N x T>
};

class MIRType {
    TypeKind kind;
public:
    unsigned getSizeInBits() const;
    unsigned getAlignInBytes() const;
    static MIRType getVoid();
    static MIRType getI1();
    static MIRType getI32();
    static MIRType getI64();
    static MIRType getF32();
    static MIRType getPtr(MIRType pointee);
    static MIRType getVector(unsigned numElems, MIRType elemType); // NEON
};
} // namespace mir
```

#### 3.2.2 MIR Value 与 Use-Def 链

```cpp
// include/MIR/MIRValue.h
namespace mir {

// Use: 记录一个 Value 被某个 Instruction 的第几个操作数使用
class Use {
    MIRValue* value;
    MIRUser* user;
    unsigned operandIndex;
    Use* prev; // 双向链表
    Use* next;
};

// User: 使用其他 Value 的实体(Instruction 继承自 User)
class MIRUser {
    SmallVector<Use, 4> operands;
public:
    MIRValue* getOperand(unsigned i) const;
    void setOperand(unsigned i, MIRValue* val);
    unsigned getNumOperands() const;
};

class MIRValue {
    MIRType type;
    std::string name;
    Use* useList; // 所有使用此 Value 的 Use 链表头
    
public:
    bool hasOneUse() const;
    bool hasNUses(unsigned n) const;
    bool use_empty() const;
    void replaceAllUsesWith(MIRValue* newVal); // RAUW
    
    // 遍历所有 user
    using user_iterator = /* ... */;
    iterator_range<user_iterator> users();
};
} // namespace mir
```

#### 3.2.3 MIR 指令集

```cpp
// include/MIR/MIRInstruction.h
namespace mir {

enum class MIROpcode {
    // === 算术 ===
    Add, Sub, Mul, SDiv, SRem,      // 有符号整数
    UDiv, URem,                       // 无符号整数
    FAdd, FSub, FMul, FDiv,          // 浮点
    Neg, FNeg,
    
    // === 位运算 ===
    Shl, LShr, AShr,                 // 移位
    And, Or, Xor,                    // 按位
    
    // === 比较 ===
    ICmp,                             // 整数比较 (带谓词)
    FCmp,                             // 浮点比较
    
    // === 转换 ===
    SIToFP, FPToSI,                  // 整数↔浮点
    ZExt, SExt, Trunc,               // 整数扩展/截断
    BitCast,                          // 位模式转换
    
    // === 内存 ===
    Alloca,                           // 栈分配
    Load,                             // 从地址加载
    Store,                            // 存储到地址
    GetElementPtr,                    // 地址偏移计算
    
    // === 控制流 ===
    Br,                               // 无条件跳转
    CondBr,                           // 条件分支 (cond, trueBB, falseBB)
    Switch,                           // 多路分支(可选)
    Ret,                              // 返回
    
    // === SSA ===
    Phi,                              // Phi 节点
    Select,                           // 三元选择 (cond ? a : b)
    
    // === 函数调用 ===
    Call,                             // 直接函数调用
    
    // === 向量操作 (NEON 向量化后) ===
    VectorSplat,                      // 标量广播到向量
    VectorExtract,                    // 提取元素
    VectorInsert,                     // 插入元素
    VectorAdd, VectorMul,            // 向量算术
    VectorFMA,                        // 融合乘加
    VectorLoad, VectorStore,         // 向量加载/存储
    
    // === 并行 (多线程) ===
    ParallelFor,                      // 并行循环(降低后变为运行时调用)
    
    // === 内置 ===
    Unreachable                       // 不可达
};

// 比较谓词
enum class ICmpPredicate { EQ, NE, SLT, SLE, SGT, SGE, ULT, ULE, UGT, UGE };
enum class FCmpPredicate { OEQ, ONE, OLT, OLE, OGT, OGE, UEQ, UNE };

class MIRInstruction : public MIRUser, public MIRValue {
    MIROpcode opcode;
    MIRBasicBlock* parent;
    
    // 指令标记
    bool isTerminator() const;
    bool mayReadMemory() const;
    bool mayWriteMemory() const;
    bool isCommutative() const;
    bool hasNoSideEffects() const; // 纯计算指令
    
    // Debug 信息
    unsigned sourceLine = 0;
};

class PhiInst : public MIRInstruction {
    SmallVector<std::pair<MIRValue*, MIRBasicBlock*>, 4> incomingValues;
public:
    void addIncoming(MIRValue* val, MIRBasicBlock* bb);
    MIRValue* getIncomingValueForBlock(MIRBasicBlock* bb);
    unsigned getNumIncoming() const;
};

class CallInst : public MIRInstruction {
    MIRFunction* callee;
    SmallVector<MIRValue*, 4> args;
    // 调用属性
    bool isTailCall = false;
    bool doesNotReturn = false;
    bool isReadOnly = false;
};

class AllocaInst : public MIRInstruction {
    MIRType allocatedType;
    unsigned numElements;     // 数组大小
    unsigned alignment;       // 对齐
};

class GetElementPtrInst : public MIRInstruction {
    MIRType sourceElementType;
    SmallVector<MIRValue*, 4> indices;
    bool inBounds = true;
};

class LoadInst : public MIRInstruction {
    MIRValue* pointer;
    unsigned alignment;
    bool isVolatile = false;
};

class StoreInst : public MIRInstruction {
    MIRValue* value;
    MIRValue* pointer;
    unsigned alignment;
    bool isVolatile = false;
};
} // namespace mir
```

#### 3.2.4 MIR Module/Function/BasicBlock

```cpp
// include/MIR/MIRModule.h
namespace mir {

class MIRModule {
    std::string sourceFilename;
    SmallVector<std::unique_ptr<MIRFunction>, 32> functions;
    SmallVector<std::unique_ptr<MIRGlobalVariable>, 32> globals;
    BumpAllocator allocator;
public:
    MIRFunction* getFunction(StringRef name);
    iterator_range<func_iterator> functions();
};

class MIRFunction {
    std::string name;
    MIRType returnType;
    SmallVector<std::unique_ptr<MIRArgument>, 8> args;
    std::list<std::unique_ptr<MIRBasicBlock>> blocks; // 用 list 保持稳定迭代器
    MIRModule* parent;
    
    // 函数属性(由分析 Pass 推断)
    struct Attributes {
        bool noReturn = false;
        bool readOnly = false;     // 不写内存
        bool readNone = false;     // 不读不写内存
        bool noRecurse = false;
        bool willReturn = true;
        bool noUnwind = true;      // SySY 无异常
        bool argMemOnly = false;   // 只访问参数指向的内存
    } attrs;
    
    unsigned inlineThreshold = 0; // 内联代价
};

class MIRBasicBlock {
    std::string label;
    MIRFunction* parent;
    IntrusiveList<MIRInstruction> instructions;
    
    // CFG 边
    SmallVector<MIRBasicBlock*, 4> preds;
    SmallVector<MIRBasicBlock*, 4> succs;
    
    // 频率信息(Profile-guided)
    double frequency = 1.0;
    bool isLandingPad = false;
public:
    void addPredecessor(MIRBasicBlock* bb);
    void addSuccessor(MIRBasicBlock* bb);
    MIRInstruction* getTerminator();
    
    // 遍历 Phi 节点
    iterator_range<phi_iterator> phis();
    // 遍历非 Phi 指令
    iterator_range<instr_iterator> nonphis();
};
} // namespace mir
```

#### 3.2.5 MIR 示例（matmul 降低后）

```
define void @matmul() {
entry:
    %A_ptr = global_ref @A
    %B_ptr = global_ref @B
    %C_ptr = global_ref @C
    br label %for.i.header

for.i.header:
    %i = phi i32 [0, %entry], [%i.next, %for.i.latch]
    %cmp.i = icmp slt i32 %i, 100
    condbr %cmp.i, %for.j.header, %exit

for.j.header:
    %j = phi i32 [0, %for.i.header], [%j.next, %for.j.latch]
    %cmp.j = icmp slt i32 %j, 100
    condbr %cmp.j, %for.k.header, %for.i.latch

for.k.header:
    %k = phi i32 [0, %for.j.header], [%k.next, %for.k.body]
    %cmp.k = icmp slt i32 %k, 100
    condbr %cmp.k, %for.k.body, %for.j.latch

for.k.body:
    ; C[i][j]
    %c_idx = mul i32 %i, 100
    %c_idx2 = add i32 %c_idx, %j
    %c_gep = gep i32, ptr %C_ptr, i32 %c_idx2
    %c_val = load i32, ptr %c_gep
    
    ; A[i][k]
    %a_idx = mul i32 %i, 100
    %a_idx2 = add i32 %a_idx, %k
    %a_gep = gep i32, ptr %A_ptr, i32 %a_idx2
    %a_val = load i32, ptr %a_gep
    
    ; B[k][j]
    %b_idx = mul i32 %k, 100
    %b_idx2 = add i32 %b_idx, %j
    %b_gep = gep i32, ptr %B_ptr, i32 %b_idx2
    %b_val = load i32, ptr %b_gep
    
    %mul = mul i32 %a_val, %b_val
    %add = add i32 %c_val, %mul
    store i32 %add, ptr %c_gep
    
    %k.next = add i32 %k, 1
    br label %for.k.header

for.j.latch:
    %j.next = add i32 %j, 1
    br label %for.j.header

for.i.latch:
    %i.next = add i32 %i, 1
    br label %for.i.header

exit:
    ret void
}
```

### 3.3 LIR（Low-level Machine IR）

LIR 对应 LLVM 的 MachineIR，包含目标相关的指令、虚拟/物理寄存器、栈帧信息。

#### 3.3.1 Machine 操作数

```cpp
// include/LIR/MachineOperand.h
namespace lir {

enum class MachOperandKind {
    Register,       // 虚拟或物理寄存器
    Immediate,      // 立即数
    FPImmediate,    // 浮点立即数
    FrameIndex,     // 栈帧槽位索引
    GlobalAddress,  // 全局变量地址
    BasicBlock,     // 基本块引用(跳转目标)
    MemOperand,     // 内存操作数 [base + offset]
    CondCode,       // 条件码(AArch64 条件)
    ShiftType       // 移位类型 (LSL, LSR, ASR, ROR)
};

// 寄存器编号: 物理寄存器用枚举, 虚拟寄存器用负数或高位标记
using Register = uint32_t;
constexpr uint32_t VirtRegFlag = 0x80000000;

inline bool isVirtualRegister(Register r) { return r & VirtRegFlag; }
inline bool isPhysicalRegister(Register r) { return !isVirtualRegister(r); }

class MachineOperand {
    MachOperandKind kind;
    union {
        Register reg;
        int64_t imm;
        double fpImm;
        int frameIndex;
        MachineBasicBlock* mbb;
        // ...
    };
    
    // 寄存器修饰符
    bool isDef = false;      // 是定义(写)还是使用(读)
    bool isKill = false;     // 使用后 kill(最后一次使用)
    bool isDead = false;     // 定义后 dead(从未使用)
    bool isUndef = false;
    
    // 移位/扩展修饰符 (AArch64)
    enum ShiftExtend { None, LSL, LSR, ASR, SXTW, UXTW };
    ShiftExtend shiftExtend = None;
    unsigned shiftAmount = 0;
};
} // namespace lir
```

#### 3.3.2 AArch64 寄存器定义

```cpp
// include/Target/AArch64/AArch64RegisterInfo.h
namespace aarch64 {

// 通用寄存器 (64-bit: X0-X30, 32-bit: W0-W30)
enum GPR64 : uint32_t {
    X0 = 0, X1, X2, X3, X4, X5, X6, X7,     // 参数/返回值
    X8,                                        // 间接返回值地址
    X9, X10, X11, X12, X13, X14, X15,         // 临时(caller-saved)
    X16, X17,                                  // IP0, IP1 (intra-procedure call)
    X18,                                       // 平台保留
    X19, X20, X21, X22, X23, X24, X25, X26, X27, X28, // callee-saved
    X29,                                       // FP (frame pointer)
    X30,                                       // LR (link register)
    XZR,                                       // 零寄存器
    SP                                         // 栈指针
};

// 32-bit 子寄存器
enum GPR32 : uint32_t {
    W0 = 64, W1, W2, /* ... */ W30, WZR
};

// NEON/浮点寄存器 (128-bit: Q0-Q31, 64-bit: D0-D31, 32-bit: S0-S31)
enum FPR128 : uint32_t {
    Q0 = 128, Q1, /* ... */ Q31
};
enum FPR64 : uint32_t {
    D0 = 160, D1, /* ... */ D31
};
enum FPR32 : uint32_t {
    S0 = 192, S1, /* ... */ S31
};

// AAPCS64 调用约定
struct CallingConv {
    // 整数参数: X0-X7 (8个)
    static constexpr GPR64 IntArgRegs[] = {X0, X1, X2, X3, X4, X5, X6, X7};
    // 浮点参数: S0-S7 / D0-D7 (8个)
    static constexpr FPR32 FloatArgRegs[] = {S0, S1, S2, S3, S4, S5, S6, S7};
    // 返回值: X0 (整数), S0 (浮点)
    // Callee-saved: X19-X28, D8-D15
    static constexpr GPR64 CalleeSaved[] = {X19,X20,X21,X22,X23,X24,X25,X26,X27,X28};
    static constexpr FPR64 FPCalleeSaved[] = {D8,D9,D10,D11,D12,D13,D14,D15};
    // Caller-saved: X0-X18, X30, D0-D7, D16-D31
};

// 可分配的通用寄存器集合 (排除 SP, XZR, FP(可选), X16-X18)
struct AllocatableRegs {
    static constexpr GPR64 IntRegs[] = {
        X0, X1, X2, X3, X4, X5, X6, X7,
        X8, X9, X10, X11, X12, X13, X14, X15,
        X19, X20, X21, X22, X23, X24, X25, X26, X27, X28
    }; // 26 个可分配整数寄存器
    
    static constexpr FPR32 FloatRegs[] = {
        S0, S1, S2, S3, S4, S5, S6, S7,
        S8, S9, S10, S11, S12, S13, S14, S15,
        S16, S17, S18, S19, S20, S21, S22, S23,
        S24, S25, S26, S27, S28, S29, S30, S31
    }; // 32 个浮点寄存器
};
} // namespace aarch64
```

#### 3.3.3 Machine 指令

```cpp
// include/LIR/MachineInstr.h
namespace lir {

class MachineInstr {
    unsigned opcode;              // AArch64 指令操作码
    SmallVector<MachineOperand, 4> operands;
    MachineBasicBlock* parent;
    
    // 指令属性
    uint32_t flags = 0;
    enum Flag : uint32_t {
        MayLoad     = 1 << 0,
        MayStore    = 1 << 1,
        HasSideEffects = 1 << 2,
        IsTerminator = 1 << 3,
        IsBranch    = 1 << 4,
        IsCall      = 1 << 5,
        IsReturn    = 1 << 6,
        IsCompare   = 1 << 7,
        IsMoveImm   = 1 << 8,
        IsCommutable = 1 << 9,
        IsRematerializable = 1 << 10
    };
    
    // 调度信息
    unsigned latency = 1;          // 延迟(周期数)
    unsigned pipelineStage = 0;    // 流水线阶段
    
    // 内存访问信息(别名分析用)
    struct MemoryAccess {
        MachineOperand* baseReg;
        int64_t offset;
        unsigned size;
        bool isStore;
    };
    SmallVector<MemoryAccess, 1> memAccesses;
public:
    void addOperand(MachineOperand op);
    MachineOperand& getOperand(unsigned i);
    unsigned getNumOperands() const;
    
    bool mayLoad() const { return flags & MayLoad; }
    bool mayStore() const { return flags & MayStore; }
    bool isTerminator() const { return flags & IsTerminator; }
    
    // 定义/使用的寄存器
    SmallVector<Register, 4> defs() const;
    SmallVector<Register, 4> uses() const;
};

// AArch64 指令操作码
namespace AArch64 {
enum Opcode : unsigned {
    // 算术
    ADDWrr, ADDWri, ADDXrr, ADDXri,       // ADD (32/64, reg/imm)
    SUBWrr, SUBWri, SUBXrr, SUBXri,
    MULWrrr, MULXrrr,                      // MUL
    SDIVWrr, SDIVXrr,                      // SDIV
    MSUBWrrrr,                              // MSUB: Rd = Ra - Rn*Rm (用于取模)
    MADDWrrrr, MADDXrrrr,                  // MADD: Rd = Ra + Rn*Rm
    SMULLrrr,                               // SMULL: 32x32->64 有符号乘法
    
    ADDSWrr, ADDSWri, SUBSWrr, SUBSWri,   // 设置标志位版本
    
    // 移位
    LSLVWrr, LSRVWrr, ASRVWrr,
    LSLWri, LSRWri, ASRWri,                // 立即数移位(UBFM/SBFM 编码)
    
    // 逻辑
    ANDWrr, ANDWri, ORRWrr, ORRWri, EORWrr, EORWri,
    ANDXrr, ANDXri, ORRXrr, ORRXri,
    
    // 比较
    CMPWrr, CMPWri, CMPXrr, CMPXri,       // CMP = SUBS + discard result
    CMNWrr, CMNWri,                         // CMN = ADDS + discard result
    
    // 条件选择
    CSELWrrr, CSELXrrr,                    // CSEL: 条件选择
    CSINCWrrr,                              // CSINC: cond ? Rn : Rm+1
    CSETWr,                                 // CSET: cond ? 1 : 0
    
    // 数据移动
    MOVWri, MOVXri,                         // MOV 立即数(MOVZ/MOVN/MOVK)
    MOVZWri, MOVZXri,                       // MOVZ: 零扩展移动
    MOVKWri, MOVKXri,                       // MOVK: 保持其他位
    MOVWrr, MOVXrr,                         // 寄存器移动(ORR alias)
    ADRPXi,                                 // ADRP: 页对齐地址加载
    ADDXri_tagged,                          // ADD with page offset (用于地址)
    
    // 加载/存储
    LDRWui, LDRXui, LDRSui,               // LDR unsigned offset
    LDRWroX, LDRWroW,                      // LDR register offset
    LDRSWui,                                // LDRSW: 有符号扩展加载
    LDPWi, LDPXi,                          // LDP: 加载对
    STRWui, STRXui, STRSui,
    STPWi, STPXi,                          // STP: 存储对
    LDRWpre, LDRWpost,                     // Pre/Post indexed
    STRWpre, STRWpost,
    
    // 浮点算术
    FADDSrr, FSUBSrr, FMULSrr, FDIVSrr,
    FMADDSrrrr, FMSUBSrrrr,               // FMA
    FNEGSr, FABSSr, FSQRTSr,
    FCMPSrr, FCMPSri,                      // 浮点比较
    FCVTZSWSr,                              // 浮点转整数
    SCVTFSWr,                               // 整数转浮点
    FMOVSWr, FMOVWSr,                      // 浮点↔整数 位传送
    FMOVSi,                                 // 浮点立即数
    
    // NEON 向量指令
    ADDv4i32, SUBv4i32, MULv4i32,          // 4xi32 向量运算
    FADDv4f32, FSUBv4f32, FMULv4f32,
    FMLAv4f32,                              // 向量 FMA
    LD1_4S, ST1_4S,                         // 向量加载/存储
    DUPv4i32_lane,                          // 广播
    MOVIv4i32,                              // 向量立即数
    
    // 分支
    B, Bcc,                                 // 无条件/条件分支
    CBZ, CBNZ,                              // 比较并分支
    TBZ, TBNZ,                              // 测试位并分支
    BL,                                     // 函数调用(Branch and Link)
    BLR,                                    // 间接调用
    RET,                                    // 返回(BR X30)
    
    // 栈操作
    SUBXri_SP,                              // 调整栈指针
    ADDXri_SP,
    
    // 伪指令(在发射前展开)
    PSEUDO_PHI,
    PSEUDO_RET,
    PSEUDO_CALL,
    PSEUDO_MOVaddr,                         // 全局地址加载(展开为 ADRP+ADD)
    PSEUDO_COPY,                            // 寄存器拷贝
    PSEUDO_SUBREG_TO_REG,
};
} // namespace AArch64
} // namespace lir
```

#### 3.3.4 Machine Function / BasicBlock

```cpp
// include/LIR/MachineFunction.h
namespace lir {

class MachineFunction {
    std::string name;
    std::list<std::unique_ptr<MachineBasicBlock>> blocks;
    MachineRegisterInfo* regInfo;   // 虚拟/物理寄存器信息
    MachineFrameInfo* frameInfo;    // 栈帧信息
    
    // 从 MIR 映射
    mir::MIRFunction* mirFunc;
    
public:
    MachineRegisterInfo& getRegInfo();
    MachineFrameInfo& getFrameInfo();
    MachineBasicBlock* createBlock();
    Register createVirtualRegister(RegisterClass rc);
};

class MachineRegisterInfo {
    // 虚拟寄存器 → 寄存器类
    DenseMap<Register, RegisterClass> virtRegClasses;
    // 虚拟寄存器 → 物理寄存器 (分配后)
    DenseMap<Register, Register> virtToPhys;
    // 每个虚拟寄存器的定义指令
    DenseMap<Register, MachineInstr*> virtRegDefs;
    // 每个虚拟寄存器的使用列表
    DenseMap<Register, SmallVector<MachineInstr*, 4>> virtRegUses;
    
    unsigned nextVirtReg = VirtRegFlag;
public:
    Register createVirtualRegister(RegisterClass rc);
    RegisterClass getRegClass(Register reg) const;
    void setPhysReg(Register virt, Register phys);
};

class MachineFrameInfo {
    struct StackObject {
        int64_t size;
        unsigned alignment;
        int64_t offset;  // 相对于 SP/FP 的偏移
        bool isSpillSlot;
        bool isCalleeSaved;
    };
    SmallVector<StackObject, 16> stackObjects;
    
    int64_t stackSize = 0;
    bool hasCalls = false;
    bool hasVarSizedObjects = false;
    SmallVector<Register, 8> calleeSavedRegs; // 需要保存的 callee-saved 寄存器
public:
    int createStackObject(int64_t size, unsigned align);
    int createSpillSlot(int64_t size, unsigned align);
    void setStackSize(int64_t size);
};
} // namespace lir
```

---

## 4. Pass 基础设施（New PassManager + CRTP）

### 4.1 核心设计

采用 LLVM New PassManager 架构，使用 CRTP（Curiously Recurring Template Pattern）实现零虚函数开销。

```cpp
// include/PassManager/Pass.h
namespace pass {

// ===== Pass 结果 =====
struct PreservedAnalyses {
    enum Status { None, All };
    Status status = None;
    SmallDenseSet<void*, 8> preservedIDs; // 保留的分析 ID 集合
    
    static PreservedAnalyses none() { return {None, {}}; }
    static PreservedAnalyses all() { return {All, {}}; }
    
    template<typename AnalysisT>
    void preserve() { preservedIDs.insert(AnalysisT::ID()); }
    
    template<typename AnalysisT>
    bool isPreserved() const {
        return status == All || preservedIDs.count(AnalysisT::ID());
    }
};

// ===== Pass 基类 (CRTP) =====
// 每个 Pass 通过继承 PassInfoMixin 获得类型 ID
template<typename DerivedT>
struct PassInfoMixin {
    static void* ID() {
        static char id;
        return &id;
    }
    StringRef name() const {
        return typeid(DerivedT).name(); // 或手动指定
    }
};

// ===== Analysis Pass 基类 =====
template<typename DerivedT, typename IRUnitT>
struct AnalysisInfoMixin {
    static void* ID() {
        static char id;
        return &id;
    }
    // DerivedT 必须实现:
    // using Result = ...;
    // Result run(IRUnitT& ir, AnalysisManager<IRUnitT>& am);
};
} // namespace pass
```

### 4.2 AnalysisManager

```cpp
// include/PassManager/AnalysisManager.h
namespace pass {

template<typename IRUnitT>
class AnalysisManager {
    // 分析结果缓存: AnalysisID → (IRUnit → Result)
    // 使用 type-erased 存储
    struct AnalysisConcept {
        virtual ~AnalysisConcept() = default;
        virtual void invalidate() = 0;
    };
    
    template<typename AnalysisT>
    struct AnalysisModel : AnalysisConcept {
        typename AnalysisT::Result result;
        bool valid = false;
        void invalidate() override { valid = false; }
    };
    
    DenseMap<void*, std::unique_ptr<AnalysisConcept>> results;
    
    // 分析 Pass 注册
    DenseMap<void*, std::function<std::unique_ptr<AnalysisConcept>(IRUnitT&)>> 
        analysisRunners;
    
public:
    // 注册分析 Pass
    template<typename AnalysisT>
    void registerAnalysis() {
        analysisRunners[AnalysisT::ID()] = [this](IRUnitT& ir) {
            auto model = std::make_unique<AnalysisModel<AnalysisT>>();
            AnalysisT analysis;
            model->result = analysis.run(ir, *this);
            model->valid = true;
            return model;
        };
    }
    
    // 获取分析结果(有缓存)
    template<typename AnalysisT>
    typename AnalysisT::Result& getResult(IRUnitT& ir) {
        void* id = AnalysisT::ID();
        auto it = results.find(id);
        if (it == results.end() || 
            !static_cast<AnalysisModel<AnalysisT>*>(it->second.get())->valid) {
            // 运行分析
            results[id] = analysisRunners[id](ir);
        }
        return static_cast<AnalysisModel<AnalysisT>*>(results[id].get())->result;
    }
    
    // 使失效
    void invalidate(const PreservedAnalyses& pa) {
        for (auto& [id, concept] : results) {
            // 如果分析不在 preserved 集合中, 使其失效
            if (pa.status != PreservedAnalyses::All) {
                if (!pa.preservedIDs.count(id)) {
                    concept->invalidate();
                }
            }
        }
    }
};
} // namespace pass
```

### 4.3 PassManager

```cpp
// include/PassManager/PassManager.h
namespace pass {

// 通用 PassManager 模板
template<typename IRUnitT>
class PassManager : public PassInfoMixin<PassManager<IRUnitT>> {
    // Type-erased pass 存储
    struct PassConcept {
        virtual ~PassConcept() = default;
        virtual PreservedAnalyses run(IRUnitT& ir, AnalysisManager<IRUnitT>& am) = 0;
        virtual StringRef name() const = 0;
    };
    
    template<typename PassT>
    struct PassModel : PassConcept {
        PassT pass;
        PassModel(PassT p) : pass(std::move(p)) {}
        
        PreservedAnalyses run(IRUnitT& ir, AnalysisManager<IRUnitT>& am) override {
            return pass.run(ir, am);
        }
        StringRef name() const override { return pass.name(); }
    };
    
    SmallVector<std::unique_ptr<PassConcept>, 32> passes;
    
public:
    // 添加 Pass
    template<typename PassT>
    void addPass(PassT pass) {
        passes.push_back(std::make_unique<PassModel<PassT>>(std::move(pass)));
    }
    
    // 运行所有 Pass
    PreservedAnalyses run(IRUnitT& ir, AnalysisManager<IRUnitT>& am) {
        PreservedAnalyses pa = PreservedAnalyses::all();
        
        for (auto& passPtr : passes) {
            // Pass instrumentation: 打印 pass 名称, 计时等
            DEBUG_LOG("Running pass: " << passPtr->name());
            auto start = std::chrono::high_resolution_clock::now();
            
            PreservedAnalyses passPA = passPtr->run(ir, am);
            
            auto end = std::chrono::high_resolution_clock::now();
            DEBUG_LOG("  Time: " << duration_cast<microseconds>(end-start).count() << "us");
            
            // 使失效的分析结果
            am.invalidate(passPA);
            
            // 合并 preserved 信息
            pa.intersect(passPA);
        }
        return pa;
    }
};

// ===== 特化的 PassManager 类型 =====

// Module 级别
using HIRModulePassManager = PassManager<hir::HIRModule>;
using MIRModulePassManager = PassManager<mir::MIRModule>;
using MachineModulePassManager = PassManager<lir::MachineModule>;

// Function 级别
using HIRFunctionPassManager = PassManager<hir::HIRFunction>;
using MIRFunctionPassManager = PassManager<mir::MIRFunction>;
using MachineFunctionPassManager = PassManager<lir::MachineFunction>;

// ===== FunctionPassManager 适配器(在 Module PM 中运行 Function PM) =====
template<typename ModuleT, typename FunctionT, typename FuncPMT>
class FunctionToModulePassAdaptor 
    : public PassInfoMixin<FunctionToModulePassAdaptor<ModuleT, FunctionT, FuncPMT>> {
    FuncPMT funcPM;
public:
    FunctionToModulePassAdaptor(FuncPMT pm) : funcPM(std::move(pm)) {}
    
    PreservedAnalyses run(ModuleT& module, AnalysisManager<ModuleT>& mam) {
        PreservedAnalyses pa = PreservedAnalyses::all();
        for (auto& func : module.functions()) {
            if (func.isDeclaration()) continue;
            auto& fam = mam.template getResult<FunctionAnalysisManagerProxy>(module);
            PreservedAnalyses funcPA = funcPM.run(func, fam);
            pa.intersect(funcPA);
        }
        return pa;
    }
};

// 辅助函数
template<typename FuncPMT>
auto createModuleToFunctionPassAdaptor(FuncPMT pm) {
    return FunctionToModulePassAdaptor<mir::MIRModule, mir::MIRFunction, FuncPMT>(
        std::move(pm));
}

// ===== LoopPassManager 适配器 =====
template<typename LoopPMT>
class FunctionToLoopPassAdaptor 
    : public PassInfoMixin<FunctionToLoopPassAdaptor<LoopPMT>> {
    LoopPMT loopPM;
public:
    PreservedAnalyses run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& fam) {
        auto& loopInfo = fam.getResult<LoopAnalysis>(func);
        PreservedAnalyses pa = PreservedAnalyses::all();
        
        // 后序遍历循环(内层先优化)
        for (auto* loop : loopInfo.getLoopsInPostOrder()) {
            PreservedAnalyses loopPA = loopPM.run(*loop, fam);
            pa.intersect(loopPA);
        }
        return pa;
    }
};
} // namespace pass
```

### 4.4 Pass 分类与接口

```cpp
// ===== Module Pass =====
// 运行在整个模块上,可以添加/删除函数
// 例: FunctionInline, GlobalDCE, GlobalOpt, IPConstantProp
struct MyModulePass : public PassInfoMixin<MyModulePass> {
    PreservedAnalyses run(mir::MIRModule& module, 
                          AnalysisManager<mir::MIRModule>& mam);
};

// ===== Function Pass =====
// 运行在单个函数上,不能修改其他函数
// 例: Mem2Reg, SCCP, GVN, DCE, LICM, SimplifyCFG
struct MyFunctionPass : public PassInfoMixin<MyFunctionPass> {
    PreservedAnalyses run(mir::MIRFunction& func,
                          AnalysisManager<mir::MIRFunction>& fam);
};

// ===== Loop Pass =====
// 运行在单个循环上
// 例: LoopUnroll, LICM, LoopRotate, IndVarSimplify
struct MyLoopPass : public PassInfoMixin<MyLoopPass> {
    PreservedAnalyses run(mir::Loop& loop,
                          AnalysisManager<mir::MIRFunction>& fam);
};

// ===== Machine Function Pass =====
// 运行在单个 Machine Function 上
// 例: RegAlloc, InstrScheduler, Peephole, MachineCSE
struct MyMachineFuncPass : public PassInfoMixin<MyMachineFuncPass> {
    PreservedAnalyses run(lir::MachineFunction& mf,
                          AnalysisManager<lir::MachineFunction>& mfam);
};

// ===== Immutable Pass (分析 Pass 的特例) =====
// 结果在编译期间不变
// 例: TargetInfo, DataLayout
template<typename DerivedT, typename IRUnitT>
struct ImmutableAnalysis : public AnalysisInfoMixin<DerivedT, IRUnitT> {
    // 一旦计算, 永不失效
    bool isInvalidated(const PreservedAnalyses&) const { return false; }
};

// ===== CallGraphSCC Pass =====
// 按 SCC 后序遍历调用图
struct MyCallGraphSCCPass : public PassInfoMixin<MyCallGraphSCCPass> {
    PreservedAnalyses run(CallGraphSCC& scc,
                          AnalysisManager<mir::MIRModule>& mam);
};

// ===== Region Pass =====
// 运行在程序区域上(用于多面体优化)
struct MyRegionPass : public PassInfoMixin<MyRegionPass> {
    PreservedAnalyses run(hir::HIRRegion& region,
                          AnalysisManager<hir::HIRFunction>& fam);
};
```

### 4.5 PassBuilder（流水线构建）

```cpp
// include/PassManager/PassBuilder.h
namespace pass {

class PassBuilder {
    // 目标信息
    const aarch64::AArch64Subtarget& subtarget;
    
    enum OptLevel { O0, O1 };
    
public:
    PassBuilder(const aarch64::AArch64Subtarget& st) : subtarget(st) {}
    
    // 构建 HIR 优化流水线
    HIRModulePassManager buildHIRPipeline(OptLevel level);
    
    // 构建 MIR 优化流水线
    MIRModulePassManager buildMIRPipeline(OptLevel level);
    
    // 构建后端流水线
    MachineModulePassManager buildBackendPipeline(OptLevel level);
    
    // 构建完整流水线
    void buildFullPipeline(OptLevel level);
    
    // 各阶段的子流水线构建
    MIRFunctionPassManager buildEarlyFunctionSimplification();
    MIRFunctionPassManager buildScalarOptPipeline();
    MIRFunctionPassManager buildLoopOptPipeline();
    MIRFunctionPassManager buildLateOptPipeline();
    MachineFunctionPassManager buildMachineOptPipeline();
};
} // namespace pass
```

---

## 5. 前端设计

### 5.1 Lexer

```cpp
// include/Frontend/Token.h
enum class TokenKind {
    // 关键字
    KW_int, KW_float, KW_void, KW_const, KW_if, KW_else, KW_while,
    KW_break, KW_continue, KW_return,
    
    // 字面量
    IntLiteral, FloatLiteral, StringLiteral,
    
    // 标识符
    Identifier,
    
    // 运算符
    Plus, Minus, Star, Slash, Percent,
    Less, LessEqual, Greater, GreaterEqual, Equal, NotEqual,
    Assign,
    And, Or, Not,
    
    // 分隔符
    LParen, RParen, LBracket, RBracket, LBrace, RBrace,
    Comma, Semicolon,
    
    // 特殊
    Eof, Error
};

struct Token {
    TokenKind kind;
    std::string_view text;
    int line, column;
    union {
        int32_t intVal;
        float floatVal;
    };
};
```

```cpp
// include/Frontend/Lexer.h
class Lexer {
    const char* current;
    const char* end;
    int line = 1, column = 1;
    
public:
    Lexer(std::string_view source);
    Token nextToken();
    Token peekToken();
    
private:
    void skipWhitespace();
    void skipLineComment();
    void skipBlockComment();
    Token lexNumber();      // 处理 0x, 0, 0b, 十进制, 浮点
    Token lexIdentifier();  // 识别关键字
};
```

### 5.2 AST

```cpp
// include/Frontend/AST.h
namespace ast {

// 所有 AST 节点的基类
class ASTNode {
public:
    enum NodeKind {
        // 声明
        NK_CompUnit, NK_FuncDef, NK_VarDecl, NK_ConstDecl, NK_ParamDecl,
        // 语句
        NK_Block, NK_IfStmt, NK_WhileStmt, NK_ReturnStmt, NK_AssignStmt,
        NK_ExprStmt, NK_BreakStmt, NK_ContinueStmt, NK_EmptyStmt,
        // 表达式
        NK_BinaryExpr, NK_UnaryExpr, NK_FuncCall, NK_LVal, NK_IntLiteral,
        NK_FloatLiteral, NK_ArrayInitList
    };
    NodeKind kind;
    int line, column; // 源码位置
};

// 编译单元
class CompUnit : public ASTNode {
public:
    SmallVector<std::unique_ptr<ASTNode>, 16> decls; // VarDecl / FuncDef
};

// 函数定义
class FuncDef : public ASTNode {
public:
    TokenKind retType; // KW_int, KW_float, KW_void
    std::string name;
    SmallVector<std::unique_ptr<ParamDecl>, 4> params;
    std::unique_ptr<Block> body;
};

// 变量声明
class VarDecl : public ASTNode {
public:
    bool isConst;
    TokenKind baseType; // KW_int, KW_float
    std::string name;
    SmallVector<std::unique_ptr<Expr>, 4> dimensions; // 数组维度
    std::unique_ptr<Expr> initVal; // 初始化表达式(或 ArrayInitList)
    bool isGlobal = false;
};

// 二元表达式
class BinaryExpr : public ASTNode {
public:
    enum Op { Add, Sub, Mul, Div, Mod, Lt, Le, Gt, Ge, Eq, Ne, And, Or };
    Op op;
    std::unique_ptr<Expr> lhs, rhs;
};

// 函数调用
class FuncCall : public ASTNode {
public:
    std::string funcName;
    SmallVector<std::unique_ptr<Expr>, 4> args;
};

// 左值(变量引用、数组访问)
class LVal : public ASTNode {
public:
    std::string name;
    SmallVector<std::unique_ptr<Expr>, 4> indices; // 数组下标
};
} // namespace ast
```

### 5.3 Parser（递归下降）

```cpp
// include/Frontend/Parser.h
class Parser {
    Lexer& lexer;
    Token current;
    Token peek;
    
    // 错误报告
    void error(const std::string& msg);
    Token expect(TokenKind kind);
    Token consume();
    
public:
    Parser(Lexer& lex);
    std::unique_ptr<ast::CompUnit> parseCompUnit();
    
private:
    // SySY 文法
    std::unique_ptr<ast::FuncDef> parseFuncDef();
    std::unique_ptr<ast::VarDecl> parseVarDecl(bool isConst);
    std::unique_ptr<ast::Block> parseBlock();
    std::unique_ptr<ast::Stmt> parseStmt();
    std::unique_ptr<ast::Stmt> parseIfStmt();
    std::unique_ptr<ast::Stmt> parseWhileStmt();
    std::unique_ptr<ast::Stmt> parseReturnStmt();
    
    // 表达式(优先级攀爬法)
    std::unique_ptr<ast::Expr> parseExpr();
    std::unique_ptr<ast::Expr> parseLOrExpr();
    std::unique_ptr<ast::Expr> parseLAndExpr();
    std::unique_ptr<ast::Expr> parseEqExpr();
    std::unique_ptr<ast::Expr> parseRelExpr();
    std::unique_ptr<ast::Expr> parseAddExpr();
    std::unique_ptr<ast::Expr> parseMulExpr();
    std::unique_ptr<ast::Expr> parseUnaryExpr();
    std::unique_ptr<ast::Expr> parsePrimaryExpr();
    
    // 初始化列表
    std::unique_ptr<ast::Expr> parseInitVal();
    std::unique_ptr<ast::ArrayInitList> parseArrayInitList();
};
```

### 5.4 语义分析（Sema）

```cpp
// include/Frontend/Sema.h
class Sema {
    // 符号表: 嵌套作用域
    struct Symbol {
        std::string name;
        enum Kind { Var, Const, Func, Param };
        Kind kind;
        TokenKind type; // int/float
        SmallVector<int, 4> dimensions; // 数组维度
        // 常量值(编译期求值)
        std::optional<int32_t> constIntVal;
        std::optional<float> constFloatVal;
        std::optional<std::vector<int32_t>> constArrayVals;
    };
    
    struct Scope {
        DenseMap<std::string, Symbol> symbols;
        Scope* parent;
    };
    
    SmallVector<std::unique_ptr<Scope>, 16> scopeStack;
    Scope* currentScope;
    
public:
    // 语义分析主入口
    void analyze(ast::CompUnit& cu);
    
private:
    void enterScope();
    void exitScope();
    Symbol* lookupSymbol(const std::string& name);
    void declareSymbol(const Symbol& sym);
    
    // 类型检查
    TokenKind checkExprType(ast::Expr& expr);
    void checkBinaryTypes(ast::BinaryExpr& expr);
    void checkFuncCallArgs(ast::FuncCall& call);
    
    // 常量折叠(编译期求值)
    std::optional<int32_t> evalConstInt(ast::Expr& expr);
    std::optional<float> evalConstFloat(ast::Expr& expr);
    
    // 数组初始化展平
    void flattenArrayInit(ast::ArrayInitList& initList, 
                          ArrayRef<int> dims, int depth,
                          std::vector<int32_t>& result);
};
```

### 5.5 AST → HIR Lowering

```cpp
// src/Frontend/ASTToHIR.cpp
class ASTToHIRLowering : public ast::ASTVisitor {
    hir::HIRModule* module;
    hir::HIRBuilder builder;
    
    // 将 while 循环识别为仿射 for 循环
    struct LoopInfo {
        std::string indVarName;
        int64_t lowerBound;
        int64_t upperBound;
        int64_t step;
        bool isAffine;
    };
    
    // 尝试将 while 循环提升为 affine.for
    std::optional<LoopInfo> recognizeAffineLoop(ast::WhileStmt& whileStmt);
    
public:
    ASTToHIRLowering(hir::HIRModule* mod) : module(mod), builder(mod) {}
    
    void lower(ast::CompUnit& cu);
    
    // Visitor 方法
    void visit(ast::FuncDef& func) override;
    void visit(ast::VarDecl& decl) override;
    void visit(ast::Block& block) override;
    void visit(ast::IfStmt& stmt) override;
    void visit(ast::WhileStmt& stmt) override; // while → affine.for 或 scf.while
    void visit(ast::ReturnStmt& stmt) override;
    void visit(ast::AssignStmt& stmt) override;
    
    hir::HIRValue* visitExpr(ast::BinaryExpr& expr);
    hir::HIRValue* visitExpr(ast::UnaryExpr& expr);
    hir::HIRValue* visitExpr(ast::FuncCall& call);
    hir::HIRValue* visitExpr(ast::LVal& lval);
    hir::HIRValue* visitExpr(ast::IntLiteral& lit);
    hir::HIRValue* visitExpr(ast::FloatLiteral& lit);
    
private:
    // while 循环 → affine.for 的模式识别算法:
    // 1. 检查 while 条件是否为 indvar < upper_bound (线性比较)
    // 2. 检查循环体最后是否有 indvar = indvar + step (线性更新)
    // 3. 检查循环前是否有 indvar = lower_bound (初始化)
    // 4. 所有数组访问的下标是否是归纳变量的仿射函数
    // 满足则生成 affine.for, 否则生成普通 CFG
    
    bool isAffineAccess(ast::LVal& lval, const LoopInfo& loopInfo);
};
```

---

## 6. 分析 Pass 详细设计

### 6.1 支配树分析（DominatorTree）

```cpp
// include/Analysis/DominatorTree.h
// 使用 Lengauer-Tarjan 算法, 复杂度 O(n * α(n))

template<typename BlockT>
class DominatorTree : public AnalysisInfoMixin<DominatorTree<BlockT>, 
                                                typename BlockT::ParentType> {
public:
    struct DomTreeNode {
        BlockT* block;
        DomTreeNode* idom;          // 直接支配者
        SmallVector<DomTreeNode*, 4> children; // 支配树子节点
        unsigned dfnum;              // DFS 编号
        unsigned level;              // 在支配树中的深度
    };
    
    using Result = DominatorTree;
    
    // 运行分析
    Result run(typename BlockT::ParentType& func, 
               AnalysisManager<typename BlockT::ParentType>& am);
    
    // 查询接口
    bool dominates(BlockT* a, BlockT* b) const;    // a 是否支配 b
    bool properlyDominates(BlockT* a, BlockT* b) const;
    BlockT* getIDom(BlockT* bb) const;              // 直接支配者
    DomTreeNode* getNode(BlockT* bb) const;
    BlockT* findNearestCommonDominator(BlockT* a, BlockT* b) const;
    
    // 遍历
    using df_iterator = /* DFS 迭代器 */;
    iterator_range<df_iterator> dfs_begin() const;
    
private:
    DenseMap<BlockT*, std::unique_ptr<DomTreeNode>> nodes;
    DomTreeNode* root;
    
    // Lengauer-Tarjan 核心
    void computeDFS();
    void computeSemiDoms();
    void computeIDoms();
    
    // 辅助
    SmallVector<BlockT*, 64> vertex;  // DFS 序号 → Block
    DenseMap<BlockT*, unsigned> dfnumMap;
    DenseMap<BlockT*, BlockT*> sdom;  // 半支配者
    DenseMap<BlockT*, BlockT*> parent; // DFS 树父节点
    
    // 带路径压缩的 UNION-FIND
    DenseMap<BlockT*, BlockT*> ancestor;
    DenseMap<BlockT*, BlockT*> best;
    BlockT* eval(BlockT* v);
    void link(BlockT* v, BlockT* w);
};

// 具体实例化
using MIRDomTree = DominatorTree<mir::MIRBasicBlock>;
using MachineDomTree = DominatorTree<lir::MachineBasicBlock>;
```

**算法步骤：**

1. 从入口块开始 DFS，得到 DFS 编号和父节点。
2. 按 DFS 逆序计算半支配者(semidominator)：`sdom(w) = min { dfnum(v) | v →+ w 且经过的中间节点 DFS 编号都 > dfnum(w) }`。
3. 由半支配者推导直接支配者(idom)。
4. 构建支配树。

### 6.2 逆支配树（PostDominatorTree）

```cpp
// include/Analysis/PostDominatorTree.h
// 在反转 CFG 上运行支配树算法

class PostDominatorTree : public AnalysisInfoMixin<PostDominatorTree, mir::MIRFunction> {
public:
    using Result = PostDominatorTree;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    bool postDominates(mir::MIRBasicBlock* a, mir::MIRBasicBlock* b) const;
    mir::MIRBasicBlock* getIPostDom(mir::MIRBasicBlock* bb) const;
    
private:
    // 实现: 反转 CFG (所有边方向取反), 以 exit 块为根运行 Lengauer-Tarjan
    DominatorTree<mir::MIRBasicBlock> reverseDomTree;
};
```

### 6.3 循环分析（LoopInfo）

```cpp
// include/Analysis/LoopInfo.h

class Loop {
    mir::MIRBasicBlock* header;           // 循环头
    mir::MIRBasicBlock* preheader;        // 循环前驱(唯一入口前驱)
    mir::MIRBasicBlock* latch;            // 回边源(跳回 header 的块)
    SmallVector<mir::MIRBasicBlock*, 16> blocks; // 循环体所有块
    SmallVector<mir::MIRBasicBlock*, 4> exitBlocks; // 出口块
    Loop* parentLoop;
    SmallVector<Loop*, 4> subLoops;       // 子循环
    unsigned depth;                        // 嵌套深度
    
    // 归纳变量信息(由 IndVarAnalysis 填充)
    struct InductionVariable {
        mir::MIRValue* phiNode;
        mir::MIRValue* startValue;
        mir::MIRValue* stepValue;
        mir::MIRInstruction* incrementInst;
    };
    std::optional<InductionVariable> canonicalIV;
    
    // Trip count
    std::optional<int64_t> staticTripCount;
    mir::MIRValue* dynamicTripCount; // 运行时表达式
    
public:
    bool contains(mir::MIRBasicBlock* bb) const;
    bool isInnermost() const { return subLoops.empty(); }
    unsigned getLoopDepth() const { return depth; }
    
    // 获取循环不变的值
    bool isLoopInvariant(mir::MIRValue* val) const;
};

class LoopInfo : public AnalysisInfoMixin<LoopInfo, mir::MIRFunction> {
public:
    using Result = LoopInfo;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    Loop* getLoopFor(mir::MIRBasicBlock* bb) const;
    unsigned getLoopDepth(mir::MIRBasicBlock* bb) const;
    
    // 所有顶层循环
    const SmallVector<Loop*, 4>& getTopLevelLoops() const;
    
    // 后序遍历(内层优先)
    SmallVector<Loop*, 16> getLoopsInPostOrder() const;
    
private:
    DenseMap<mir::MIRBasicBlock*, Loop*> bbToLoop;
    SmallVector<std::unique_ptr<Loop>, 8> allLoops;
    SmallVector<Loop*, 4> topLevelLoops;
    
    // 循环识别算法:
    // 1. 计算支配树
    // 2. 找所有回边(back edge): B→A 其中 A 支配 B
    // 3. 对每条回边, A 是循环头, 通过反向 BFS 收集循环体
    // 4. 构建循环嵌套关系
    void identifyLoops(mir::MIRFunction& func, const MIRDomTree& domTree);
};
```

### 6.4 别名分析（AliasAnalysis）

```cpp
// include/Analysis/AliasAnalysis.h

// 别名查询结果
enum class AliasResult {
    NoAlias,        // 绝对不别名
    MayAlias,       // 可能别名
    MustAlias,      // 一定别名
    PartialAlias    // 部分重叠
};

// 内存位置
struct MemoryLocation {
    mir::MIRValue* ptr;      // 基址
    int64_t offset;           // 偏移
    unsigned size;            // 访问大小(字节)
};

class AliasAnalysis : public AnalysisInfoMixin<AliasAnalysis, mir::MIRFunction> {
public:
    using Result = AliasAnalysis;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    AliasResult alias(const MemoryLocation& a, const MemoryLocation& b);
    
    // 指令级查询
    bool mayAlias(mir::MIRInstruction* a, mir::MIRInstruction* b);
    
private:
    // 基础别名分析(Basic Alias Analysis)
    AliasResult basicAlias(const MemoryLocation& a, const MemoryLocation& b);
    
    // 规则:
    // 1. 不同 alloca 不别名
    // 2. 全局变量与 alloca 不别名(SySY 中全局数组地址不等于局部变量)
    // 3. 不同全局变量不别名
    // 4. 已知不重叠的 GEP 范围不别名
    // 5. 函数参数间:
    //    - restrict 语义(SySY 中可假设数组参数不重叠)
    //    - noalias 属性
    
    // GEP 分析: 比较两个 GEP 的基址和偏移
    AliasResult aliasGEP(const MemoryLocation& a, const MemoryLocation& b);
    
    // 追踪指针来源(strip GEP, bitcast 等)
    mir::MIRValue* getUnderlyingObject(mir::MIRValue* ptr);
};

// GlobalsModRef 分析: 分析每个全局变量可能被哪些函数修改
class GlobalsModRef : public AnalysisInfoMixin<GlobalsModRef, mir::MIRModule> {
public:
    enum ModRefInfo { NoModRef, Ref, Mod, ModRef };
    
    using Result = GlobalsModRef;
    Result run(mir::MIRModule& module, AnalysisManager<mir::MIRModule>& am);
    
    ModRefInfo getModRefInfo(mir::MIRFunction* func, mir::MIRGlobalVariable* gv);
};
```

### 6.5 活跃变量分析（LiveVariables）

```cpp
// include/Analysis/LiveVariables.h
// 反向数据流分析

class LiveVariables : public AnalysisInfoMixin<LiveVariables, mir::MIRFunction> {
public:
    struct BlockLiveness {
        BitVector liveIn;      // 块入口处活跃的变量
        BitVector liveOut;     // 块出口处活跃的变量
        BitVector def;         // 块内定义的变量
        BitVector use;         // 块内使用(先于定义)的变量
    };
    
    using Result = LiveVariables;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    bool isLiveAt(mir::MIRValue* val, mir::MIRInstruction* point) const;
    const BlockLiveness& getBlockLiveness(mir::MIRBasicBlock* bb) const;
    
private:
    DenseMap<mir::MIRBasicBlock*, BlockLiveness> blockInfo;
    
    // 算法:
    // 1. 对每个块计算 def 和 use 集合
    // 2. 迭代求解:
    //    liveOut(B) = ∪ liveIn(S), S ∈ succ(B)
    //    liveIn(B) = use(B) ∪ (liveOut(B) - def(B))
    // 3. 重复直到不动点
    void solve(mir::MIRFunction& func);
};
```

### 6.6 到达定义分析（ReachingDefinitions）

```cpp
// include/Analysis/ReachingDefinitions.h
// 前向数据流分析

class ReachingDefinitions 
    : public AnalysisInfoMixin<ReachingDefinitions, mir::MIRFunction> {
public:
    struct BlockRD {
        BitVector reachIn;    // 到达块入口的定义集合
        BitVector reachOut;   // 到达块出口的定义集合
        BitVector gen;        // 块内新生成的定义
        BitVector kill;       // 块内杀死的定义
    };
    
    using Result = ReachingDefinitions;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    // 查询: 在某点能到达的所有定义
    BitVector getReachingDefs(mir::MIRInstruction* point);
    
private:
    DenseMap<mir::MIRBasicBlock*, BlockRD> blockInfo;
    // 每个定义对应的 bit 位
    DenseMap<mir::MIRInstruction*, unsigned> defToIndex;
    
    // 算法:
    // reachOut(B) = gen(B) ∪ (reachIn(B) - kill(B))
    // reachIn(B) = ∪ reachOut(P), P ∈ pred(B)
    void solve(mir::MIRFunction& func);
};
```

### 6.7 依赖分析（DependenceAnalysis）

```cpp
// include/Analysis/DependenceAnalysis.h
// 用于循环变换的合法性判断

enum class DependenceType {
    Flow,       // 真依赖 (RAW: Read After Write)
    Anti,       // 反依赖 (WAR: Write After Read)
    Output,     // 输出依赖 (WAW: Write After Write)
    Input       // 输入依赖 (RAR: Read After Read) - 不算真正的依赖
};

class Dependence {
public:
    DependenceType type;
    mir::MIRInstruction* src;
    mir::MIRInstruction* dst;
    
    // 距离向量(对每层循环)
    // 例: 对于 A[i][j] 和 A[i][j-1], 距离向量 = (0, 1)
    SmallVector<int64_t, 4> distanceVector;
    
    // 方向向量
    enum Direction { LT, EQ, GT, ANY };
    SmallVector<Direction, 4> directionVector;
    
    bool isLoopIndependent() const;
    bool isLoopCarried() const;
    unsigned getCarryingLoop() const; // 携带此依赖的最外层循环
};

class DependenceAnalysis 
    : public AnalysisInfoMixin<DependenceAnalysis, mir::MIRFunction> {
public:
    using Result = DependenceAnalysis;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    // 查询两条内存访问指令之间的依赖
    std::optional<Dependence> depends(mir::MIRInstruction* src, 
                                       mir::MIRInstruction* dst,
                                       const Loop& commonLoop);
    
private:
    // 依赖测试(按精度递增):
    
    // 1. GCD 测试: 检查仿射下标的 GCD 约束
    bool gcdTest(ArrayRef<int64_t> coeffs, int64_t constant);
    
    // 2. Banerjee 不等式测试: 检查距离界限
    bool banerjeeTest(ArrayRef<int64_t> a, ArrayRef<int64_t> b,
                      const Loop& loop);
    
    // 3. Omega 测试 / 精确测试(基于 Presburger 算术):
    //    判断整数线性约束系统是否有解
    bool omegaTest(ArrayRef<AffineConstraint> constraints);
    
    // 辅助: 分析 GEP 指令得到仿射下标表达式
    struct AffineSubscript {
        SmallVector<std::pair<mir::MIRValue*, int64_t>, 4> terms; // (归纳变量, 系数)
        int64_t constant;
    };
    std::optional<AffineSubscript> analyzeSubscript(mir::MIRValue* index, 
                                                      const Loop& loop);
};
```

### 6.8 标量演化（ScalarEvolution）

```cpp
// include/Analysis/ScalarEvolution.h
// 分析值在循环迭代中如何变化

// SCEV (Scalar Evolution) 表达式
class SCEV {
public:
    enum SCEVKind {
        Constant,       // 常量 c
        Unknown,        // 不可分析的值
        AddRec,         // {start, +, step}<loop> = 加法递推
        Add, Mul,       // 算术组合
        UDiv, SMax, UMax, SMin, UMin,
        ZeroExtend, SignExtend, Truncate
    };
    SCEVKind kind;
};

// 加法递推: {start, +, step}<loop>
// 表示在 loop 的第 i 次迭代, 值为 start + i * step
class SCEVAddRecExpr : public SCEV {
    const SCEV* start;
    const SCEV* step;
    const Loop* loop;
public:
    bool isAffine() const;       // step 是循环不变量
    bool isQuadratic() const;    // step 本身是加法递推
    
    const SCEV* evaluateAtIteration(const SCEV* it) const;
};

class ScalarEvolution 
    : public AnalysisInfoMixin<ScalarEvolution, mir::MIRFunction> {
public:
    using Result = ScalarEvolution;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    const SCEV* getSCEV(mir::MIRValue* val);
    const SCEV* getBackedgeTakenCount(const Loop& loop);
    std::optional<int64_t> getConstantTripCount(const Loop& loop);
    
    // 范围分析
    std::pair<int64_t, int64_t> getRange(const SCEV* scev); // [min, max]
    
private:
    DenseMap<mir::MIRValue*, const SCEV*> valueToSCEV;
    BumpAllocator scevAllocator;
    
    const SCEV* createAddRecExpr(const SCEV* start, const SCEV* step, 
                                  const Loop* loop);
    const SCEV* createConstant(int64_t val);
    const SCEV* createAdd(const SCEV* a, const SCEV* b);
    const SCEV* createMul(const SCEV* a, const SCEV* b);
    
    // 从 PHI 节点构建 AddRecExpr
    const SCEV* analyzePHI(mir::PhiInst* phi, const Loop& loop);
};
```

### 6.9 MemorySSA

```cpp
// include/Analysis/MemorySSA.h
// 给内存操作建立 SSA 形式的 def-use 关系

class MemorySSA : public AnalysisInfoMixin<MemorySSA, mir::MIRFunction> {
public:
    // 三种 Memory Access:
    // 1. MemoryDef: store 操作(定义新的内存版本)
    // 2. MemoryUse: load 操作(使用某个内存版本)
    // 3. MemoryPhi: 在合并点选择内存版本
    
    struct MemoryAccess {
        enum Kind { Def, Use, Phi };
        Kind kind;
        mir::MIRInstruction* inst; // 关联的指令(Phi 为 nullptr)
        mir::MIRBasicBlock* block;
        MemoryAccess* definingAccess; // 指向定义此内存版本的 MemoryDef/MemoryPhi
    };
    
    using Result = MemorySSA;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    MemoryAccess* getMemoryAccess(mir::MIRInstruction* inst);
    
    // 内存版本遍历: 查找某 load 所依赖的最近 store
    MemoryAccess* getWalkingClobber(MemoryAccess* use);
    
private:
    DenseMap<mir::MIRInstruction*, std::unique_ptr<MemoryAccess>> accessMap;
    DenseMap<mir::MIRBasicBlock*, std::unique_ptr<MemoryAccess>> phiMap;
    
    void buildMemorySSA(mir::MIRFunction& func, 
                         const MIRDomTree& domTree,
                         AliasAnalysis& aa);
};
```

### 6.10 调用图分析（CallGraph）

```cpp
// include/Analysis/CallGraph.h

class CallGraph : public AnalysisInfoMixin<CallGraph, mir::MIRModule> {
public:
    struct CallGraphNode {
        mir::MIRFunction* func;
        SmallVector<std::pair<mir::CallInst*, CallGraphNode*>, 4> callees;
        SmallVector<CallGraphNode*, 4> callers;
    };
    
    using Result = CallGraph;
    Result run(mir::MIRModule& module, AnalysisManager<mir::MIRModule>& am);
    
    CallGraphNode* getNode(mir::MIRFunction* func);
    
    // SCC 迭代器(用于按调用图后序处理)
    using scc_iterator = /* Tarjan SCC 迭代器 */;
    iterator_range<scc_iterator> scc_begin() const;
    
    // 是否为叶函数(不调用其他函数)
    bool isLeaf(mir::MIRFunction* func) const;
    
    // 递归检测
    bool isRecursive(mir::MIRFunction* func) const;
    
private:
    DenseMap<mir::MIRFunction*, std::unique_ptr<CallGraphNode>> nodes;
};
```

### 6.11 Block Frequency / Branch Probability

```cpp
// include/Analysis/BranchProbability.h
class BranchProbability 
    : public AnalysisInfoMixin<BranchProbability, mir::MIRFunction> {
public:
    using Result = BranchProbability;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    // 获取从 src 到 dst 的分支概率
    double getProbability(mir::MIRBasicBlock* src, mir::MIRBasicBlock* dst) const;
    
private:
    DenseMap<std::pair<mir::MIRBasicBlock*, mir::MIRBasicBlock*>, double> probs;
    
    // 启发式:
    // 1. 循环回边概率高(0.875)
    // 2. 循环出口概率低(0.125)
    // 3. 比较为 0 的分支(NULL check)概率低
    // 4. 其他均匀分配
    void computeHeuristics(mir::MIRFunction& func, const LoopInfo& loops);
};

// Block Frequency: 基于分支概率计算每个块的执行频率
class BlockFrequency 
    : public AnalysisInfoMixin<BlockFrequency, mir::MIRFunction> {
public:
    using Result = BlockFrequency;
    Result run(mir::MIRFunction& func, AnalysisManager<mir::MIRFunction>& am);
    
    double getFrequency(mir::MIRBasicBlock* bb) const;
    
private:
    DenseMap<mir::MIRBasicBlock*, double> frequencies;
    // 使用迭代概率传播计算频率
};
```

---

## 7. HIR 层优化 Pass

### 7.1 HIR 常量折叠与传播

```cpp
// include/Transforms/HIR/HIRConstantFold.h
struct HIRConstantFold : public PassInfoMixin<HIRConstantFold> {
    PreservedAnalyses run(hir::HIRFunction& func, 
                          AnalysisManager<hir::HIRFunction>& am) {
        bool changed = false;
        
        for (auto& bb : func.blocks()) {
            for (auto& inst : bb.instructions()) {
                // 如果所有操作数都是常量, 在编译期计算结果
                if (allOperandsConstant(inst)) {
                    if (auto* result = evaluateConstant(inst)) {
                        inst.replaceAllUsesWith(result);
                        inst.eraseFromParent();
                        changed = true;
                    }
                }
            }
        }
        
        return changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
    }
    
private:
    hir::HIRConstant* evaluateConstant(hir::HIRInstruction& inst) {
        switch (inst.getOpcode()) {
            case hir::HIROpcode::IAdd: {
                int32_t a = getConstIntVal(inst.getOperand(0));
                int32_t b = getConstIntVal(inst.getOperand(1));
                return hir::HIRConstant::getInt(a + b);
            }
            case hir::HIROpcode::IMul: {
                int32_t a = getConstIntVal(inst.getOperand(0));
                int32_t b = getConstIntVal(inst.getOperand(1));
                return hir::HIRConstant::getInt(a * b);
                // 注意: 乘法溢出按 C 标准为 UB, 但 SySY 可假设 i32 范围
            }
            case hir::HIROpcode::IDiv: {
                int32_t a = getConstIntVal(inst.getOperand(0));
                int32_t b = getConstIntVal(inst.getOperand(1));
                if (b == 0) return nullptr; // 除零不折叠
                return hir::HIRConstant::getInt(a / b);
            }
            // ... 类似处理其他运算
        }
    }
};
```

### 7.2 HIR 全局变量局部化（GlobalPromotion）

```cpp
// 如果一个全局变量只在一个函数中使用且非 volatile, 将其降级为局部变量
struct HIRGlobalPromotion : public PassInfoMixin<HIRGlobalPromotion> {
    PreservedAnalyses run(hir::HIRModule& module,
                          AnalysisManager<hir::HIRModule>& am) {
        for (auto& gv : module.globals()) {
            // 1. 收集使用此全局变量的所有函数
            SmallPtrSet<hir::HIRFunction*, 4> users;
            for (auto* user : gv.users()) {
                users.insert(user->getParentFunction());
            }
            
            // 2. 如果只有一个函数使用, 且是非常量数组, 考虑局部化
            if (users.size() == 1) {
                hir::HIRFunction* func = *users.begin();
                // 在函数入口创建 alloca, 替换所有 global_ref
                promoteToLocal(gv, func);
            }
        }
        return PreservedAnalyses::none();
    }
};
```

### 7.3 HIR 早期内联（EarlyInline）

```cpp
// 在 HIR 层进行简单的内联, 主要针对小函数和单次调用的函数
struct HIREarlyInline : public PassInfoMixin<HIREarlyInline> {
    // 内联阈值
    static constexpr unsigned SmallFuncThreshold = 30; // 指令数
    static constexpr unsigned SingleCalleeBonus = 100;
    
    PreservedAnalyses run(hir::HIRModule& module,
                          AnalysisManager<hir::HIRModule>& am) {
        bool changed = true;
        while (changed) {
            changed = false;
            for (auto& func : module.functions()) {
                for (auto& bb : func.blocks()) {
                    for (auto& inst : bb.instructions()) {
                        if (auto* call = dyn_cast<hir::CallInst>(&inst)) {
                            if (shouldInline(call)) {
                                inlineCallSite(call);
                                changed = true;
                            }
                        }
                    }
                }
            }
        }
        return PreservedAnalyses::none();
    }
    
private:
    bool shouldInline(hir::CallInst* call) {
        auto* callee = call->getCallee();
        if (callee->isDeclaration()) return false; // 库函数不内联
        if (isRecursive(callee)) return false;      // 递归不内联
        
        unsigned cost = estimateInlineCost(callee);
        unsigned threshold = SmallFuncThreshold;
        
        // 只被调用一次的函数, 内联总是有利的(消除调用开销)
        if (callee->hasOneUse()) threshold += SingleCalleeBonus;
        
        return cost <= threshold;
    }
    
    void inlineCallSite(hir::CallInst* call) {
        // 1. 克隆被调用函数的函数体
        // 2. 替换形参为实参
        // 3. 处理返回值
        // 4. 在调用点插入克隆的代码
        // 5. 删除 call 指令
    }
};
```

### 7.4 HIR 数组扁平化（ArrayFlatten）

```cpp
// 将多维数组访问降低为一维偏移计算
// 例: A[i][j] (100x100) → A[i*100 + j]
struct HIRArrayFlatten : public PassInfoMixin<HIRArrayFlatten> {
    PreservedAnalyses run(hir::HIRFunction& func,
                          AnalysisManager<hir::HIRFunction>& am) {
        for (auto& bb : func.blocks()) {
            for (auto& inst : bb.instructions()) {
                if (auto* arrayLoad = dyn_cast<hir::ArrayLoadInst>(&inst)) {
                    flattenArrayAccess(arrayLoad);
                }
                if (auto* arrayStore = dyn_cast<hir::ArrayStoreInst>(&inst)) {
                    flattenArrayAccess(arrayStore);
                }
            }
        }
        return PreservedAnalyses::none();
    }
    
private:
    // A[i][j] 的维度为 [D0][D1]
    // 偏移 = i * D1 + j
    // 一般: offset = sum(index_k * product(D_{k+1}...D_{n-1}))
    hir::HIRValue* computeLinearOffset(ArrayRef<hir::HIRValue*> indices,
                                        ArrayRef<int64_t> dimensions);
};
```

---

下面是按 `plan1.txt` 的写法继续完善的方案。原文已经确定三层 IR、PassManager、AArch64 后端、寄存器分配、调度、NEON、多线程运行时等仓库结构与设计方向，因此续写应从 **8.4 多面体代码生成** 继续，并围绕 CG-FPGA15EG 的 Cortex-A53、2 个隔离测评核心、Ubuntu 22.04、`gcc -march=armv8-a` 汇编链接约束展开。

---

## 8.4 多面体代码生成

多面体优化完成调度变换后，需要把调度树重新生成 HIR 层的 `AffineForInst` / `AffineLoadInst` / `AffineStoreInst`。这里不直接生成 MIR，是为了保留最后一轮 HIR 简化、数组访问合并、并行循环标记和向量化标记。

```cpp
// include/Transforms/Polyhedral/CodeGeneration.h
namespace poly {

class PolyhedralCodeGeneration
    : public pass::PassInfoMixin<PolyhedralCodeGeneration> {
public:
    pass::PreservedAnalyses run(hir::HIRFunction& func,
                                pass::AnalysisManager<hir::HIRFunction>& fam);

private:
    hir::AffineForInst* emitBand(const ScheduleBand& band,
                                 hir::HIRBuilder& builder);

    void emitStatement(const ScopStmt& stmt,
                       ArrayRef<hir::HIRValue*> loopIVs,
                       hir::HIRBuilder& builder);

    hir::HIRValue* remapAffineAccess(const ScopStmt::MemoryAccess& access,
                                     ArrayRef<hir::HIRValue*> loopIVs);
};

} // namespace poly
```

实现位置：

```cpp
// src/Transforms/Polyhedral/CodeGeneration.cpp
pass::PreservedAnalyses
PolyhedralCodeGeneration::run(hir::HIRFunction& func,
                              pass::AnalysisManager<hir::HIRFunction>& fam) {
    auto& scopInfo = fam.getResult<ScopInfoAnalysis>(func);
    bool changed = false;

    for (auto& scop : scopInfo.getScops()) {
        ScheduleTree optTree = scop.getOptimizedSchedule();

        hir::HIRBuilder builder(scop.getInsertionPoint());
        auto* newRoot = emitBand(optTree.getRootBand(), builder);

        scop.replaceOriginalRegionWith(newRoot);
        changed = true;
    }

    return changed ? pass::PreservedAnalyses::none()
                   : pass::PreservedAnalyses::all();
}
```

代码生成策略：

1. `ScheduleBand` 的每一维生成一层 `affine.for`。
2. 被标记为 `parallel` 的最外层 band 生成 `AffineParallelForInst`。
3. 被标记为 `vectorizable` 的最内层循环添加 `LoopVectorizeHint`。
4. 分块后的循环生成两级结构：外层 tile loop + 内层 point loop。
5. 对 A53，默认优先生成较小 tile，避免 L1D 32KB 缓存抖动。

---

## 9. MIR 层优化 Pass

MIR 是 SSA + CFG 形式，承担大部分标量优化、循环优化、过程间优化。`plan1.txt` 已经在仓库结构中规划了 `Transforms/Scalar`、`Transforms/Loop`、`Transforms/IPO` 三类 MIR pass，因此这里继续细化这些 pass 的执行逻辑。

### 9.1 Mem2Reg

```cpp
// include/Transforms/Scalar/Mem2Reg.h
struct Mem2Reg : public pass::PassInfoMixin<Mem2Reg> {
    pass::PreservedAnalyses run(mir::MIRFunction& func,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    bool isPromotableAlloca(mir::AllocaInst* alloca);
    void insertPhiNodes(mir::AllocaInst* alloca,
                        const analysis::DominatorTree& domTree);
    void renameVariables(mir::MIRFunction& func,
                         const analysis::DominatorTree& domTree);
};
```

实现位置：

```cpp
// src/Transforms/Scalar/Mem2Reg.cpp
bool Mem2Reg::isPromotableAlloca(mir::AllocaInst* AI) {
    for (auto* user : AI->users()) {
        if (!isa<mir::LoadInst>(user) && !isa<mir::StoreInst>(user))
            return false;
    }
    return true;
}
```

作用：

* 将局部标量变量从栈内存提升为 SSA 虚拟寄存器。
* 删除大量 `load/store`。
* 为 SCCP、GVN、LICM、InstCombine 提供更干净的 IR。

---

### 9.2 SCCP：稀疏条件常量传播

```cpp
// include/Transforms/Scalar/SCCP.h
struct SCCP : public pass::PassInfoMixin<SCCP> {
    pass::PreservedAnalyses run(mir::MIRFunction& func,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    enum class LatticeKind { Unknown, Constant, Overdefined };

    struct LatticeValue {
        LatticeKind kind;
        mir::MIRConstant* constant;
    };

    DenseMap<mir::MIRValue*, LatticeValue> valueState;
    SmallVector<mir::MIRBasicBlock*, 32> executableBlocks;

    void visitInstruction(mir::MIRInstruction* inst);
    void markExecutable(mir::MIRBasicBlock* bb);
};
```

实现位置：

```cpp
// src/Transforms/Scalar/SCCP.cpp
void SCCP::visitInstruction(mir::MIRInstruction* inst) {
    switch (inst->getOpcode()) {
    case mir::MIROpcode::Add:
    case mir::MIROpcode::Sub:
    case mir::MIROpcode::Mul:
        tryFoldBinary(inst);
        break;
    case mir::MIROpcode::CondBr:
        resolveConstantBranch(cast<mir::CondBrInst>(inst));
        break;
    default:
        markOverdefined(inst);
    }
}
```

作用：

* 删除恒假分支。
* 将循环边界、数组维度、常量表达式提前固化。
* 为 SimplifyCFG 和 DCE 创造机会。

---

### 9.3 GVN + CSE

```cpp
// include/Transforms/Scalar/GVN.h
struct GVN : public pass::PassInfoMixin<GVN> {
    pass::PreservedAnalyses run(mir::MIRFunction& func,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    struct Expression {
        mir::MIROpcode opcode;
        SmallVector<mir::MIRValue*, 4> operands;
        mir::MIRType type;
    };

    DenseMap<Expression, mir::MIRValue*> valueTable;

    bool processBlock(mir::MIRBasicBlock* bb,
                      const analysis::DominatorTree& domTree);
};
```

实现位置：

```cpp
// src/Transforms/Scalar/GVN.cpp
if (inst->hasNoSideEffects()) {
    Expression expr = buildExpression(inst);
    if (auto it = valueTable.find(expr); it != valueTable.end()) {
        inst->replaceAllUsesWith(it->second);
        inst->eraseFromParent();
        changed = true;
    } else {
        valueTable[expr] = inst;
    }
}
```

A53 相关收益：

* 合并重复地址计算，例如 `i * N + j`。
* 减少整数乘法和加法。
* 为后端生成 `add x, x, imm`、`ldr [base, offset]` 形式创造机会。

---

### 9.4 LICM

```cpp
// include/Transforms/Loop/LICM.h
struct LICM : public pass::PassInfoMixin<LICM> {
    pass::PreservedAnalyses run(mir::Loop& loop,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    bool isLoopInvariant(mir::MIRInstruction* inst, mir::Loop& loop);
    bool isSafeToHoist(mir::MIRInstruction* inst,
                       analysis::AliasAnalysis& aa);
};
```

实现位置：

```cpp
// src/Transforms/Loop/LICM.cpp
if (isLoopInvariant(inst, loop) && isSafeToHoist(inst, aa)) {
    inst->moveBefore(loop.getPreheader()->getTerminator());
    changed = true;
}
```

重点提升：

* 提升数组基址。
* 提升循环不变乘法。
* 提升函数调用中只读库函数结果。
* 减少 A53 内层循环指令数。

---

### 9.5 LoopStrengthReduce

```cpp
// include/Transforms/Loop/LoopStrengthReduce.h
struct LoopStrengthReduce : public pass::PassInfoMixin<LoopStrengthReduce> {
    pass::PreservedAnalyses run(mir::Loop& loop,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    bool rewriteAddressRecurrence(mir::GetElementPtrInst* gep,
                                  analysis::ScalarEvolution& scev);
};
```

实现位置：

```cpp
// src/Transforms/Loop/LoopStrengthReduce.cpp
// 将 A[i * N + j] 的重复乘法改成指针递增
// before: offset = i * N + j
// after : ptr = base + rowBase; ptr += 4
```

对 A53 的意义：

* 整数乘法延迟高于简单加法。
* 内层循环中将 `mul + add + lsl` 改为自增地址。
* 更容易选择 `ldr/str [xBase], #imm` 或 `[base, offset]`。

---

### 9.6 LoopUnroll

```cpp
// include/Transforms/Loop/LoopUnroll.h
struct LoopUnroll : public pass::PassInfoMixin<LoopUnroll> {
    pass::PreservedAnalyses run(mir::Loop& loop,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    unsigned chooseUnrollFactor(const mir::Loop& loop,
                                const aarch64::AArch64Subtarget& st);
};
```

实现位置：

```cpp
// src/Transforms/Loop/LoopUnroll.cpp
unsigned LoopUnroll::chooseUnrollFactor(const mir::Loop& loop,
                                        const AArch64Subtarget& st) {
    if (loop.getTripCount() && *loop.getTripCount() <= 8)
        return *loop.getTripCount();

    if (loop.hasVectorizeHint())
        return 4;

    return 2; // A53 默认小展开，避免 I-cache 压力
}
```

策略：

* 小循环完全展开。
* 向量化循环按 4 展开。
* 普通循环保守展开 2。
* 代码大小超过阈值时取消展开，保护 32KB L1I。

---

## 10. IR Lowering 设计

### 10.1 HIR → MIR

```cpp
// include/CodeGen/HIRToMIRLowering.h
class HIRToMIRLowering {
public:
    std::unique_ptr<mir::MIRModule> lower(hir::HIRModule& module);

private:
    mir::MIRValue* lowerValue(hir::HIRValue* value);
    void lowerAffineFor(hir::AffineForInst* forInst);
    void lowerAffineLoad(hir::AffineLoadInst* loadInst);
    void lowerAffineStore(hir::AffineStoreInst* storeInst);
};
```

实现位置：

```cpp
// src/CodeGen/HIRToMIRLowering.cpp
void HIRToMIRLowering::lowerAffineFor(hir::AffineForInst* forInst) {
    auto* preheader = builder.getCurrentBlock();
    auto* header = createBlock("for.header");
    auto* body = createBlock("for.body");
    auto* latch = createBlock("for.latch");
    auto* exit = createBlock("for.exit");

    builder.createBr(header);

    builder.setInsertPoint(header);
    auto* phi = builder.createPhi(mir::Type::getI32());
    auto* cmp = builder.createICmpSLT(phi, lowerExpr(forInst->getUpperBound()));
    builder.createCondBr(cmp, body, exit);

    // body ...
    // latch: iv.next = iv + step
}
```

降低原则：

* `AffineFor` 降为标准 CFG + Phi。
* `AffineLoad/Store` 降为 `GEP + Load/Store`。
* `AffineParallelFor` 降为 `ParallelFor` MIR 节点，后续再决定是否调用 pthread runtime。
* 向量化标记保留到 MIR loop metadata。

---

### 10.2 MIR → LIR 指令选择

```cpp
// include/Target/AArch64/AArch64ISelPattern.h
class AArch64ISelPattern {
public:
    void select(mir::MIRFunction& mf, lir::MachineFunction& out);

private:
    lir::Register selectAdd(mir::MIRInstruction* inst);
    lir::Register selectMulAdd(mir::MIRInstruction* inst);
    lir::Register selectLoad(mir::LoadInst* inst);
    void selectStore(mir::StoreInst* inst);
};
```

实现位置：

```cpp
// src/Target/AArch64/AArch64ISelPattern.cpp
Register AArch64ISelPattern::selectMulAdd(mir::MIRInstruction* inst) {
    // 匹配 add (mul a, b), c
    if (match(inst, m_Add(m_Mul(m_Value(a), m_Value(b)), m_Value(c)))) {
        return emit(AArch64::MADDWrrrr, a, b, c);
    }
    return selectGenericAdd(inst);
}
```

常用模式：

| MIR 模式             | AArch64 指令           |
| ------------------ | -------------------- |
| `add x, const`     | `ADDWri / ADDXri`    |
| `mul a, b`         | `MULWrrr`            |
| `add (mul a,b), c` | `MADDWrrrr`          |
| `a % b`            | `SDIV + MSUB`        |
| `icmp + br`        | `CMP + B.cond`       |
| `select`           | `CSEL / CSET`        |
| `gep + load`       | `LDR [base, offset]` |

---

## 11. 后端 LIR 设计与 Pass

### 11.1 栈帧布局

```cpp
// include/Target/AArch64/AArch64FrameLowering.h
class AArch64FrameLowering {
public:
    void emitPrologue(lir::MachineFunction& mf);
    void emitEpilogue(lir::MachineFunction& mf);
    void determineCalleeSaves(lir::MachineFunction& mf);
    void assignFrameObjectOffsets(lir::MachineFunction& mf);
};
```

实现位置：

```cpp
// src/Target/AArch64/AArch64FrameLowering.cpp
void AArch64FrameLowering::emitPrologue(MachineFunction& mf) {
    auto stackSize = alignTo(mf.getFrameInfo().getStackSize(), 16);

    if (stackSize != 0)
        emit(AArch64::SUBXri_SP, SP, SP, stackSize);

    saveCalleeSavedRegs(mf);
}
```

要求：

* 栈 16 字节对齐。
* 保存 X19-X28、D8-D15 中实际使用的 callee-saved 寄存器。
* 叶函数尽量省略 FP。
* 小栈帧使用立即数寻址。
* 大栈帧使用临时寄存器构造偏移。

---

### 11.2 PreRA 调度

```cpp
// include/CodeGen/Scheduling/PreRAScheduler.h
class PreRAScheduler
    : public pass::PassInfoMixin<PreRAScheduler> {
public:
    pass::PreservedAnalyses run(lir::MachineFunction& mf,
                                pass::AnalysisManager<lir::MachineFunction>& mfam);

private:
    void scheduleBlock(lir::MachineBasicBlock& mbb);
};
```

实现位置：

```cpp
// src/CodeGen/Scheduling/PreRAScheduler.cpp
void PreRAScheduler::scheduleBlock(MachineBasicBlock& mbb) {
    ScheduleDAG dag(mbb);
    dag.buildDependencies();

    CortexA53SchedStrategy strategy;
    strategy.schedule(dag);
}
```

A53 调度目标：

* 将 `ldr` 提前，隐藏 load-use 延迟。
* 避免连续分支。
* 将乘法、除法与独立整数运算交错。
* 向量 load/store 与 NEON ALU 指令交错。

---

### 11.3 PeepholeOptimizer

```cpp
// include/Transforms/Machine/PeepholeOptimizer.h
struct PeepholeOptimizer : public pass::PassInfoMixin<PeepholeOptimizer> {
    pass::PreservedAnalyses run(lir::MachineFunction& mf,
                                pass::AnalysisManager<lir::MachineFunction>& mfam);

private:
    bool foldMove(lir::MachineInstr* mi);
    bool foldCompareBranch(lir::MachineInstr* mi);
    bool foldAddressMode(lir::MachineInstr* mi);
};
```

实现位置：

```cpp
// src/Transforms/Machine/PeepholeOptimizer.cpp
bool PeepholeOptimizer::foldMove(MachineInstr* mi) {
    // mov w0, w0 -> 删除
    if (mi->getOpcode() == AArch64::MOVWrr &&
        mi->getOperand(0).getReg() == mi->getOperand(1).getReg()) {
        mi->eraseFromParent();
        return true;
    }
    return false;
}
```

常见规则：

```text
mov r, r                -> 删除
add r, x, #0            -> mov r, x
sub r, x, #0            -> mov r, x
cmp w, #0; b.eq label   -> cbz w, label
cmp w, #0; b.ne label   -> cbnz w, label
mul t, a, b; add r,t,c  -> madd r,a,b,c
sdiv q,a,b; msub r,q,b,a -> rem
```

---

## 12. 寄存器分配

### 12.1 默认策略：Greedy + LinearScan fallback

```cpp
// include/CodeGen/RegAlloc/RegAllocGreedy.h
class RegAllocGreedy
    : public pass::PassInfoMixin<RegAllocGreedy> {
public:
    pass::PreservedAnalyses run(lir::MachineFunction& mf,
                                pass::AnalysisManager<lir::MachineFunction>& mfam);

private:
    void buildLiveIntervals(lir::MachineFunction& mf);
    void allocatePriorityQueue();
    bool tryAssign(lir::LiveInterval& interval);
    void splitOrSpill(lir::LiveInterval& interval);
};
```

实现位置：

```cpp
// src/CodeGen/RegAlloc/RegAllocGreedy.cpp
bool RegAllocGreedy::tryAssign(LiveInterval& li) {
    auto rc = MRI.getRegClass(li.reg);
    for (auto phys : TRI.getAllocationOrder(rc)) {
        if (!interferes(li, phys)) {
            assign(li.reg, phys);
            return true;
        }
    }
    return false;
}
```

分配策略：

* 整数寄存器优先使用 caller-saved：X0-X15。
* 长生命周期变量优先使用 callee-saved：X19-X28。
* 浮点/NEON 使用 S/D/Q 寄存器族。
* 内层循环变量、数组基址、累加器优先固定在寄存器。
* spill slot 尽量复用，后续由 `StackSlotColoring` 合并。

---

## 13. 多线程优化方案

测评环境通过 `isolcpus=2,3` 隔离核心 2、3，目标程序运行在这两个核心上。因此多线程优化只使用 **2 个 worker**，不能盲目按 4 核并行。

```cpp
// include/Parallel/ParallelRuntime.h
namespace runtime {

struct ParallelConfig {
    int numWorkers = 2;
    int firstCpu = 2;
    int secondCpu = 3;
    bool pinThreads = true;
};

void sy_parallel_for(int begin,
                     int end,
                     int step,
                     void (*body)(int, void*),
                     void* ctx);

} // namespace runtime
```

实现位置：

```c
// runtime/parallel_rt.c
static void pin_to_cpu(int cpu) {
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    pthread_setaffinity_np(pthread_self(), sizeof(set), &set);
}
```

编译器侧生成：

```cpp
// src/Parallel/ParallelLoopEmit.cpp
void ParallelLoopEmit::emitParallelFor(mir::ParallelForInst* inst) {
    // 只对 trip count 足够大的循环并行化
    if (inst->getTripCountEstimate() < 4096)
        lowerToSerialLoop(inst);

    // 调用 runtime: sy_parallel_for(begin, end, step, body_fn, ctx)
}
```

并行化限制：

* 只并行无循环携带依赖的最外层 tile loop。
* 小循环不并行，避免 pthread 开销。
* 默认 worker 数固定为 2。
* 可通过环境变量关闭：`SYCC_DISABLE_PARALLEL=1`。
* 函数测试默认不开启自动并行，性能测试 `-O1` 才启用。

---

## 14. ARM Cortex-A53 特定优化

### 14.1 子目标描述

```cpp
// include/Target/AArch64/AArch64Subtarget.h
class AArch64Subtarget {
public:
    enum CPUKind { CortexA53 };

    unsigned getL1DCacheSize() const { return 32 * 1024; }
    unsigned getL1ICacheSize() const { return 32 * 1024; }
    unsigned getL2CacheSize() const { return 1024 * 1024; }
    unsigned getCacheLineSize() const { return 64; }

    bool hasNEON() const { return true; }
    bool hasFP32() const { return true; }
    bool hasFP64() const { return true; }

    unsigned getVectorWidthI32() const { return 4; }
    unsigned getVectorWidthF32() const { return 4; }
};
```

实现位置：

```cpp
// src/Target/AArch64/AArch64Subtarget.cpp
AArch64Subtarget::AArch64Subtarget()
    : cpu(CortexA53),
      l1dSize(32 * 1024),
      l1iSize(32 * 1024),
      l2Size(1024 * 1024),
      cacheLineSize(64),
      neon(true) {}
```

---

### 14.2 A53 分块策略

```cpp
// include/CodeGen/Vectorize/VectorCostModel.h
class VectorCostModel {
public:
    unsigned chooseTileSizeForMatMul(unsigned elemSize) const {
        // A tile + B tile + C tile <= 24KB，预留一部分 L1D
        // int/float 4B: 32x32x3x4 = 12KB
        return 32;
    }

    unsigned chooseUnrollFactor() const {
        return 4;
    }
};
```

实现位置：

```cpp
// src/CodeGen/Vectorize/VectorCostModel.cpp
```

建议：

* `int/float` 矩阵乘：`32x32` 一级 tile。
* 访问连续数组时优先向量化最内层。
* 避免过大展开导致 L1I miss。
* 小数组优先标量展开，不强制 NEON。

---

### 14.3 NEON 向量化

```cpp
// include/CodeGen/Vectorize/NEONVectorizer.h
class NEONVectorizer
    : public pass::PassInfoMixin<NEONVectorizer> {
public:
    pass::PreservedAnalyses run(mir::MIRFunction& func,
                                pass::AnalysisManager<mir::MIRFunction>& fam);

private:
    bool vectorizeLoop(mir::Loop& loop);
    bool isConsecutiveLoad(mir::LoadInst* load);
    bool isConsecutiveStore(mir::StoreInst* store);
};
```

实现位置：

```cpp
// src/CodeGen/Vectorize/NEONVectorizer.cpp
bool NEONVectorizer::vectorizeLoop(mir::Loop& loop) {
    if (!loop.hasVectorizeHint())
        return false;

    if (!memoryAccessesAreConsecutive(loop))
        return false;

    rewriteScalarOpsToVectorOps(loop, 4);
    generateScalarRemainderLoop(loop);
    return true;
}
```

支持模式：

```text
int   a[i] = b[i] + c[i]       -> ADDv4i32
int   a[i] = b[i] * c[i]       -> MULv4i32
float a[i] = b[i] + c[i]       -> FADDv4f32
float a[i] = b[i] * c[i] + d[i] -> FMLAv4f32
```

---

## 15. Pass Pipeline 完整执行顺序

### 15.1 `-O0` 功能测试流水线

```cpp
// src/PassManager/PassBuilder.cpp
void PassBuilder::buildO0Pipeline() {
    runFrontend();
    lowerASTToHIR();

    HIRPM.addPass(HIRConstantFold());
    HIRPM.addPass(HIRSimplify());

    lowerHIRToMIR();

    MIRPM.addPass(Mem2Reg());
    MIRPM.addPass(SimplifyCFG());
    MIRPM.addPass(DCE());

    lowerMIRToLIR();

    MachinePM.addPass(PhiElimination());
    MachinePM.addPass(RegAllocFast());
    MachinePM.addPass(AArch64FrameLoweringPass());
    MachinePM.addPass(AArch64AsmPrinterPass());
}
```

目标：

* 功能正确。
* 编译速度快。
* 不进行激进优化。
* 不自动并行化。

---

### 15.2 `-O1` 性能测试流水线

```cpp
// src/PassManager/PassBuilder.cpp
void PassBuilder::buildO1Pipeline() {
    runFrontend();
    lowerASTToHIR();

    // HIR
    HIRPM.addPass(HIRConstantFold());
    HIRPM.addPass(HIREarlyInline());
    HIRPM.addPass(HIRArrayFlatten());
    HIRPM.addPass(ScopDetection());
    HIRPM.addPass(ScheduleOptimizer());
    HIRPM.addPass(PolyhedralCodeGeneration());
    HIRPM.addPass(HIRSimplify());

    lowerHIRToMIR();

    // IPO
    MIRPM.addPass(FunctionAttrs());
    MIRPM.addPass(IPConstantProp());
    MIRPM.addPass(FunctionInline());
    MIRPM.addPass(GlobalOpt());
    MIRPM.addPass(GlobalDCE());

    // Scalar
    FPM.addPass(Mem2Reg());
    FPM.addPass(SROA());
    FPM.addPass(SCCP());
    FPM.addPass(InstCombine());
    FPM.addPass(SimplifyCFG());
    FPM.addPass(GVN());
    FPM.addPass(DCE());

    // Loop
    LPM.addPass(LoopSimplify());
    LPM.addPass(LCSSA());
    LPM.addPass(LICM());
    LPM.addPass(IndVarSimplify());
    LPM.addPass(LoopStrengthReduce());
    LPM.addPass(LoopRotate());
    LPM.addPass(LoopUnroll());

    // Vector + Parallel
    FPM.addPass(NEONVectorizer());
    FPM.addPass(ParallelLoopEmit());
    FPM.addPass(ADCE());

    lowerMIRToLIR();

    // Machine
    MFPM.addPass(MachineCSE());
    MFPM.addPass(MachineLICM());
    MFPM.addPass(PreRAScheduler());
    MFPM.addPass(RegAllocGreedy());
    MFPM.addPass(StackSlotColoring());
    MFPM.addPass(PostRAScheduler());
    MFPM.addPass(PeepholeOptimizer());
    MFPM.addPass(BranchRelaxation());
    MFPM.addPass(AArch64FrameLoweringPass());
    MFPM.addPass(AArch64AsmPrinterPass());
}
```

---

## 16. 性能工程与调优策略

### 16.1 编译器入口

```cpp
// src/main.cpp
int main(int argc, char** argv) {
    Driver driver;

    DriverOptions opts = DriverOptions::parse(argc, argv);
    // compiler testcase.sysy -S -o testcase.s
    // compiler testcase.sysy -S -o testcase.s -O1

    driver.setTarget("aarch64-linux-gnu");
    driver.setCPU("cortex-a53");
    driver.setOptLevel(opts.optLevel);

    return driver.compile(opts.inputFile, opts.outputFile);
}
```

输出要求：

```asm
    .arch armv8-a
    .text
    .global main
```

因为最终由测评端使用：

```bash
gcc -march=armv8-a testcase.s
```

所以编译器只输出标准 AArch64 GNU 汇编，不依赖私有链接脚本。

---

### 16.2 性能调优开关

```cpp
// include/Common/CompilerOptions.h
struct CompilerOptions {
    bool enablePolyhedral = true;
    bool enableVectorize = true;
    bool enableParallel = true;
    bool enableMachineScheduler = true;

    unsigned a53L1TileSize = 32;
    unsigned maxUnrollFactor = 4;
    unsigned parallelWorkerCount = 2;
};
```

实现位置：

```cpp
// src/Common/CompilerOptions.cpp
```

环境变量：

```text
SYCC_DISABLE_POLY=1
SYCC_DISABLE_VECTOR=1
SYCC_DISABLE_PARALLEL=1
SYCC_DUMP_HIR=1
SYCC_DUMP_MIR=1
SYCC_DUMP_LIR=1
```

---

### 16.3 Benchmark 调优流程

```text
1. 先确保 -O0 功能测试全部通过。
2. 打开 -O1，但只启用 HIR/MIR 标量优化。
3. 加入 LoopStrengthReduce 和 LICM。
4. 加入 NEONVectorizer。
5. 对矩阵/卷积类 benchmark 打开多面体分块。
6. 最后启用 2 核 parallel runtime。
7. 用 dump 对比每轮 IR 和汇编变化。
```

重点观察：

* 内层循环是否还有多余 `mul`。
* 是否生成 `madd`。
* 是否出现连续 `ldr` 后立即使用导致 load-use stall。
* 是否有过多 spill。
* 是否生成 `cbz/cbnz` 替代 `cmp + b.cond`。
* 向量循环是否有标量 remainder。
* 多线程是否只绑定 CPU 2 和 CPU 3。

---

## 最终方案定位

该方案不是简单“能生成 ARM 汇编”的编译器，而是面向指定 CG-FPGA15EG 测评环境的 SySY→AArch64 性能编译器：

* 前端保证 SySY 功能正确。
* HIR 保留 affine loop，用于多面体优化。
* MIR 做 SSA 标量优化、循环优化和 NEON 向量化。
* LIR 做 AArch64 指令选择、A53 调度、寄存器分配和 peephole。
* 多线程严格匹配 `isolcpus=2,3`，只使用 2 个测评核心。
* 输出标准 GNU AArch64 汇编，适配 `gcc -march=armv8-a` 汇编链接流程。
