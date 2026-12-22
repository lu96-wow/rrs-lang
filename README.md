# lang

RISC-V 裸机 Scheme / rt 编译器与运行时。

## 设计规范

- `design/abi.md`：RV64 统一 ABI、值/对象布局、帧/段、精确 GC、完整定界延续、scheme↔rt 边界。
- `design/backend.md`：RV64 ABI 后端基础设施、帧元数据/分段栈/里程碑与缺口登记（历史 MIR/scheme 后端已移除）。
- `design/rt-backend.md`：rt-only 精简后端设计（LIR → analyzer → liveness → regalloc → assign → emit）。
- `design/rt-world.md`：完整 rt 世界规范（类型/布局/内存/聚合 ABI/lambda-ptr/inline asm/runtime helper/boundary/里程碑）。
- `design/rt-reference-core.md`：从 `~/work/lang-backfloder` 提取的参考设计核心与兼容取舍（不搬代码）。
- `design/rt-frontend.md`：rt 前端/模块绑定身份/静态类型与 typed MIR 衔接约定。
- `design/module-syntax.md`：`scheme` / `rt` 模块语法、列表路径、Racket 风格 `require`/`provide`、命名 phase、宏/scope 边界。
- `design/macro-remediation.md`：宏前端对照 Racket 的能力补齐与正确性修复清单。

## 当前代码

- `compiler/`：Racket 宿主交叉编译器源码（struct/vector/hash 内部模型，s-exp 打印通过 `common/printable.rkt` 显式提供）。
  - `abi/`：统一 ABI 常量单一来源；
  - `common/`：printable、syntax/scope、路径、模块图、诊断；
  - `reader/`、`frontend/reader.rkt`：rt/scheme reader 与混合语言 selector；
  - `macro/`：宏展开、phase 求值、模块协议与展开；
  - `lang/rt/`：rt 前端（raw/typed AST、类型检查、模块绑定/协议）；`lang/scheme/` 仅保留语言/宏层最小前端（后端 scheme 实现已移除）；
  - `backend/rt/`：rt-only 后端（LIR/统一 analyzer/liveness/图着色 regalloc/assign/emit/optimize/asm-analysis）；
  - `backend/rv64/`：ABI 目标常量、帧/元数据/长跳转/asm 容器/镜像布局等底层设施；
  - `driver.rkt`：rt source/file → flat RV64 image 驱动；
  - `tests/`：测试 runner、ABI 常量测试、rt QEMU 垂直切片测试、rt 后端分析/优化/asm 单元测试、宏与 scope 测试。
- `lang-lib/`：默认语法模块。
- `refs/`：本机参考资料（不入库）。

详见 `compiler/README.md`。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```
