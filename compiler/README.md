# compiler（Racket 宿主交叉编译器）

## 当前基线

已从仓库历史 `d9b1c98` 的 `backa/compiler/` 恢复宏/scope 基线：

- `common/`：`sexp`、`syntax`、`scope`、`phase`、`module-path`、`protocol-path`、
  `module-spec`、`module-graph`、`diagnostic`、`error`、`topo`、`compiler-site`、`api`；
- `macro/`：scope/hygiene 宏展开、`syntax-rules`/`syntax-case`、phase store/求值、
  module-graph、`require`/`provide` 投影、宏接口/model/accessors；
- `lang/rt/reader*`、`lang/rt/syntax.rkt`：rt reader 基线（macro 测试依赖）；
- `tests/common/`、`tests/macro/`、`tests/run.rkt`：基线测试与 runner；
- `../lang-lib/`：默认语法模块基线。

基线保持原样跑通，尚未按新规范收敛：

- 模块类型将收敛为 `scheme` / `rt`；
- 补 scheme reader / scheme 核心 / rt 核心；
- ABI/runtime/后端按 `design/abi.md` 实现。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c macro
```
