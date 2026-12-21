# compiler（Racket 宿主交叉编译器）

## 当前基线

已从仓库历史 `d9b1c98` 的 `backa/compiler/` 恢复宏/scope 基线：

- `common/`：`sexp`、`syntax`、`scope`、`phase`、`module-path`、`protocol-path`、
  `module-spec`、`module-graph`、`diagnostic`、`error`、`topo`、`compiler-site`、`api`；
- `macro/`：scope/hygiene 宏展开、`syntax-rules`/`syntax-case`、phase store/求值、
  module-graph、`require`/`provide` 投影、宏接口/model/accessors；
- `lang/rt/reader*`、`lang/rt/syntax.rkt`：独立 rt reader 基线；
- `lang/scheme/reader*`、`frontend/reader.rkt`：独立 scheme reader 与混合前端 selector 基线
  （模块类型 `scheme` / `rt`，列表路径，按语言注入默认语法模块）；
- `abi/`：统一 ABI 单一来源常量（RV64 寄存器/扩展 profile、值/对象/帧/段布局）；
- `lang/rt/frontend.rkt`：rt 前端第一版子集（macro-module → printable `rt-program` AST）；
- `backend/rv64/codegen.rkt`：RV64 后端第一版（按统一 ABI 生成 flat image）；
- `driver.rkt`：rt source → reader → macro → frontend → RV64 image 驱动；
- `tests/`：基线测试、ABI 常量测试、rt 前端与 QEMU 垂直切片测试；
- `../lang-lib/`：默认语法模块基线。

已完成：

- 宏/scope、rt/scheme 独立 reader、module selector 基线跑通；
- `scheme` / `rt` 模块 header 与列表路径由独立 reader 规范化；
- ABI 常量表与测试建立（`compiler/abi/`）；
- rt 第一版垂直切片跑通 QEMU virt：
  - `(module (app) rt ...)` → reader → macro（含默认 `cond` 宏）→ rt AST → RV64 flat image；
  - let/算术、直接函数调用、if/比较、默认语法模块宏；
  - 2 字帧头、caller 建帧、参数槽、`SFP[0]` 返回跳转、段头/栈限制检查；
  - QEMU 通过 SiFive finisher 校验返回值（如 42/7/5/255）。

尚未完成（按 `design/`）：

- rt 完整表面/类型/声明/聚合/lambda-ptr/asm 与多模块 require/provide；
- scheme 核心 forms/parse/lower/运行时对象/完整定界延续/精确 GC；
- 分段栈溢出分配、完整 continuation 帧切片、scheme↔rt boundary；
- 后端 TCO、完整指令/ABI 扩展测试、runtime 与 R7RS 库。

外部依赖：`refs/racket-s-compiler`（本地参考 checkout，用于 RV64 汇编/布局/编码）。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c macro
```
