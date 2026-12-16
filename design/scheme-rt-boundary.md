# scheme ↔ rt 边界：借用 Chez C kernel 分工的跨世界调用设计

> 状态：设计稿 + RB1 首片已实现（独立 rt-only runtime/原语验证）。
> 当前 scheme GC/alloc/stack helper 仍为 `compiler/core/emit/scheme-gc.rkt` /
> `scheme.rkt` 中的生成 asm bring-up；RB1 已在 `runtime/scheme/` 用普通 rt
> 模块验证 scheme-init、bump alloc、semispace GC core、段分配/复制与固定寄存器
> context save。本文冻结把它们完整迁回 `rt` 运行时所需的边界协议。
>
> 定位：`rt` 对 `scheme` 相当于 Chez Scheme 的 **C runtime/kernel** 对 Scheme：
> 用 raw 内存和 raw 地址实现 GC、分配慢路径、栈段、OS/IO/trap 与底层原语辅助；
> 不共享 scheme 类型系统，不构造 scheme 对象，不实现 scheme 语言语义。
> 跨世界只允许 `scheme -> rt` 单向 raw 调用，边界由薄 asm trampoline 完成。
>
> 参考：`refs/chez/IMPLEMENTATION.md`、`refs/chez/c/gc.c`、`c/alloc.c`、
> `c/schsig.c`、`c/schlib.c`、`c/scheme.c`、`c/segment.c`、`s/cmacros.ss`、
> `s/mkgc.ss`；语言/机器契约见 `scheme-overall.md`、`scheme-abi.md`、
> `scheme-runtime.md`、`scheme-gc.md`、`scheme-core-ir.md`；rt 侧见
> `rt-overall.md`、`rt-abi.md`。

---

## 0. 结论

- **`rt` 是 scheme 的 runtime kernel**：承担 Chez C kernel 的同类职责：
  GC/copy/scan、分配慢路径、堆与栈段分配、栈溢出/切片复制、underflow
  辅助、mem/IO/trap/syscall、以及 raw 原语慢路径；
- **scheme 侧负责语言与对象语义**：tagged value、closure/box/prompt/
  continuation 构造、字段布局、safepoint/live-map、控制语义、prelude 与库；
- **两边不共享类型系统**：边界签名只含 raw 标量/地址/raw struct/array；
  scheme `value`/closure/堆指针不得以 typed value 身份跨边界；
  tag 拆装、raw 地址转换与 root/handle 管理由 scheme 侧完成；
- **只允许 `scheme -> rt`**：rt 不回调 scheme，不接收 scheme 回调；
  GC/alloc/segment 等 rt 调用必须在一次 rt 调用内完成；
- **极薄 asm 边界**：只保留 boot、world switch trampoline、underflow 热点
  入口、syscall 边界；GC/alloc/segment/continuation 栈复制主体用 `rt` 写；
- **当前内联 asm GC 是 bring-up 临时实现**：本文给出迁移边界与顺序，
  不把生成 asm 当作最终运行时形态。

---

## 0.1 实现约束：先独立验证 rt 作为 scheme runtime

第一阶段（设计确认后开始实现时）遵守以下约束：

1. **尽量不修改 rt 编译流**
   - 不改 rt reader/declare/parse/check/storage/lower/backend/ABI 的主干契约；
   - scheme runtime 是普通 rt 源模块，使用现有 rt 类型、函数、layout、
     `fixed-reg` 与内嵌 `asm` 能力实现；
   - 只有现有 rt 语言确实无法表达、且无法用内嵌 asm 局部绕过时，才提出
     最小 rt 编译流扩展，并单独评审。

2. **先相对独立地实现 scheme 所需运行时/原语**
   - 先写 rt 版 runtime 模块（建议落点 `runtime/scheme/`）：
     `abi.rt`（raw 常量/固定寄存器访问辅助）、`init.rt`、`mem.rt`、
     `alloc.rt`、`gc.rt`、`segment.rt`、`trap.rt`、`prim.rt`；
   - 先用现有 rt 编译流编译这些模块，配 rt 测试程序 + QEMU 验证 raw 内存、
     固定寄存器、对象头扫描、semispace 复制、栈段复制等核心逻辑；
   - 这时不依赖 scheme 前端/后端改动，也不先做 scheme→rt trampoline。

3. **scheme init 也可以由 rt 写**
   - boot asm 只负责装入最小机器现场（或跳到 rt init）；
   - `scheme-init`（runtime init）用 rt 函数初始化：
     - scheme stack arena / 初始段 / fake frame；
     - semispace from/to 与 `ap/lim`；
     - globals/control roots、runtime state、world-context 静态字段；
   - init 只操作 raw data/地址，不构造 scheme tagged value；初始化输出通过
     data/context 交给后续 scheme entry。

4. **rt 内嵌 asm 用于底层，控制流用 rt 写**
   - 读/写固定角色寄存器、mask/移位/字节复制等局部 raw 操作可使用 rt
     内嵌 asm（`bind`/`fixed-reg`/`effects`/raw instr）；
   - 循环、条件、扫描、复制、分配慢路径等用普通 rt 代码写，避免继续堆
     整段生成 asm；
   - asm 仍受 rt 既有规则约束（无控制流/`la` 等，需要时在 rt 层组合）。

5. **两个世界的编译器配合另行讨论**
   - 先不设计/不实现 scheme+rt 混合 core-module 合并、runtime 模块自动注入、
     wrapper 代码生成或统一链接协议；
   - 等独立 rt runtime/原语验证通过后，再单独讨论：
     - runtime 模块如何进入 scheme 镜像；
     - scheme side wrapper / runtime-entry-desc 由谁生成；
     - 链接顺序、boot 入口与调试/REPL 的模块组织。

---

## 1. Chez C kernel 做了什么

Chez 的 Scheme 编译器/宏展开器/库在 `s/` 中实现；`c/` 是运行时 kernel。
`IMPLEMENTATION.md` 的原话是：kernel 包含 GC、OS 交互和部分数学库支持。

| Chez C kernel 职责 | 源码位置 | 本项目对应 |
|---|---|---|
| 线程/运行时上下文 TC：虚拟寄存器（`sfp/ap/eap/esp/stack-link/...`）、原子状态、root/常量、GC 状态 | `s/cmacros.ss` 的 `tc` 字段；`IMPLEMENTATION.md` “Functions and Calls” | `scheme-rt-boundary.md` 的 `world-context` + rt runtime state；单线程 v1 不引入线程 |
| 编译器与 kernel 共享的 raw 常量：type tag、对象大小/字段偏移、`scheme.h` / `equates.h` | `IMPLEMENTATION.md` “Porting to a New Platform”；`s/cmacros.ss` | 冻结 raw 对象/帧/元数据常量表（本文 §6 与 `scheme-core-ir.md`），rt runtime 直接按常量消费 |
| GC 主循环、copy/mark/sweep、forwarding、root/stack 扫描、segment 表 | `c/gc.c`、`c/gc-*.c`、`c/segment.c`、`c/segment.h`、`s/mkgc.ss` | rt `gc.collect` 等 runtime entry；按 compiler 发射的 `frame-layout`/`live-map`/`code-map`/type-desc 扫描 |
| 分配器：nursery bump、allocation segment、slow path、stack-cache 重置 | `c/alloc.c` | scheme 保留 fast bump；`rt.alloc.slow`/`rt.gc.collect` 在 rt 实现 |
| 栈段 overflow/split/underflow、continuation 段复制 | `c/schsig.c`：`S_overflow`、`split`、`S_split_and_resize`、`S_reset_scheme_stack` | `rt.stack.overflow` / `rt.stack.split` / `rt.stack.copy`；underflow 入口保留极薄 asm |
| C↔Scheme 控制桥：`S_call_help`、`S_return`、`CCHAIN`、`setjmp/longjmp` | `c/schlib.c`、`c/scheme.c` `S_generic_invoke`、`s/cpnanopass.ss` `invoke` | 只有 `scheme -> rt`：raw trampoline + `world-context`；没有 rt→scheme 回调和 C 栈混排 |
| primitive/C entry/library entry 与自定义 linker/relocation | `c/prim.c` `S_install_c_entry`、`c/prim5.c`、`IMPLEMENTATION.md` “Primitives, Library Entries, and C Entries / Linking” | compiler 静态镜像链接 + `runtime-entry-desc`；scheme wrapper 负责 tagged 参数转换，rt 只提供 raw entry |
| IO/OS、错误/trap/reset | `c/io.c`、`c/new-io.c`、`c/schsig.c` `S_error*`/`S_error_reset` | `rt.io.*`、`rt.trap`、`rt.exit` |
| 数学/大数底层支持 | `c/number.c`、`s/mathprims.ss` | 后续类型扩展再迁入 rt；v1 fixnum 由 scheme 直接处理 |

Chez **不在 C kernel 里做**：宏展开/编译器、Scheme 库、Scheme 级控制语义
（prompt/abort/callcc 在 `s/rumble/control.ss` 等 Scheme 层）、语言级闭包/
record 布局构造。对应本项目：这些属于 scheme 前端/lower/prelude，不属于 rt。

---

## 2. 责任划分

| 层 | scheme | rt runtime kernel | 极薄 asm |
|---|---|---|---|
| 值/tag/类型 | tagged value 编码、tag 检查、decoder/encoder、对象 header/字段 store | 只把对象头/字段当 raw word 扫描；不构造 Scheme 对象 | — |
| 内存分配 fast path | 内联 bump：`ap + size <= lim` | semispace/堆段管理、`alloc.slow`、GC 后更新 `ap/lim` | — |
| GC | 发射 `frame-layout`/`live-map`/`code-map`/global roots；safepoint 约束 | `gc.collect`、relocate/Cheney、stack/object/root 扫描、semispace flip | alloc 慢路径 trampoline |
| 栈段 | 16B 帧、caller 建帧、SFP/seg/slim 语义 | segment arena/pool、大段分配、栈切片复制/恢复 | `underflow_entry`、world switch |
| 控制 | prompt/abort/capture/resume 语义与对象构造 | 冻结段复制、恢复 raw stack 切片等 raw helper | capture/resume 入口切换 |
| IO/trap/OS | trap 到 prompt/error 的 scheme 语义 | UART/exit/abort/trap 底层 | syscall `ecall` |
| 原语慢路径 | 参数/类型检查、对象布局、错误构造 | `memcpy/memset/memmove/memcmp` 等 raw helper | — |
| boot/link | 发射元数据、globals/roots | runtime init、runtime state 初始化 | boot 装入两世界寄存器并跳入口 |

**不变量**：不满足“必须用某一寄存器或位于入口第一条指令”的运行时逻辑都应
放进 `rt`；asm 只保留无法在 rt ABI 内表达的边界。

---

## 3. world-context 与 runtime state

### 3.1 `world-context`（raw，固定偏移，可打印 s-exp）

单线程 v1 用一个静态 raw context 块；所有偏移冻结，字宽 8B，little-endian。

```scheme
(world-context
  (scheme-seg        ptr   +0)    ; x23
  (scheme-slim       ptr   +8)    ; x24
  (scheme-sfp        ptr   +16)   ; x27
  (scheme-heap-lim   ptr   +24)   ; x25
  (scheme-heap-ap    ptr   +32)   ; x26
  (scheme-live-map   ptr   +40)   ; 当前顶层帧 safepoint live-map

  (rt-seg            ptr   +48)   ; x23
  (rt-slim           ptr   +56)   ; x24
  (rt-sfp            ptr   +64)   ; x27
  (rt-arena-lim      ptr   +72)   ; x25
  (rt-arena-ap       ptr   +80)   ; x26

  (scheme-resume     raw   +88)   ; raw code address: 返回 scheme 后的继续点
  (rt-entry          raw   +96)   ; runtime entry code label
  (rt-rv             raw   +104)  ; rt raw 返回值暂存
  (argc              raw   +112)  ; raw 参数个数/调用标志
  (flags             raw   +120)) ; 保留/边界模式位
```

- context 自身在 data 段，地址固定在 boot 初始化；边界传参时作为 `addr`
  指针交给 rt runtime entry；
- **普通 raw 调用**：scheme 保存 `x23..x27` 到 `scheme-*`，透明恢复；
- **scheme-state-aware 调用**（GC/alloc/stack/segment）：runtime entry 接收
  `ctx: addr`，可读取/更新 `scheme-*` 字段（例如 GC 更新
  `scheme-heap-ap/lim`；segment helper 更新 `scheme-seg/slim/sfp`）；
  trampoline 返回时总是从 `scheme-*` 字段恢复 scheme 寄存器，而不是无条件
  恢复进入前的旧值；
- `rt-*` 字段保存 rt 世界的固定角色；rt 函数返回后由 trampoline 写回，
  供下一次调用恢复；
- `scheme-live-map` 在可能触发 GC 的边界调用前必须指向当前 safepoint 的
  live-map 地址（或由 wrapper 显式写入）；
- 可选新增字段只能追加到尾部并同步修订本文与所有 offsets 常量。

### 3.2 runtime state（rt 私有）

rt 运行时可以在自己的模块 globals/data 中维护 semispace extent、segment
pool、boot/heap 参数等 raw 状态；这些不是 scheme ABI 的一部分，也不需要
scheme GC 扫描。v1 可先保持为 rt runtime 模块内部 globals：

```scheme
(scheme-runtime-state
  (heap-from ptr) (heap-from-end ptr)
  (heap-to ptr) (heap-to-end ptr)
  (scheme-seg-arena-ap ptr) (scheme-seg-arena-lim ptr)
  (boot-heap-base ptr) (boot-heap-end ptr) ...)
```

- 该结构由 rt boot/runtime init 建立，scheme 不直接解释其字段；
- 与 context 分离的原因：context 是**跨世界切换现场**，runtime state 是
  rt 内部实现结构；前者稳定 ABI，后者可随 GC 算法演进；
- GC 通过传入的 `ctx` 读 scheme 栈/堆寄存器现场，再结合 runtime state 的
  semispace extent 完成扫描/翻转，并写回 `ctx.scheme-heap-ap/lim`。

### 3.3 边界 raw 类型

边界签名只允许：

```text
s64/u64/bool/addr/(ptr raw-struct)/(array raw-scalar)
```

不允许：

- scheme `value`（tagged word）作为 typed 参数/返回值传给 rt；
- scheme closure/heap 对象被 rt 当作可追踪指针长期保存；
- rt 帧被 scheme GC 扫描。

若 raw 地址指向 scheme 堆对象且该 rt 调用可能触发 GC，scheme 侧必须先通过
显式 root table/handle/immobile 对象保活，或把调用限制为不分配/不 GC 的
leaf raw helper（如 `memcpy`）。典型 GC 入口只传 `ctx: addr`，由 rt 按
scheme 元数据扫描 scheme 栈/堆，不把任意对象指针放在 rt raw 局部里。

---

## 4. 跨世界调用协议

### 4.1 runtime entry 描述符

rt runtime 函数用正常 rt ABI 编译（24B 帧、纯栈参数、`x10` raw 返回值），
不另造 C ABI。编译器 driver 合并或链接 runtime 模块后发射确定性描述符：

```scheme
(runtime-entry-desc
  (name       rt.gc.collect)
  (entry      <rt fun code label>)
  (frame-size <bytes>)
  (params     ((offset raw-kind) ...))
  (ret        raw-kind)
  (gc-safe?   #t))          ; 该 entry 是否可能触发 GC/分配
```

- `entry` 是 rt 函数入口；参数按 rt `frame-layout` 的 param offsets 复制；
- `runtime-entry-desc` 由 driver/linker 收集到 `scheme-runtime-entries` 表，
  顺序按固定 runtime 模块顺序 + 函数顺序，确定性可打印；
- scheme wrapper 只需要描述符中的 raw 布局，不 require/引用 rt 语言类型；
- 后续可像 Chez 的 C entry 表一样给 entry 稳定索引，但 v1 直接按 label
  解析即可。

### 4.2 scheme → rt 调用展开

scheme 调用点（编译期生成 wrapper，或运行时公共 trampoline）：

```text
; --- scheme 侧 ---
1. 求值 raw 实参到 scheme 帧槽；若 entry 可能 GC，先到 safepoint 并保证
   所有 live value/ptr 在 home 槽；live-map label 地址写入 ctx.scheme-live-map
2. 写 ctx.scheme-resume = 本调用后的 scheme 继续 label
   写 ctx.rt-entry      = entry label
   按 descriptor 准备 raw 参数（寄存器/边界暂存区或切换后写 rt 帧）
3. 保存 scheme x23..x27 -> ctx.scheme-*
4. 装入 rt x23..x27 <- ctx.rt-*
5. j  rt_boundary_trampoline（薄 asm）

; --- 薄 asm trampoline ---
rt_boundary_trampoline:
  用 rt 24B 帧协议在 rt 栈上建立返回/调用帧：
    - rt 侧固定 root/boundary frame 作为 caller
    - 新 callee frame: SFP[0] = rt_boundary_return, SFP[1] = 0
      (no-scan), SFP[2] = parent offset
    - 按 runtime-entry-desc 的 param offsets 写入 raw 参数
    - rt-sfp = new frame
    - j ctx.rt-entry

rt_boundary_return:
  ; rt 函数走正常 rt 返回序列回到这里；raw 返回值在 x10
  保存 rt x23..x27 -> ctx.rt-*
  写 ctx.rt-rv = x10
  装入 scheme x23..x27 <- ctx.scheme-*
  x10 = ctx.rt-rv
  j  ctx.scheme-resume

; --- scheme 侧 ---
resume_label:
  ; x10 中是 raw 返回值；wrapper 按需包装/解 tag 后写结果槽继续
```

要点：

- rt 函数返回回到 trampoline 的 `rt_boundary_return`，不是回到 scheme 帧；
  世界切换由 trampoline 单向完成；
- rt 调用期间 scheme 栈/帧原样保留，scheme 的 `sfp/seg/slim` 从 context 恢复；
- rt 调用可能改变 rt 的 `arena-ap/lim`（segment overflow）或通过 runtime
  entry 更新 `ctx.scheme-*`（GC/分配/段服务）；trampoline 总是写回 rt 状态，
  并从 `ctx.scheme-*` 恢复 scheme 状态；
- 一次边界调用是 scheme 视角的 leaf/barrier：跨调用 live 值在 safepoint/home
  槽，寄存器不作为 GC root；
- 不保存/恢复机器 `sp`/`ra` 作 Scheme 控制流；trampoline 自身只使用专用
  rt 栈/固定 scratch，不把 scheme 帧混入 rt 段链。

### 4.3 参数与返回值位置

- raw 参数按 rt callee `frame-layout.params` 写入 rt 帧参数槽（纯栈传参，
  与 rt ABI 一致）；
- 为了 trampoline 共用，v1 可在 context 尾部保留一个小的 raw 参数暂存区
  （`args[0..N]`）或由专用 wrapper 直接复制到目标 rt 帧参数槽；若需要支持
  变长/多参数 runtime entry，再冻结暂存区布局；
- raw 返回值在 rt 返回寄存器 `x10`，trampoline 透传到 scheme resume 点；
  scheme wrapper 立刻搬运到 frame/vreg，不假设它跨后续调用存活。

### 4.4 错误/trap 与 GC 安全

- rt runtime entry 不返回错误码/异常对象；致命错误走 `rt.trap`/abort 入口，
  终止或进入 scheme 世界的 error/abort 约定由后续控制层设计；
- `gc-safe? = #t` 的 entry 需要 scheme 顶层 live-map / home 槽状态；wrapper
  必须在 safepoint 调用；
- rt 自身帧/局部/stack 不进入 scheme 根集合；rt GC 只按 `ctx` 与 scheme
  rodata 元数据扫描 scheme 段链、对象与 roots。

---

## 5. runtime entry 目录（v1 目标）

| entry | raw 签名（rt ABI 参数） | gc-safe | 说明 |
|---|---|---|---|
| `rt.memcpy` / `rt.memset` / `rt.memmove` / `rt.memcmp` | `(addr, addr, u64) -> void/addr/s64` | 视调用而定；leaf 不分配 | 复用 `runtime/rt/mem.rt`，当前已有 |
| `rt.alloc.slow` | `(ctx addr, u64 size) -> addr` | #t | bump 失败慢路径；触发 GC 并返回新分配指针或失败 |
| `rt.gc.collect` | `(ctx addr) -> void` | #t（GC 本体） | 精确 STW semispace 收集；读写 context/semispace state |
| `rt.segment.alloc` | `(u64 bytes) -> addr` | #t | 从段 arena/pool 分配 immobile scheme 栈段 |
| `rt.stack.overflow` | `(ctx addr, u64 frame-request) -> void` | #t | 段不足时切分/分配/复制，更新 `ctx.scheme-*` |
| `rt.stack.copy` / `rt.stack.freeze` | `(ctx/raw seg ptr, ...) -> ...` | #t | continuation 捕获/恢复的 raw 段切片复制 |
| `rt.trap` / `rt.abort` | `(ctx addr, u64 code) -> never` | — | 底层 trap/终止入口 |
| `rt.put-char` / `rt.exit` | `(u64 uart-base, s64 ch) -> void` / `(u64 base) -> never` | — | 复用 `runtime/rt/rt.rt` |
| `rt.probe`（测试） | `(s64) -> s64` | #f | 最小跨世界冒烟函数，验证上下文切换 |

不在 rt entry 目录中的东西：`cons`/`box`/`vector`/closure/prompt 构造、
Scheme 算术类型检查、Scheme 控制语义、scheme error 对象构造。这些由 scheme
lower/prelude 实现或以 raw helper 组合。

---

## 6. raw 对象/元数据契约

Chez 由编译器生成 `scheme.h` / `equates.h` 给 C kernel；我们的对象/帧布局
已由设计冻结，v1 不生成 C header，而是：

- `design/scheme-core-ir.md` 冻结对象头、`frame-layout`/`live-map`/`code-desc`/
  `code-map`/`scheme-global-roots` 的二进制布局；
- rt runtime 只把这些表当 raw rodata 读取，不依赖 scheme 前端类型；
- 若修改布局，必须同步修订设计文档与 rt 侧常量。

### 6.1 统一 type code 表

采用 `history-log/stable/05-objects.md` 的 canonical 编号，并补充控制对象：

| code | kind | 说明 |
|---|---|---|
| 1 | pair | car/cdr |
| 2 | utf-string | raw bytes，无指针窗口 |
| 3 | utf-string-zero | raw bytes，无指针窗口 |
| 4 | symbol | name |
| 5 | vector | 动态长度 value 窗口 |
| 6 | bytevector | raw bytes |
| 7 | closure | +8 raw desc，+16.. free value |
| 8 | box | +8 value |
| 9 | continuation | 见 `scheme-control.md §4.2` |
| 10 | prompt | 见 `scheme-control.md §4.1` |
| 11 | segment | immobile 栈段容器 |
| 12 | record | 字段窗口；用户 struct 从 32 开始分配 |
| 13 | winder | +8 pre,+16 post,+24 parent value,+32 raw depth |
| 14 | continuation-mark | +8 key,+16 val,+24 parent value |

> 当前 bring-up 代码把 prompt/continuation 编为 9/10、winder/mark 编为
> 11/12；实现本边界时统一迁到上表（runtime/rt/object.rt 已有 9=continuation、
> 10=prompt、11=segment、12=record，需补 13/14），避免 rt GC 与 scheme lower
> 使用两套类型码。

### 6.2 GC 输入

rt GC 从下列 raw 输入工作：

```text
ctx.scheme-seg/slim/sfp/heap-ap/heap-lim/live-map
+ semispace extents（runtime state）
+ scheme-code-map / frame-layout / live-map（rodata）
+ scheme-global-roots（data）
+ scheme 对象头 + type-desc 扫描规则
```

GC 输出：更新后的 stack/global/object value 槽、ctx.scheme-heap-ap/lim、
semispace from/to 状态；不修改 scheme 帧头、段地址、rodata 元数据。

---

## 7. boot、初始化与（后续）镜像链接

> 按 §0.1：第一阶段先用现有 rt 编译流独立验证 `runtime/scheme/` 模块与
> `scheme-init`，不先改造 driver/链接；下面第 1、2 步的混合模块/自动注入是
> 后续“两个世界编译器配合”讨论的候选方案，不是 RB1 的前置。

1. 编译器 driver 把 scheme 模块与固定 rt runtime 模块（`runtime/rt/*.rt`、
   `runtime/alloc/*.rt`、`runtime/scheme/*.rt` 等）都走各自前端得到
   core-module；合并为同一个 backend module（scheme fun 带 `scheme` 元数据，
   rt fun 不带；emit 按 `frame-layout.header` 16/24 分支）。
2. 后端分别发射：
   - scheme 代码 + 16B 帧 + scheme rodata（frame-layout/live-map/code-desc/
     code-map/global-roots）；
   - rt 代码 + 24B 帧 + rt globals；
   - `scheme-runtime-entries` 描述符表。
3. data 段初始化：
   - scheme stack-segment arena + semispaces；
   - rt stack arena + rt 初始边界/根帧；
   - `world-context` 静态块；
   - scheme globals/control roots、rt runtime state。
4. boot asm（最小）：
   - 初始化 rt 段/arena/初始帧和 rt runtime state；
   - 如需要，以纯 rt 调用方式调用 `rt.runtime.init`（不需跨世界切换）；
   - 初始化 scheme 段/semispace/globals/roots，把 scheme fixed roles 装入
     `x23..x27`，跳 scheme entry（`main`）；
   - 退出/trap 走 `rt.exit`/syscall 边界。
5. 镜像保持位置无关：所有 descriptor/code-map 内部使用标签差偏移；
   boot 用 `la` 取运行期标签地址。

---

## 8. 迁移阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| RB0 | 冻结本文：context offsets、raw ABI、runtime-entry-desc、统一 type code 表与 §0.1 实现约束 | 文档评审；现有 scheme/rt 测试保持全绿 |
| RB1 | **独立 rt runtime 验证**（首片已落地，见 §8.1）：用现有 rt 编译流写 `runtime/scheme/` 的 raw 常量/init/alloc/segment/gc/context 基础函数；`scheme-init` 用 rt 写；用 rt-only 测试程序 + QEMU 验证 | rt 编译流不改；rt 测试程序验证 init、对象头扫描、semispace 复制/翻转、栈段分配/复制、fixed-reg context save；现有测试全绿 |
| RB2 | 最小跨世界调用：在 RB1 runtime 基础上加 `rt.probe`/`rt.memcpy` trampoline、boot 双世界初始化；此时再讨论编译器如何注入 runtime/生成 wrapper | QEMU：scheme 调 rt 返回正确 raw 值；调用前后 scheme `seg/slim/sfp/ap/lim` 与 live 槽不坏 |
| RB3 | 把 alloc 慢路径/GC 迁到 rt：`rt.gc.collect(ctx)`/`rt.alloc.slow(ctx,size)`；删除 `scheme-gc.rkt` asm 主体 | 现有 GC 压力/死槽/跨段/控制对象测试全部通过；asm 里不再有 Cheney/relocate/对象扫描循环 |
| RB4 | 把 segment overflow/alloc、mem、trap/IO 迁到 rt；scheme 只保留 `underflow_entry` 与 trampoline | 深递归/多段栈/stack-fault/IO 测试全绿；审核 asm 只留允许的薄边界 |
| RB5 | 用 rt raw helper 实现 continuation capture/resume 的段复制/恢复；scheme 实现 abort/composable/call/cc | prompt/abort/composable/marks/winders 测试；GC 扫描冻结段测试 |
| RB6 | 控制层/对象类型稳定后再评估分代 GC + write barrier | 不改变基础 ABI/边界协议 |

---

## 8.1 RB1 首片落地（rt-only 独立验证）

已按 §0.1 在**不改 rt 编译流**的前提下落地独立 rt runtime 首片：

| 文件 | 内容 |
|---|---|
| `runtime/scheme/abi.rt` | `world-context`/runtime-state raw 偏移常量、`b64<->ptr` helper |
| `runtime/scheme/context.rt` | `save-rt-context`：用 rt 内嵌 asm + `fixed-reg` 读取 `s7/s8/s9/s10/s11` 写入 context.rt 字段 |
| `runtime/scheme/init.rt` | `scheme-init`：rt 写初始 segment header/fake frame、context scheme 字段、semispace/arena runtime state |
| `runtime/scheme/alloc.rt` | `scheme-alloc`（按 context heap-ap/lim bump）、`bump-alloc`（rt 内嵌 asm 读写 s10/s9） |
| `runtime/scheme/segment.rt` | `segment-alloc`/`segment-init`/`segment-copy-prefix`（immobile 段 arena） |
| `runtime/scheme/meta.rt` | live-map/frame-layout/code-map/global-roots/segment header 的 raw 二进制偏移常量 |
| `runtime/scheme/trap.rt` | `scheme-runtime-trap`：raw GC/trap 诊断入口（打印 `TRAP` 后停止），供非法元数据/forwarding 与 semispace 溢出使用 |
| `runtime/scheme/gc.rt` | `gc-relocate`、`gc-scan-fields`、`gc-scan-object`、`gc-lookup-live-map`、`gc-scan-frame`、`gc-scan-stack`、`gc-scan-globals`、`gc-collect`、`gc-collect-stack`：raw semispace copy/forwarding/Cheney；对象复制与 Cheney 步进按 8B 对齐，溢出走 trap；按 `scheme-code-map -> live-map -> frame-layout` 精确扫栈（含跨段 underflow）与 global-roots 表；扫描 segment header `link/owner`、continuation (`type=9`) 的 `+56 stack/+64 top-off/+72 resume-addr` 冻结段链；支持 canonical type 1/4/5/7/8/9/10/12/13/14 窗口；raw 类型 2/3/6 不扫描 |

测试：`compiler/tests/scheme/runtime-rt-qemu-test.rkt` +
`compiler/tests/scheme/runtime-rt-fixture.rt`：

- 用现有 `compile-rt-source`（`#:image-init? #f`）编译 fixture + 固定 runtime 源文件，
  不改 rt 前端/后端；
- QEMU 验证：
  - `scheme-init` 初始化的 context/state/segment/fake-frame 字段；
  - `scheme-alloc` 推进 heap-ap，构造 closure/box/continuation/prompt/winder/mark
    组成的有向对象图；
  - 两次 `gc-collect` 翻转 semispace，root 和对象字段迁移/forwarding 更新，
    box 中 immediate 值保持；
  - `gc-collect-stack` 用合成 code-map/live-map/frame-layout/global-roots 元数据
    扫描跨段 underflow 栈链：live-mask=1 槽与 global cell 中的对象被复制并
    更新；live-mask=0 的死槽保持旧值、其对象不进入 to-space（复制字节数精确
    等于 live 对象大小）；
  - segment arena 分配/初始化/前缀复制；
  - rt inline asm 读取固定寄存器并写入 `context.rt-*`。

压力测试：`compiler/tests/scheme/runtime-rt-stress-qemu-test.rkt` +
`compiler/tests/scheme/runtime-rt-stress-fixture.rt`：

- 在 4608B 双 semispace 上做 50 个 full-heap cycle：每轮用 `scheme-alloc`
  填满整个 from-space 至返回 0，再调用 `gc-collect-stack` 翻转 semispace；
- 每轮验证精确复制字节数（888B）、旧 header forwarding、context heap-ap/lim、
  根与对象字段迁移、box 值更新、global roots 更新；
- 同时覆盖 active/frozen 两段 underflow 链、continuation 冻结段扫描、
  `segment.owner` 更新、kind=0 raw 槽与死槽不保活、kind=2 ptr 槽重定位、
  对象内 raw string payload 与 foreign-tag global 不被扫描/改写。

尚未接入本首片：把 compiler 实际发射的 scheme 栈/global roots/元数据通过
边界传给 `gc-collect-stack`、scheme→rt trampoline、替换现有生成 asm GC。
这些属于 RB2/RB3；两个世界的编译器配合仍按 §0.1 后置讨论。

---

## 9. 不变量

| ID | 不变量 |
|---|---|
| SB1 | `rt` 是 scheme 的 raw runtime kernel：实现 GC/alloc slow path/segment/IO/trap/raw helper；scheme 实现语言语义、控制与对象构造 |
| SB2 | 两边不共享类型系统；边界只传 raw 标量/addr/raw 结构；scheme value/closure 不以 typed 身份过界 |
| SB3 | 跨世界只允许 `scheme -> rt`；rt 不回调 scheme，不混排 rt/scheme 栈帧 |
| SB4 | `world-context` 字段偏移固定且可打印；跨世界切换只经薄 trampoline 保存/恢复 `x23–x27` |
| SB5 | scheme-state-aware runtime entry 可通过 `ctx` 读写 scheme fixed-reg 状态；普通 raw entry 不改变 scheme 状态 |
| SB6 | 可能 GC 的边界调用必须位于 safepoint：scheme live value/ptr 在 home 槽，`ctx.scheme-live-map` 有效 |
| SB7 | rt 帧/raw 局部/rt 段链不是 scheme GC root；scheme GC 只按 context + scheme rodata/live-map 扫描 scheme 段/对象/roots |
| SB8 | 指向 scheme 堆对象的 raw 地址跨边界仅在显式 root/handle/immobile 或 leaf 不 GC helper 中使用 |
| SB9 | runtime entry 使用正常 rt 24B 帧 ABI；descriptor 确定性可打印，镜像位置无关 |
| SB10 | 对象 type code/header/帧元数据是单一 raw 契约，由设计/compiler 元数据冻结；rt 不依赖 scheme 前端类型 |
| SB11 | 最终运行时主体用 rt 写；asm 只允许 boot、world-switch trampoline、underflow 薄入口、syscall 边界 |
| SB12 | 迁移各阶段不得回归现有 scheme/rt 行为；当前内联 asm GC 是 RB3 前的临时实现 |
| SB13 | 实现顺序先独立用现有 rt 编译流验证 runtime/原语与 rt 写的 `scheme-init`；尽量不改 rt 编译流，编译器两世界配合另行讨论 |
