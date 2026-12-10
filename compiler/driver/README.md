# driver/ — 编排

归 `08 §1`、`12 §7`、`13 §7`。可以依赖所有层，反向禁止。

| 文件 | 内容 |
|---|---|
| `flow.rkt` | **stage 表**：`(name requires provides run)`；`run-flow` 支持"跑到某层"或"从某层到某层" |
| `pipeline.rkt` / `main.rkt` | scheme profile 的流水线（01） |
| `rt-compile.rkt` | rt profile：单模块入口（`--emit` 前缀运行）+ `rt-compilation` |
| `program.rkt` | **整程序**：graph → 逐模块 parse/typecheck/signature → lower（pinned=符号名）→ collect → measure → elaborate（size provider）→ layout-bind link → emit；多文件入口 |
| `cli-rt.rkt` | rt 命令行（`--emit read/parse/typecheck/lower/emit`） |
| `cli.rkt` | scheme 命令行 |

阶段 3 已完成 stage 表与前缀运行；一条统一的 `compile` 等 `scheme` 有后端（阶段 6）。
