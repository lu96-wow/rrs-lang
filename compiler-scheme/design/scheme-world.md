# scheme 编译器设计

> 状态：设计基线；S0-S3 已落地；GC metadata v2 已实现。
> scheme 编译器与 rt 编译器语义独立，只在 raw ABI 接口产物层协作。
> rt 侧接口见 `design/rt-interface.md`；scheme ABI 见
> `design/scheme-abi.md`，rt raw ABI 见 `design/rt-abi.md`。

## 0. 定位

scheme 是独立的动态类型语言/编译器世界：

- 自己的 reader/macro/core forms/类型/值模型/对象布局/GC/continuation；
- 自己的编译流水线和 backend profile；
- 不要求 rt 编译器理解 scheme 语义，也不把 scheme 语义放进 rt 世界；
- 通过 scheme 侧 FFI/包装层调用 rt 导出的 raw 函数。

scheme 与 rt 可共享：

- 宿主侧通用基础设施：诊断、路径、scope/宏前端、构建驱动；
- 语言无关的机器层算法：汇编发射、relax、寄存器分配实现细节、链接/image；
- 公共平台 profile（RV64GC/QEMU virt）。

不共享：

- 语义 IR、语言类型系统、对象/值 ABI、GC/continuation 语义；
- rt 的 raw 类型系统与 scheme tagged value 模型。

## 1. 调用 rt：scheme 侧负责包装

scheme 编译器读取 rt 编译器产出的 `rt-interface`：

```text
rt-interface:
  module exports -> binding-id
  function -> link-label, raw params, ret class, frame-size, frame-align
  global -> link-label, raw type, section
  module -> init-label, dependencies
```

scheme 侧声明自己的 FFI 绑定与转换策略。对每次 scheme→rt 调用生成 wrapper：

1. 求值 scheme 实参并将 scheme 值转换为 raw 值；
2. 按 rt 接口参数槽布局准备调用区，必要时准备 sret 输出缓冲；
3. 按 rt frame ABI 做栈检查/建帧或切换 rt 栈；
4. 跳到 rt `link-label`；
5. 读取 raw 返回值并转换为 scheme 值；
6. 按 scheme 策略处理对象 pin/copy/释放。

rt 接口不含 `state-param / may-gc? / leaf`：

- rt 调用不触发 scheme GC；
- 需要长期存活的 scheme 对象由 scheme 侧在调用前复制到 rt 可访问的稳定
  内存（例如 rt arena），或使用 scheme 侧 pin/immovable 策略；
- GC、根保存、continuation 捕获恢复完全由 scheme 负责；
- rt 不得回调 scheme，因此 scheme continuation 中不会混入 rt 帧。

## 2. 模块初始化与链接

- scheme 启动/链接层使用 `rt-interface` 的 `init-label` + `dependencies`
  按 provider-first 拓扑调用 rt 模块 init；
- rt init 是普通 raw 函数，不接收 scheme state；
- 链接器只解析 raw symbol/section/reloc/init 依赖，不理解 scheme 值转换；
- scheme 与 rt 独立构建时，scheme 编译器读取序列化的 `rt-interface` 文件；
  联合构建时由 driver 传递同一结构体对象。

## 3. scheme 编译器自身设计项（待逐项定稿）

1. **值模型/ABI**：tagged word、immediate、对象头、type-desc；
2. **对象布局**：pair/string/symbol/vector/bytevector/closure/box/record；
3. **调用约定**：参数/返回值/closure 调用、尾调用、栈帧与 live-map；
4. **精确 GC**：semispace、根集合、safepoint、段扫描；
5. **完整定界延续**：prompt/abort/capture/resume/marks/winders；
6. **编译器流水线**：raw AST → typed/resolved AST → scheme Core IR → backend；
7. **标准库/prelude**：R7RS 子集、核心原语、模块协议；
8. **FFI/rt 集成**：消费 `rt-interface`、wrapper 生成、生命周期规则。

## 4. 已落地

- ABI 拆分：`design/scheme-abi.md` / `design/rt-abi.md`；代码侧
  `compiler/abi/scheme.rkt` / `compiler/abi/raw.rkt`（`layout.rkt` 聚合 facade）；
- scheme tagged value 编码 helper（fixnum/char/immediate/foreign pointer）与
  `lang/scheme/parse.rkt` 已改从 `abi/scheme.rkt` 导入；
- `tests/lang/scheme-abi-test.rkt` 覆盖 tagged value 编码、scheme 最小前端、
  closure/define/if/prim，以及独立于 rt 的确定性 AST 输出；
- scheme 独立 Core IR + 精简 RV64 后端垂直切片：
  `compiler/backend/scheme/{ir,lower,emit,compile}.rkt`；driver 提供
  `compile-scheme-source/forms/file`；
- 已打通：tagged fixnum/布尔/空表、pair/closure 分配、自由变量捕获、
  动态 closure 调用（code-desc 元数/帧大小检查）、词法/全局 `set!`、
  多模块 provider-first init、分段栈递归 overflow/underflow、ABI metadata
  （code-desc/frame-layout/type-desc）；
- S1.1 可变捕获：`backend/scheme/analysis.rkt` 计算 assigned/captured/boxed，
  lowering 为 assigned+captured 绑定插入显式 box（`sc-box-alloc/ref/set!`），
  `letrec`/命名 `let`/互递归/父子共享 mutation 已打通（QEMU 覆盖）；
- S1.2 真尾调用：lowering 标记尾位置应用为 `sc-tail-app`，emitter 按 ABI §8.3
  复用当前帧，staging 安全复制参数并处理尾部 overflow 新段 + underflow 返回链；
  1,000,000 次尾递归常数栈空间、不同 arity、重叠参数、尾部 overflow 均有
  QEMU 覆盖；
- S2 scheme LIR：`backend/scheme/{lir,lower-lir,analyzer,liveness,regalloc,assign,optimize}.rkt`
  与 located LIR emitter；含 spill/caller-save、safepoint site-info 表、call
  返回点/alloc slow-stub gc_info/live-mask；优化实现常量折叠/分支裁剪/
  死纯 def/同块传播/closure-alloc 去虚拟化；
- S3 精确 GC（v2 实现）：GC 由顶层 `runtime/srt/*.srt` 用 srt 语言实现并经
  srt 编译桥编译（`compiler-scheme/srt/` + scheme 24B 帧直调，srt 帧不参与
  GC 扫描）；
  `backend/scheme/{assign,emit}.rkt` 与 `abi/scheme.rkt`；semispace A/B +
  ctx/root 表、24B frame header 直接携带
  `return_gc_info`，每帧 O(1) 读取 `gc_info` 的 `live_mask`/`frame_layout`，
  Cheney copy、活动栈/跨段扫描、globals/constants/extra-roots/context 根、
  alloc slow path（24B helper frame + gc_info）；`current-scheme-semispace-bytes`
  支持小半空间压力测试；
- `tests/backend/scheme-slice-test.rkt` 覆盖 QEMU 垂直切片，
  `tests/backend/scheme-analysis-test.rkt` 覆盖分析与 Core lowering 单元行为，
  `tests/backend/scheme-lir-test.rkt` 覆盖 LIR/分配/优化/metadata 单元行为，
  `tests/backend/scheme-gc-test.rkt` 覆盖 GC host 元数据与小半空间 QEMU 压力。

详细后续设计见 `design/scheme-compiler.md`（编译器/LIR/控制/库/FFI）与
`design/scheme-gc.md`（精确 GC/live-map/栈扫描）。

## 5. 下一步（按 `design/scheme-compiler.md` 路线顺序）

运行时已迁移到 `runtime/srt/`（srt 源模块 + 共享机器后端 + scheme 24B 帧直调）；后续：

1. S1.3 可选语言字面量/对象扩展（string/symbol/vector/bytevector/record 等）；
2. 把对象/数值/hash 等 srt helper 继续按同一模式迁到 `runtime/srt/*.srt`；
3. S4 完整定界延续（prompt/abort/multi-shot/marks/winders）与冻结段 GC 协作；
4. S5 标准库与数值；
5. S6 接入 `rt-interface` 生成 scheme→rt FFI wrapper。
