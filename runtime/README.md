# runtime/ — 用 rt 写的运行时库

归 `06`/`07`、`T2`/`T3`。**阶段 5 v1 已落地**。

- 目录就是 rt 模块树：`runtime/rt/rt.rt` = `(module rt rt ...)`。
- 它和用户模块一样由 `compiler/` 编译，由 `driver/program.rkt` **自动链接**，总是排在拓扑序最前。
- 用户模块不能占用 path `rt`（会报冲突）。

| 符号 | 状态 |
|---|---|
| `rt.put-char` | ✔ 写 UART（参数是绝对地址，由 `_start` 从 image-map 传入） |
| `rt.exit` | ✔ 打印换行后自旋 |
| `rt.trap` | ✔ 自旋（`trap` 语义见 `04 §7.5`、`T1 B2`） |
| `rt.underflow` | ✔ 自旋（段下溢的真实路径见 `04 §6.4`、`T2 §5`） |
| `rt.init` / 段分配 / `alloc` / GC | ✘ 见 `T2`；现在 `_start` 直接写 `d.arena`/`d.heap` |

完全"运行时自己启动"还缺两条前置：vasm 的 `fixed-reg`（`07 §5`）与 `layout-bind`
（`11 §3.7`），所以 `_start`、首次建帧、arena/heap 仍是 `backend/emit.rkt` 的 boot glue。
