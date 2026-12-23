# lang

RISC-V 裸机 rt 编译器与运行时。

## 设计规范

- `design/abi.md`：ABI 文档索引。
- `design/rt-abi.md`：rt 独立 raw ABI（寄存器/帧/分段栈/调用返回/符号链接）。
- `design/backend.md`：RV64 后端基础设施、LIR/帧元数据/分段栈与当前状态缺口。
- `design/rt-backend.md`：rt-only 精简后端设计（LIR → analyzer → liveness → regalloc → assign → emit）。
- `design/rt-world.md`：rt 独立 raw 语言/运行时规范（类型/布局/内存/聚合 ABI/inline asm/runtime helper/里程碑）。
- `design/rt-interface.md`：rt 编译器输出的 raw 接口产物（导出函数/全局、raw 调用 ABI、frame/init 元数据）。
- `design/rt-reference-core.md`：从 `~/work/lang-backfloder` 提取的参考设计核心与兼容取舍（不搬代码）。
- `design/rt-frontend.md`：rt 前端/模块绑定身份/静态类型与 typed LIR 衔接约定。
- `design/module-syntax.md`：rt 模块语法、列表路径、Racket 风格 `require`/`provide`、命名 phase、宏/scope 边界。
- `design/macro-remediation.md`：宏前端对照 Racket 的能力补齐与正确性修复清单。

## 当前代码

- `compiler/`：Racket 宿主交叉编译器源码（struct/vector/hash 内部模型，s-exp 打印通过 `common/printable.rkt` 显式提供）。
  - `abi/`：`raw.rkt`（rt raw ABI 与 raw metadata 常量）、`riscv64.rkt`（平台/寄存器）、`layout.rkt`（raw ABI facade）；
  - `common/`：printable、syntax/scope、路径、模块图、诊断；
  - `reader/`、`frontend/reader.rkt`：rt reader 与默认语法模块注入；
  - `macro/`：宏展开、phase 求值、模块协议与展开；
  - `lang/rt/`：rt 前端（raw/typed AST、类型检查、模块绑定/协议）与 `interface.rkt`（rt 编译器接口产物数据结构/构建）；
  - `backend/rt/`：rt-only 后端（LIR/统一 analyzer/liveness/图着色 regalloc/assign/emit/optimize/asm-analysis）；
  - `backend/rv64/`：ABI 目标常量、帧/元数据/长跳转/asm 容器/镜像布局等底层设施；
  - `driver.rkt`：rt source/file → flat RV64 image + `rt-interface` 驱动；
  - `tests/`：测试 runner、ABI 常量测试、rt QEMU 垂直切片测试、rt 接口产物测试、rt 后端分析/优化/asm 单元测试、宏与 scope 测试。
- `lang-lib/`：默认 rt 语法模块 `rt-default-syntax.rt`。

详见 `compiler/README.md`。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```
