# runtime/ — 用 rt 写的运行时库

归 `06`/`07`、`T2`/`T3`。**阶段 5 v1 已落地**。

- 目录就是 rt 模块树：`runtime/rt/rt.rt` = `(module rt rt ...)`，
  `runtime/rt/mem.rt` = `(module rt.mem rt ...)`。
- 它们和用户模块一样由 `compiler/` 编译，由 `driver/program.rkt` **自动链接**。
- 用户模块不能占用 path `rt` / `rt.mem` / `alloc`（会报冲突）。
- 源码可见性仍是显式 `(require rt)`；`(require alloc)` 才把 `runtime/alloc/alloc.rt` 拉入镜像。

| 符号 | 状态 |
|---|---|
| `rt.put-char` | ✔ 写 UART（参数是绝对地址，由 `_start` 从 image-map 传入） |
| `rt.exit` | ✔ 打印换行后自旋（`never`） |
| `rt.trap` | ✔ 自旋（`never`，语言层已外置） |
| `rt.underflow` | ✔ 自旋（`never`） |
| `rt.memcpy` / `rt.memset` | ✔ `runtime/rt/mem.rt`，用 `load b8`/`store b8` 循环 |
| `alloc` | ✔ `runtime/alloc/alloc.rt`，`asm` 读写 `ap`（s10）的 bump allocator |
| `rt.init` / 段分配 / GC | ✘ 见 `T2`；现在 `_start` 直接写 `d.arena`/`d.heap` |
| `__init` / 模块级非字面量初值 | ✘ 当前模块初值只允许字面量 |
| `alloc` 的 `lim` 检查 / 慢路径 / GC | ✘ 当前只做 bump |

vasm 的 `fixed-reg` 与 `layout-bind` 已经可用；仍缺的是 `rt.init` / `boot.rt` /
模块 `__init` 的提取，所以 `_start`、首次建帧、arena/heap 仍是 `backend/emit.rkt`
的 boot glue。
