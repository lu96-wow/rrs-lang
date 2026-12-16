# runtime/ — 用 rt 写的运行时库

归 `06`/`07`、`T2`/`T3`。当前实现是 runtime 固定源文件列表的一部分。

- 目录就是 rt 模块树：`runtime/rt/rt.rt` = `(module rt rt ...)`，
  `runtime/rt/mem.rt` = `(module rt.mem rt ...)`。
- 它们由 `compiler/driver/runtime-files.rkt` 的固定文件列表加入每次完整编译；和用户模块一样走 reader / expander / module graph / parse / typecheck / lower / backend 全流程。
- 固定列表包含 `mem.rt`、`object.rt`、`rt.rt`、`alloc.rt`、`boot.asm`；runtime 不是预编译的内置库。
- 用户模块占用同名 path 会按普通重复 module path 报错。
- runtime 的代码始终在镜像里；使用其导出名仍需显式 `(require rt)` / `(require alloc)`。

| 符号 | 状态 |
|---|---|
| `rt.put-char` | ✔ 写 UART（参数是绝对地址，由 boot/调用者传入） |
| `rt.exit` | ✔ 打印换行后自旋（`never`） |
| `rt.underflow` | ✔ 自旋（`never`） |
| `rt.memcpy` / `rt.memset` / `rt.memmove` / `rt.memcmp` | ✔ `runtime/rt/mem.rt` |
| `alloc` | ✔ 对齐 + `ap/lim` 检查的 bump；慢路径当前自旋 |
| `alloc-zero` | ✔ `runtime/alloc/alloc.rt` |
| `rt.object` | ✔ 对象头/type code 的 raw 编解码（`runtime/rt/object.rt`） |
| boot / 段分配 / GC | boot 已由 `runtime/rt/boot.asm` + 静态 boot data 接管（asm 通过 `(layout-label arena)` 等引用）；段分配 / GC 见 `T2` |
| `__init` / 模块级非字面量初值 | ✘ 当前模块初值只允许字面量 |
| `alloc` 的真正慢路径 / GC | ✘ 当前 OOM 自旋，等 GC 接入 |

vasm 的 `fixed-reg` 与 `layout-bind` 已经可用；仍缺的是段分配 / GC 与
模块 `__init` 的提取。静态段头/首帧/arena/heap 由 `backend/sections.rkt` 生成，
boot asm 只负责装入固定寄存器。

> 跨世界调用协议（world-context、trampoline、runtime entry、boot/链接）见
> `../design/scheme-rt-boundary.md`；当前 scheme 内联 asm GC 是 bring-up
> 临时实现，按该文档 RB1–RB5 迁回 rt。
>
> 按该文档 §0.1：先不改 rt 编译流，先在 `runtime/scheme/` 用普通 rt 模块 +
> 内嵌 asm 相对独立实现 scheme 需要的 runtime/原语与 `scheme-init`，用 rt-only
> 测试程序验证；两个世界在编译器上的配合后续再讨论。
>
> RB1 首片已落地：`runtime/scheme/{abi,context,init,alloc,segment,meta,trap,gc}.rt`，
> 测试见 `compiler/tests/scheme/runtime-rt-qemu-test.rkt` 与压力测试
> `compiler/tests/scheme/runtime-rt-stress-qemu-test.rkt`。

## 下一阶段顺序（scheme 运行时）

先写“裸运行时”，不要先写 `map`/`assoc`/`write` 这类 Scheme 库函数。

`rt` 与 `scheme` 在**同一物理地址空间**，但使用**不同的段链/帧结构**：

- `rt`：raw 内存、allocator、GC、rt 自己的栈段、syscall、对象头扫描；
- `scheme`：tagged `value`、对象构造、字段、闭包、库、解释器、scheme 自己的栈段。

两者不混排帧；跨世界调用走边界 trampoline（类似 C / Chez 的 C 栈与 Scheme 栈）。

- **段头不增加 world 字段**：rt 与 scheme 各自维护自己的段链；GC 只从 scheme 的
  段链/根集合出发，不扫描 rt 栈。rt 段对 GC 不可见即可，不需要在段头里标记世界。
- **`rt` 不构造 Scheme 对象。** 对象由 scheme lower 构造（`i-alloc` + store）；
  `rt` 只在 GC/慢路径里把 Scheme 对象当作 raw 内存/对象头来扫描。
- **GC 是 rt 实现的独立运行时**，不是 rt/scheme 混用的 GC。rt 自己的栈、
  分配和临时内存不属于 scheme 的 GC 根。
- **rt ABI 是 scheme ABI 去掉高阶控制流（闭包/延续）后的子集**，用于互调；
  但两边的内存模型、栈实例和 GC 视图保持独立。
- **调用方向只有 scheme → rt**：rt 不调用 scheme，不接收 scheme 回调，不做
  rt → scheme 的 trampoline。GC 触发后的处理必须在 rt 内完成；scheme 只能显式
  调用 rt 的入口。
- **边界值复制**：参数/返回值按值复制到目标世界的帧/内存；rt 不得保存指向
  scheme 栈、scheme 堆或 scheme 帧的指针/句柄。边界签名只允许 raw 类型
  （标量/addr/raw struct/array）；`val` 不跨边界，scheme 侧先解 tag 成 raw 再调用。
- **rt 不持有 scheme 值内存**：rt 的全局、栈帧、堆对象都不能长期保存 scheme
  指针。GC/allocator 在扫描 scheme 内存时只是临时读/写，不构成持有。

| 顺序 | 内容 | 落点 | 说明 |
|---|---|---|---|
| R1 | `memmove` / `memcmp` / `memcpy` / `memset` | `runtime/rt/mem.rt` | GC 复制、字符串/字节比较的基础 |
| R2 | allocator 完整化 | `runtime/alloc/alloc.rt` | `ap + n <= lim`、对齐、`alloc-zero`、慢路径入口；返回 `addr` |
| R3 | object header / type code | `runtime/rt/object.rt` | `05` 的 size/type/gc/flags 编解码；GC 与 `object-type` 共用 |
| R4 | GC 视图的 raw 访问 | `runtime/rt/value.rt` | `unsafe-borrow`、`value-tag`、`foreign?`、root/slot 扫描；不构造 `val` |
| R5 | GC / 段分配 / underflow | `runtime/rt/gc.rt`、`runtime/rt/segment.rt` | 依赖 R2/R3/R4 |
| R6 | I/O / trap / syscall | `runtime/rt/io.rt`、`runtime/rt/rt.rt` | UART、`trap`、退出 |
| R7 | closure / prompt / capture / resume 的 runtime helper | scheme lower + runtime helper | ABI 在 `04`；free list 语义在 scheme lower |
| R8 | REPL 运行时 | `runtime/rt/repl.rt` + scheme eval | 最后做 |

不在 `rt` 里写：

- `cons` / `box` / `vector` / `string` / `symbol` 的构造；
- `map` / `assoc` / `write` / `display`；
- Scheme 对象字段布局的“构造器”；
- `addr/b64 -> val` 的通用桥（`make-value` 已被 rejected）。

原则：

- `rt.alloc` 返回 `addr`；`i-alloc` 在 scheme lower 里直接产出 `value` 槽。
- `rt` 接收 `val` 时只当“不透明 tagged word”传递，或经 `unsafe-borrow` 当 raw 地址扫描。
- `rt` 不把 raw 地址“变成” Scheme 对象；那是 scheme lower 的职责。
