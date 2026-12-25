# scheme 编译器设计

> scheme 与 rt 语义独立，只在 raw ABI 接口产物层协作。
> scheme ABI 见 `design/scheme-abi.md`，GC/栈/延长运行时见 `design/scheme-gc.md`，
> 编译器见 `design/scheme-compiler.md`，后端见 `design/scheme-backend.md`，
> 运行时边界见 `design/scheme-srt.md`；rt 接口见 `design/rt-interface.md`。

## 已确认决策

1. **语言目标**：只做 **R7RS-small 变体**；不兼容 R6RS/Loko 前端或库。
2. **模块形式**：Racket 风格 `(module ... require provide)`；R7RS `define-library`
   和 R6RS `library` 暂不直接支持（以后可加适配层）；默认不引入 `#lang`。
3. **相位与宏**：phase 0/1；支持 `syntax-rules` 与 `syntax-case`；宏展开阶段
   先由宿主 Racket 求值；`meta-syntax` 仅保留命名，目标运行时不依赖宿主 Racket。
4. **初始标准库**：先 `(scheme base)` 与运行测试必需的 `write`/`read`/字符/列表库；
   `file/process/time/eval/load/repl` 后置。
5. **数值塔**：分阶段实现 fixnum + flonum + bignum，rational/complex 后置；
   先固定数值分派接口和对象类型，避免以后改 ABI。
6. **字符串**：按 R7RS 支持可变字符串操作（`string-set!` 等）；字面量/常量字符串
   使用 immutable 标记并禁止修改，具体对象布局随 ABI 修订定稿。
7. **延续控制**：Racket 风格定界延续（prompt/abort/composable continuation/
   `with-continuation-mark`/`dynamic-wind`），prompt tag 用 `eq?`，有 default prompt tag；
   R7RS `call/cc` 与 `call-with-values` 在其上实现。
8. **低层 continuation 原语**：`%capture-continuation`/`%resume-continuation` 仅作内部原语，
   不作为最终公开 API；正式 API 为 prompt/abort/call-cc 组合。
9. **栈快照策略**：**不共享**。捕获时把活动栈复制为不可变 `stack-snapshot`；
   每次 resume 从 snapshot 复制到全新活动段；活动段与 snapshot 禁止共享。
   escape continuation 用 fresh prompt + abort 优化。
10. **错误模型**：语言错误（类型/元数/`car` 非 pair/除零等）抛 Scheme condition/异常；
    堆损坏、非法 tag、arena 无法恢复的损坏保持确定 fatal。
11. **资源耗尽与段复用**：实现死段回收/复用（not bump-only forever）；
    整段 underflow/abort 产生的不再活跃段进入 arena free list，优先复用；
    耗尽时按明确路径 fatal/可恢复（语言级资源异常在后续收紧）。
12. **平台与 I/O**：QEMU `virt` 单 hart + UART 控制台 + `exit` trap；
    文件系统/网络/时钟/eval/repl 后置。
13. **ABI 冻结**：正式固定 24B scheme/srt frame header + rodata
    `code_desc`/`gc_info`/`live_mask`；不用 inline frame layout、
    `frame_layout`/class bitmap/code-map；`rt` 保持独立 16B raw ABI。
14. **GC 模型**：冻结单代 semispace Cheney GC + fully-spilled safepoint；
    分代/写屏障以后只改 runtime，不改 24B frame/live_mask 契约。
15. **FFI**：`scheme -> rt` wrapper 后置到 R7RS 核心与完整定界延续完成之后；
    保持单向边界，rt 不回调 scheme。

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

不共享：语义 IR、语言类型系统、对象/值 ABI、GC/continuation 语义、rt raw 类型系统。

## 1. 调用 rt：scheme 侧负责包装

scheme 编译器读取 rt 编译器产出的 `rt-interface`：

```text
rt-interface:
  module exports -> binding-id
  function -> link-label, raw params, ret class, frame-size, frame-align
  global -> link-label, raw type, section
  module -> init-label, dependencies
```

scheme 侧声明 FFI 绑定与转换策略。对每次 scheme→rt 调用生成 wrapper：

1. 求值 scheme 实参并转成 raw 值；
2. 按 rt 接口参数槽布局准备调用区，必要时准备 sret 输出缓冲；
3. 按 rt frame ABI 做栈检查/建帧或切换 rt 栈；
4. 跳到 rt `link-label`；
5. 读取 raw 返回值并转回 scheme 值；
6. 按 scheme 策略处理对象 pin/copy/释放。

rt 接口不含 `state-param / may-gc? / leaf`：

- rt 调用不触发 scheme GC；
- 需要长期存活的 scheme 对象由 scheme 侧在调用前复制到 rt 可访问稳定内存（例如 rt arena），
  或使用 scheme 侧 pin/不可搬策略；
- GC、根保存、continuation 捕获恢复完全由 scheme 负责；
- rt 不得回调 scheme，因此 scheme continuation 中不会混入 rt 帧。

## 2. 模块初始化与链接

- scheme 启动/链接层使用 `rt-interface` 的 `init-label` + `dependencies` 按 provider-first
  拓扑调用 rt 模块 init；
- rt init 是普通 raw 函数，不接收 scheme state；
- 链接器只解析 raw symbol/section/reloc/init 依赖，不理解 scheme 值转换；
- scheme 与 rt 独立构建时，scheme 编译器读取序列化的 `rt-interface` 文件；联合构建时由 driver
  传递同一结构体对象。

## 3. 设计入口

1. **值模型/ABI**：`design/scheme-abi.md`；
2. **对象布局/调用约定/帧 metadata/栈与快照/FFI**：`design/scheme-abi.md`；
3. **精确 GC 与运行时**：`design/scheme-gc.md`、`design/scheme-srt.md`；
4. **编译器流水线与控制/库实现**：`design/scheme-compiler.md`；
5. **后端结构**：`design/scheme-backend.md`；
6. **模块/宏协议**：`design/module-syntax.md`；
7. **完整定界延续**：`design/scheme-continuation.md`；
8. **异常与条件系统**：`design/scheme-exceptions.md`。

## 4. 路线

1. 前端/Core IR/LIR/后端基础与精简优化；
2. 语言核心与对象/字面量/可变捕获/尾调用；
3. 精确 GC、分段栈、continuation 快照与定界延续；
4. 基础数据类型（char/string/symbol/vector/bytevector/hash 等）；
5. 异常与条件系统（`design/scheme-exceptions.md`）；
6. 标准库/数值塔/端口与裸机平台抽象；
7. 消费 `rt-interface` 的 scheme→rt FFI wrapper。
