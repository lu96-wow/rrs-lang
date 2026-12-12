# runtime/ — 用 rt 写的运行时库

归 `06`/`07`、`T2`/`T3`。当前实现是 runtime 固定源文件列表的一部分。

- 目录就是 rt 模块树：`runtime/rt/rt.rt` = `(module rt rt ...)`，
  `runtime/rt/mem.rt` = `(module rt.mem rt ...)`。
- 它们由 `compiler/driver/runtime-files.rkt` 的固定文件列表加入每次完整编译；和用户模块一样走 reader / expander / module graph / parse / typecheck / lower / backend 全流程。
- 固定列表包含 `mem.rt`、`rt.rt`、`alloc.rt`、`boot.asm`；runtime 不是预编译的内置库。
- 用户模块占用同名 path 会按普通重复 module path 报错。
- runtime 的代码始终在镜像里；使用其导出名仍需显式 `(require rt)` / `(require alloc)`。

| 符号 | 状态 |
|---|---|
| `rt.put-char` | ✔ 写 UART（参数是绝对地址，由 boot/调用者传入） |
| `rt.exit` | ✔ 打印换行后自旋（`never`） |
| `rt.underflow` | ✔ 自旋（`never`） |
| `rt.memcpy` / `rt.memset` | ✔ `runtime/rt/mem.rt`，用 `load b8`/`store b8` 循环 |
| `alloc` | ✔ `runtime/alloc/alloc.rt`，`asm` 读写 `ap`（s10）的 bump allocator |
| boot / 段分配 / GC | boot 已由 `runtime/rt/boot.asm` + 静态 `(d arena)`/`(d heap)` 接管；段分配 / GC 见 `T2` |
| `__init` / 模块级非字面量初值 | ✘ 当前模块初值只允许字面量 |
| `alloc` 的 `lim` 检查 / 慢路径 / GC | ✘ 当前只做 bump |

vasm 的 `fixed-reg` 与 `layout-bind` 已经可用；仍缺的是段分配 / GC 与
模块 `__init` 的提取。静态段头/首帧/arena/heap 由 `backend/sections.rkt` 生成，
boot asm 只负责装入固定寄存器。
