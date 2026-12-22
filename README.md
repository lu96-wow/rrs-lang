# lang

RISC-V 裸机 Scheme / rt 编译器与运行时。

## 设计规范

- `design/abi.md`：RV64 统一 ABI、值/对象布局、帧/段、精确 GC、完整定界延续、scheme↔rt 边界。
- `design/backend.md`：RV64 后端分层、MIR/帧元数据/分段栈/里程碑与缺口登记。
- `design/rt-world.md`：完整 rt 世界规范（类型/布局/内存/聚合 ABI/lambda-ptr/inline asm/runtime helper/boundary/里程碑）。
- `design/rt-reference-core.md`：从 `~/work/lang-backfloder` 提取的参考设计核心与兼容取舍（不搬代码）。
- `design/rt-frontend.md`：rt 前端/模块绑定身份/静态类型与 typed MIR 衔接约定。
- `design/module-syntax.md`：`scheme` / `rt` 模块语法、列表路径、Racket 风格 `require`/`provide`、命名 phase、宏/scope 边界。
- `design/macro-remediation.md`：宏前端对照 Racket 的能力补齐与正确性修复清单。

## 当前代码

- `compiler/`：Racket 宿主交叉编译器源码（struct/vector/hash 内部模型，s-exp 打印通过 `common/printable.rkt` 显式提供）。
  - `lang/scheme/`、`backend/rv64/scheme-*.rkt`：scheme 最小核心纵向切片（binding-resolved core、fixnum/pair、closure、global、多模块、bump 分配）；
  - `abi/`：统一 ABI 常量单一来源；
  - `common/`：printable、syntax/scope、路径、模块图、诊断；
  - `reader/`、`frontend/reader.rkt`：rt/scheme reader 与混合语言 selector；
  - `macro/`：宏展开、phase 求值、模块协议与展开；
  - `lang/rt/`（ast/parse/check/frontend）、`backend/rv64/`（mir/liveness/target/layout/codegen/image）、`driver.rkt`：rt 垂直切片（模块作用域唯一 binding id、typed MIR 运算、严格静态类型）；
  - `tests/`：测试 runner、ABI 常量测试、rt/scheme QEMU 垂直切片测试、宏与 scope 测试。
- `lang-lib/`：默认语法模块。
- `refs/`：本机参考资料（不入库）。

详见 `compiler/README.md`。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```
