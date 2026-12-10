# driver/ — 编排

归 `08 §1`、`12 §7`、`13 §7`。可以依赖所有层，反向禁止。

| 文件 | 内容 |
|---|---|
| `flow.rkt` | **stage 表**：`(name requires provides run)`；`run-flow` 支持"跑到某层"或"从某层到某层" |
| `pipeline.rkt` / `main.rkt` | scheme profile 的流水线（01） |
| `rt-compile.rkt` | rt profile 入口（`--emit` 前缀运行）+ `rt-compilation`；整程序走 `program.rkt` |
| `program.rkt` | **整程序**：graph → 逐模块 parse/typecheck/signature → lower → slot-regs → vasm → collect/measure → image-map/link → emit；多文件入口 |
| `cli-rt.rkt` | rt 命令行（`--emit read/parse/typecheck/lower/emit`） |
| `cli.rkt` | scheme 命令行 |

`rt` 已走完整条流水线；`scheme` 的 stage 表目前只到 static（后端待阶段 6）。
