# typecheck/ — 类型检查引擎

`engine.rkt` 与语言无关，只接受 `types/` 的 type/check-core/ivar：

- `unify!` / `join`
- `fresh-int` / `default-ivars!`
- `expect-int!` / `expect-check!` / `expect-address!`
- `literal-fits?`

节点遍历与错误上下文留在 `lang/rt/typecheck.rkt`。检查 core 不写回 AST。
