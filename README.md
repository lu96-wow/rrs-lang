# lang

RISC-V 裸机 Scheme / rt 编译器与运行时。

## 设计规范

- `design/abi.md`：RV64 统一 ABI、值/对象布局、帧/段、精确 GC、完整定界延续、scheme↔rt 边界。
- `design/module-syntax.md`：`scheme` / `rt` 模块语法、列表路径、Racket 风格 `require`/`provide`、命名 phase、宏/scope 边界。

## 当前代码

- `compiler/`：Racket 宿主交叉编译器源码。
  - `common/`、`macro/`、`lang/rt/reader*`、`lang/rt/syntax.rkt` 已从历史 backa 基线恢复；
  - `lang/scheme/reader*`、`frontend/reader.rkt` 已恢复独立 scheme reader 与多语言 selector；
  - `abi/`：统一 ABI 常量单一来源；
  - `lang/rt/frontend.rkt`、`backend/rv64/codegen.rkt`、`driver.rkt`：rt 第一版垂直切片；
  - `tests/`：基线测试、ABI 常量测试、rt 前端与 QEMU 垂直切片测试。
- `lang-lib/`：默认语法模块（同样从 backa 基线恢复）。
- `refs/`：本机参考资料（不入库）。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c macro
```
