# lang

RISC-V 裸机 Scheme / rt 编译器与运行时。

## 设计规范

- `design/abi.md`：ABI 文档索引。
- `design/rt-abi.md`：rt 独立 raw ABI（寄存器/帧/分段栈/调用返回/符号链接）。
- `design/scheme-abi.md`：scheme ABI（tagged value/对象布局/GC/live-map/continuation/FFI 调用）。
- `design/backend.md`：RV64 后端基础设施、LIR/帧元数据/分段栈与当前状态缺口。
- `design/rt-backend.md`：rt-only 精简后端设计（LIR → analyzer → liveness → regalloc → assign → emit）。
- `design/rt-world.md`：rt 独立 raw 语言/运行时规范（类型/布局/内存/聚合 ABI/inline asm/runtime helper/里程碑）。
- `design/rt-interface.md`：rt 编译器对 scheme 编译器输出的 raw 接口产物（导出函数/全局、raw 调用 ABI、frame/init 元数据；无 scheme 转换/GC 语义）。
- `design/scheme-world.md`：scheme 独立编译器设计（scheme ABI/GC/continuation 与消费 rt-interface 的 FFI 包装）。
- `design/scheme-backend.md`：scheme 精简后端实现（S0-S3：box/尾调用、S2 LIR、S3 精确 GC v2 + scheme-runtime 自举 GC）与 Loko/Chez/chibi 参考取舍。
- `design/scheme-runtime.md`：scheme 世界内部低层方言 `scheme-runtime`（raw u64/显式内存/固定寄存器/raw globals/`scheme-runtime` 模块与编译器 profile；GC 运行时源码化与 emitter 机器 trampoline 边界）。
- `design/scheme-compiler.md`：scheme 后续编译器设计（S1 可变捕获/尾调用、S2 LIR/优化/分配、S3 精确 GC、S4 延续、S5 标准库、S6 FFI）。
- `design/scheme-gc.md`：scheme 精确 semispace GC 与 **GC metadata v2**（每帧 24B header 直接携带 gc_info 指针、O(1) 扫描、safepoint/live-mask/frame-layout、栈/段/全局扫描与 alloc slow path；已实现，附 v1→v2 迁移记录）。
- `design/rt-reference-core.md`：从 `~/work/lang-backfloder` 提取的参考设计核心与兼容取舍（不搬代码）。
- `design/rt-frontend.md`：rt 前端/模块绑定身份/静态类型与 typed MIR 衔接约定。
- `design/module-syntax.md`：`scheme` / `rt` 模块语法、列表路径、Racket 风格 `require`/`provide`、命名 phase、宏/scope 边界。
- `design/macro-remediation.md`：宏前端对照 Racket 的能力补齐与正确性修复清单。

## 当前代码

- `compiler/`：Racket 宿主交叉编译器源码（struct/vector/hash 内部模型，s-exp 打印通过 `common/printable.rkt` 显式提供）。
  - `abi/`：`raw.rkt`（rt raw ABI）、`scheme.rkt`（scheme ABI/编码）、`riscv64.rkt`（平台/寄存器）、`layout.rkt`（聚合 facade）；
  - `common/`：printable、syntax/scope、路径、模块图、诊断；
  - `reader/`、`frontend/reader.rkt`：rt/scheme reader 与混合语言 selector；
  - `macro/`：宏展开、phase 求值、模块协议与展开；
  - `lang/rt/`：rt 前端（raw/typed AST、类型检查、模块绑定/协议）与 `interface.rkt`（rt 编译器接口产物数据结构/构建）；`lang/scheme/` 独立 scheme 前端（AST/parse/frontend）与 `rt-import.rkt`；
  - `backend/rt/`：rt-only 后端（LIR/统一 analyzer/liveness/图着色 regalloc/assign/emit/optimize/asm-analysis）；
  - `backend/scheme/`：scheme 独立 Core IR/LIR/优化/分配/located RV64 emitter；GC 逻辑由 `lang/scheme-runtime/` + `lang-lib/scheme-runtime/*.sr`（scheme-runtime 低层方言）编译进镜像，emitter 只保留机器入口 trampoline（tagged 值/closure/box/尾调用/分段栈/semispace GC metadata v2）；
  - `backend/rv64/`：ABI 目标常量、帧/元数据/长跳转/asm 容器/镜像布局等底层设施；
  - `driver.rkt`：rt source/file → flat RV64 image + `rt-interface` 驱动；scheme source/file → flat RV64 image 驱动；
  - `tests/`：测试 runner、ABI 常量测试、rt/scheme QEMU 垂直切片与 GC 压力测试、rt 接口产物测试、rt/scheme 后端分析/优化/asm 单元测试、宏与 scope 测试。
- `lang-lib/`：默认语法模块与 `scheme-runtime/*.sr` 低层运行时源码。
- `refs/`：本机参考资料（不入库）。

详见 `compiler/README.md`。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```
