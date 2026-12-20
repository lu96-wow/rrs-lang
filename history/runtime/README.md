# runtime/ — 用 rt 写的运行时库

归 `06`/`07`、`T2`/`T3`。目录就是 rt 模块树：`runtime/rt/rt.rt` =
`(module rt rt ...)`，`runtime/rt/mem.rt` = `(module rt.mem rt ...)`；runtime
是普通 rt 源代码，不是预编译内置库，和用户模块一样走 reader / expander /
module graph / parse / typecheck / lower / backend 全流程。

- rt 可执行程序的 runtime 依赖由 `compiler/driver.rkt` 按入口源文件 require
  加载；示例/fixture 自行提供入口模块。
- scheme 镜像由 `compiler/scheme-driver.rkt` 默认组合
  `runtime/rt/{mem,rt,object}.rt` 与
  `runtime/scheme/{abi,meta,trap,gc,objects,numbers,hash,world_init}.rt`
  （见 `design/scheme-rt-boundary.md`）。其中 `meta.rt` 是纯编译期宏常量模块，
  只参与宏展开，不产生运行时模块/符号。
- `runtime/alloc/alloc.rt` 与 `runtime/rt/boot.asm` 是独立/参考 runtime 文件，
  不在默认 scheme rt world 列表中。
- 用户模块占用同名 path 会按普通重复 module path 报错。
- runtime 的代码始终在镜像里；使用其导出名仍需显式 `(require ...)`。

| 符号 | 状态 |
|---|---|
| `rt.put-char` | ✔ 写 UART（参数是绝对地址，由 boot/调用者传入） |
| `rt.exit` | ✔ 打印换行后自旋（`never`） |
| `rt.underflow` | ✔ 自旋（`never`） |
| `rt.memcpy` / `rt.memset` / `rt.memmove` / `rt.memcmp` | ✔ `runtime/rt/mem.rt` |
| `alloc` | ✔ 对齐 + `ap/lim` 检查的 bump；慢路径当前自旋 |
| `alloc-zero` | ✔ `runtime/alloc/alloc.rt` |
| `rt.object` | ✔ 对象头/type code raw 编解码（`runtime/rt/object.rt`）；type code 为零参宏常量 |
| `scheme.objects` | ✔ Scheme 堆对象 rt 实现（`runtime/scheme/objects.rt`）：alloc + pair/list/vector/string/bytevector/symbol/record/box raw helpers |
| `scheme.numbers` | ✔ Scheme 精确整数 rt 实现（`runtime/scheme/numbers.rt`）：fixnum/bignum 归一化、任意精度整数算术、比较/谓词、安全 `fx*` |
| `scheme.hash` | ✔ Scheme hash/equal 实现（`runtime/scheme/hash.rt`）：`equal?`/`eqv?`、key hash code、mutable/immutable hash handle+storage、开放寻址与扩容复制 |
| boot / 段分配 / GC | boot 由 `compiler/core/scheme-boot.rkt` 生成；栈块/堆/context 初始化与 GC 由 `runtime/scheme/world_init.rt`、`gc.rt` 接管 |
| `__init` / 模块级非字面量初值 | ✔ rt 非字面量 global 走 `#%image-init`；scheme 模块 init / `__scheme-start` 已接入 |
| `alloc` 慢路径 / GC | ✔ scheme 镜像 alloc 慢路径走 `runtime/scheme/gc.rt` 的 `gc-collect-boundary`；`runtime/alloc/alloc.rt` 仅作独立 bump 参考 |

vasm 的 `fixed-reg` 与 `layout-bind` 已经可用；静态段头/首帧/arena/heap 由
`compiler/core/scheme-boot.rkt` 与 `runtime/scheme/world_init.rt` 生成，boot asm
只负责装入固定寄存器。rt/scheme world 的 `__init`、GC 与 section/linker 契约见
`../design/scheme-v1.md` 与 `../design/scheme-rt-boundary.md`。

> 跨世界调用协议（compiler-managed direct boundary、`world-context`、
> `boundary-state`、`rt-abi-export`、GC/alloc 契约）见
> `../design/scheme-rt-boundary.md`，机器/栈冻结见 `../design/scheme-v1.md`。
> scheme 内联 asm GC 已删除；alloc slow path 与显式 may-gc 边界调用均走
> `runtime/scheme/gc.rt` 的 `gc-collect-boundary`。
>
> scheme 镜像默认 rt world 源文件：
> `runtime/rt/{mem,rt,object}.rt` +
> `runtime/scheme/{abi,meta,trap,gc,objects,numbers,hash,world_init}.rt`。
> 其中 `abi.rt`/`rt.object` 的 ABI offset/type code 与 `meta.rt` 的 metadata
> offset 均为零参宏常量，展开为 literal，不产生运行时函数/global。
>
> RB1 独立 rt-only 运行时模块：`runtime/scheme/{context,init,alloc,segment}.rt`，
> 仅由 `compiler/tests/scheme/runtime-rt-qemu-test.rkt` 与
> `runtime-rt-stress-qemu-test.rkt` 组合验证，不在默认 scheme 镜像中。

## 下一阶段顺序（scheme 运行时）

先写“裸运行时”，不要先写 `map`/`assoc`/`write` 这类 Scheme 库函数。

`rt` 与 `scheme` 在**同一物理地址空间**，但使用**不同的段链/帧结构**：

- `rt`：raw 内存、allocator、GC、rt 自己的栈段、syscall、对象头扫描；
- `scheme`：tagged `value`、对象构造、字段、闭包、库、解释器、scheme 自己的栈段。

两者不混排帧；跨世界调用走边界 trampoline（类似 C / Chez 的 C 栈与 Scheme 栈）。

- **段头不增加 world 字段**：rt 与 scheme 各自维护自己的段链；GC 只从 scheme 的
  段链/根集合出发，不扫描 rt 栈。rt 段对 GC 不可见即可，不需要在段头里标记世界。
- **Scheme 对象运行时用 rt 实现（语义参考 `refs/racket`）**：
  `runtime/scheme/objects.rt` 提供对象头、`object-alloc`（slow path 调
  `scheme.gc/gc-collect-boundary`，并从 per-call boundary-state 同步 scheme
  fast allocator 的 ap/lim）以及 pair/list/vector/string/bytevector/
  symbol（intern find/commit、cached FNV-1a hash）/record 的构造初始化、
  字段访问、谓词与边界检查，以及 list `memq`/`memv`/`member`、常量
  string/bytevector 分块写入；对象布局遵守
  `design/scheme-core-ir.md` 与 `05-objects.md` 的冻结布局。精确整数在
  `runtime/scheme/numbers.rt`（bignum 为 type 15 raw limbs，结果归一化回
  fixnum），hash 表在 `runtime/scheme/hash.rt`（handle type 16 + storage
  type 17；GC 扫描 handle 的 storage 指针与 storage 的 key/value 表）。
- **GC-safe 分配由 scheme lower 编排**：变量大小构造器先以 leaf rt 调用查询
  字节数，再用只传 raw size 的 `may-gc?` boundary call
  (`scheme.objects/object-alloc`) 分配，最后从 scheme frame 槽重新加载参数并
  以 leaf rt 调用初始化字段/字节；悬挂 live-map 覆盖分配点，活值始终有
  scheme home 槽，rt frame 不跨 GC 持有 scheme 指针。
- **GC 是 rt 实现的独立运行时**，不是 rt/scheme 混用的 GC。rt 自己的栈、
  分配和临时内存不属于 scheme 的 GC 根。
- **scheme 固定单栈可搬移帧**：`scheme.world-init` 在 `scheme-stack-arena`
  中初始化 A/B 两个固定容量栈块并把基址/容量写入 world-context；`scheme.gc`
  的 `gc-collect-boundary` 在每次收集时把活动帧区整块复制到另一栈块并更新
  ctx/boundary-state/prompt 栈基址，帧内保持 seg-relative 父帧偏移；后续分代
  GC 可把栈块作为普通可搬移对象继续演进。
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

- `map` / `assoc` / `write` / `display` 等 prelude 库函数（后续用 Scheme 写）；
- record 类型码分配与 `define-struct` 展开（前端/编译期职责；rt 只提供
  `record-init`/`record-ref` 等通用 raw helper）；
- 复合常量图（编译期生成隐藏常量 global/初始化；symbol intern table 的
  storage 由 scheme world 持有并通过 global root 扫描，rt 仅提供 leaf find/commit helper）；
- `addr/b64 -> val` 的通用桥（`make-value` 已被 rejected）。

对象实现约定：

- 所有 rt 对象 helper 末参数是隐藏 raw `boundary-state` 指针（编译器
  boundary-call 追加）；leaf helper 忽略它，分配 helper 用它触发 GC。
- 对象构造采用“分配与初始化分离”：`object-alloc` 只接收 raw size（不含任何
  scheme value 参数），GC 后可安全继续；初始化/访问/查询均为 leaf，调用期间
  不触发 GC。bignum 算术与 hash 扩容遵循同一协议：先 leaf 查询 size/capacity，
  再 may-gc? 分配，最后从 scheme 槽重载参数走 leaf 写入；hash resize 分配新
  storage 后原位安装到 handle，保持 mutable hash 对象身份不变。
- box/closure/control 对象的构造目前仍由 scheme lower 直接发射 `alloc` +
  store；`scheme.objects` 为其提供 `box?` 与 GC 扫描/类型码基础。
- rt 接收 `val` 时只当“不透明 tagged word”传递/存字段；GC 仍只扫描 scheme
  栈/全局/snapshot 和 heap 对象字段。
