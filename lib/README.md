# lib/ — 语言库（in-language）

- `boot0/`：`syntax-rules` 级引导（`01 §7`）
- `boot1/`：`syntax-case` 级引导
- `prelude/`：`scheme` 用户库（`define`/`let`/`cond`…）

现在这些由宿主 Racket 实现（`compiler/syntax/prelude.rkt`、`syntax-rules.rkt`、`syntax-case.rkt`）。
阶段 7（`14 §6`）把它们改成 in-language 源码，宿主实现退化为引导解释器。
