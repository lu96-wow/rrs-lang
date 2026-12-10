# driver/ — 编排

归 `08 §1`、`12 §7`、`13 §7`。可以依赖所有层，反向禁止。

| 文件 | 内容 |
|---|---|
| `flow.rkt` | **前端 stage 表**：`(name requires provides run)`；`run-flow` 支持"跑到某层"或"从某层到某层"；rt 停在 lower |
| `pipeline.rkt` / `main.rkt` | scheme profile 的流水线（01） |
| `rt-compile.rkt` | rt profile 入口（`--emit` 前缀运行）+ `rt-compilation`；完整 emit 走 `program.rkt` |
| `program.rkt` | **整程序**：graph → 逐模块 parse/typecheck/signature → lower → slot-regs → vasm → collect/measure → image-map/link → emit；多文件入口 |
| `cli-rt.rkt` | rt 命令行（`--emit read/parse/typecheck/lower/emit`） |
| `cli.rkt` | scheme 命令行 |

`rt` 的完整编译走 `program.rkt`；`flow.rkt` 的 rt stage 只到 `lower`，`--emit emit` 仍由
`compile-rt-source` / `compile-rt-until 'emit` 触发完整流程。`scheme` 的 stage 表只到 static
（后端待阶段 6）。
