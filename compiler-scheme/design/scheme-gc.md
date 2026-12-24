# scheme 精确 GC 与 GC metadata 设计

> 状态：**GC metadata v2 已实现（当前 scheme ABI）**。方案已落地到
> `abi/scheme.rkt`、`backend/scheme/{assign,emit,gc}.rkt` 与 metadata 发射：
> 24B 帧头直接携带 `return_gc_info`，每帧 O(1) 读取 `live_mask`/`frame_layout`，
> GC 热路径不再使用 `code_table`/`code_map` PC 查找；v1→v2 迁移记录见 §11。
> 方案 ABI 总则见 `design/scheme-abi.md`；编译器/LIR 见
> `design/scheme-compiler.md`。

## 0. 设计目标与硬不变量

### 0.1 目标

- stop-the-world、精确、**双 semispace stop-and-copy（Cheney）**；
- 活动栈帧按 GC metadata 精确扫描 value/ptr 槽；raw 槽永不扫描；
- 对象按 type-desc / object-layout 扫描；
- GC 只在显式 safepoint 发生；
- **每帧 GC metadata 访问时间为 O(1) 常数次访存，禁止 PC 查找**；
- 分段栈段 immobile 不搬移；活动段链是根；
- continuation/frozen segment 与活动栈复用同一套扫描规则；
- 生成结果与 GC 顺序确定。

### 0.2 为什么不做 PC-keyed 查找

早期 v1 使用 `PC → code_table → code_desc → code_map(lookup PC)`。虽然可以
改成二分查找，但：

- 查找次数依赖函数数量/站点数量，不是固定步骤；
- 单帧 metadata 获取时间不确定，无法给出确定的 GC 扫描上界；
- continuation/frozen segment 还要同一套查找。

v2 明确放弃该路线：**metadata 指针由栈帧直接携带，PC 只用于实际返回跳转
（以及调试/backtrace，不参与 GC 热路径寻址）**。

### 0.3 硬不变量

1. **frame header 直接携带 metadata 指针**：每帧固定 O(1) 读取 `live_mask` 和
   `frame_layout`；
2. **safepoint 全部 fully-spilled**：safepoint 上所有仍存活的 scheme 值都在
   被 live-map 标记的帧槽中；寄存器不承载 GC root，也不需要寄存器 live-map；
3. **metadata 是不可变 rodata**：不随 activation 创建/销毁变化；continuation
   冻结/恢复只复制帧字节，不复制/重定位 metadata；
4. **frame header 字段为 raw**：不参与 GC 扫描；
5. **半初始化对象不可见**：对象分配后必须在下一个 safepoint 前完成 header 与
   所有字段初始化；GC 不会看到未初始化 header/字段；
6. **指针分类**：`value` 槽仅当 tag=`000` 且落在 from/to semispace 时视为堆指针；
   `ptr` 槽无条件视为堆指针；tag `100` foreign pointer 不追踪；tag `101..111`
   在 value/ptr 槽出现即 fatal；
7. **转发不改槽位**：对象搬移只改堆指针槽的值，不改变槽位地址/帧偏移；
8. **raw 隔离**：返回地址、gc_info/layout 指针、size/offset 等 raw 值只出现在
   帧头/raw 槽或 raw 寄存器路径，不进入 GC 扫描；
9. **固定时间**：单帧扫描 = 固定表头读取 + 按 `frame_layout.slot_count` 有界的
   掩码扫描；不得按函数/站点数量做搜索。

---

## 1. 堆与上下文布局

### 1.1 双 semispace（默认 2 x 8 MiB）

`backend/rv64/target.rkt` 的 heap 区 `0x80700000..0x81700000` 拆成两半
（`rv64-scheme-semispace-bytes` 默认 8 MiB）：

```text
space A : 0x80700000 .. 0x80F00000   (8 MiB)
space B : 0x80F00000 .. 0x81700000   (8 MiB)
```

单一来源常量（`target.rkt`）：

```text
rv64-scheme-semispace-bytes
rv64-scheme-heap-a-start / end
rv64-scheme-heap-b-start / end
```

emitter 提供 `current-scheme-semispace-bytes` 编译期参数（8B 对齐且不超过默认
大小）用于小半空间压力测试；boot 按该值初始化 ctx 的 from/to 区间指针，GC
helper 运行时只读 ctx，不硬编码半空间大小。

- 运行期 `R-ap` = 当前 from-space 分配指针，`R-lim` = 当前 from-space 末尾；
- 启动时 from-space=A，to-space=B；`R-ap=from-start`，`R-lim=from-end`；
- 大对象/分代/弱引用/guardian 是后续扩展；第一版单个对象 size 必须能放入
  semispace，否则 fatal。

### 1.2 scheme context（`R-ctx` 指向 bss 静态结构）

固定字段（偏移常量加入 `abi/scheme.rkt`，禁止手写魔数）：

```text
ctx+0    from-start          raw
ctx+8    from-end            raw
ctx+16   to-start            raw
ctx+24   to-end              raw
ctx+32   globals-start       raw  (data 中 global value 槽表起始地址)
ctx+40   globals-end         raw
ctx+48   constants-start     raw  (data 中常量 root value 槽表起始地址)
ctx+56   constants-end       raw
ctx+64   extra-roots-start   raw  (context 显式 root 数组，value 槽)
ctx+72   extra-roots-end     raw
ctx+80   symbol-table        value (intern 表对象或 immediate)
ctx+88   current-exception    value
ctx+96   current-parameters   value
ctx+104  gc-count             raw
ctx+112  type-desc-table      raw  (rodata type_desc_table 指针)
ctx+120  metadata-version     raw  (v2 = 2)
```

- boot 用 `la-pcrel` 初始化 ctx 的区间指针与 metadata 指针；
- 初始 `ctx+80..96` 为 `undefined` immediate（合法 scheme 值，不产生 root）；
- 所有 global 槽和常量 root 槽必须连续、8B 对齐、class=`value`（raw global
  不进入 globals 表，另放 raw 区，不扫描）；
- `R-ctx` 在 boot 中设为 bss `sc_context`（128B）地址并保持固定角色；
- globals/constants/extra-roots 表由 emitter 在 data 段以
  `sc_globals_start/end`、`sc_constants_start/end`、`sc_extra_roots_start/end`
  标签包围，空表也保留一个 `undefined` 安全槽以保证区间非空；
- 全部 ctx/metadata 字段偏移与 fatal 退出码常量在 `abi/scheme.rkt`。

### 1.3 全局/常量 root 表

- 所有模块 value global 连续排在 data 段 `[globals-start, globals-end)`，每槽 8B，
  初始为 `undefined`；模块 init 写入 closure/对象等；
- 含堆指针的常量在 `[constants-start, constants-end)` 各占一个 value 槽，字面量
  复杂对象在 init 期物化到该槽；rodata 不放需要 GC 更新的堆指针字段；
- 额外 runtime root（异常 handler、参数表、symbol table、端口等）放入 context
  固定字段或 `extra-roots` 数组。

---

## 2. GC metadata 总体结构（v2）

### 2.1 三层分离

```text
动态 activation（随栈/continuation 复制）
  frame header: return_pc | parent_offset | return_gc_info
  frame slots : raw / ptr / value

静态 metadata（immutable rodata）
  gc_info      : site 描述（live_mask + frame_layout + flags/aux + resume_pc）
  live_mask    : per-site value/ptr 槽位图
  frame_layout : per-function 帧槽布局/槽 class/槽数
  code_desc    : per-function 入口/帧大小/nparam/参数槽/名字（closure 调用共享）
  type_desc    : per-type 对象扫描描述
  object_layout: 混合字段对象的逐字段扫描位图（按需）
```

GC 扫描一个 activation 只需要：

```text
info   = 该 activation 的 gc_info 指针
frame  = 该 activation 的帧基址
layout = load(info + frame_layout_ptr)
mask   = load(info + live_mask_ptr)
```

### 2.2 为什么 metadata 指针放在 frame header，而不是段头/尾

- 每个 activation 需要自己的 site metadata（不同 safepoint live 集不同）；
- 放在每帧 header 后，帧字节复制/移动时 metadata 指针自然跟着走；
- 尾调用复用帧时，该指针描述的是“返回 caller 的返回点”，不需要更新；
- 段头/尾若维护 metadata 表，需要与帧栈严格同步，overflow/underflow/
  continuation 复制都要维护两套结构，容易错位；
- 若把 metadata 拼在段头/尾，仍要为每个帧定位各自 metadata，无法避免同步状态。

---

## 3. Frame header 与 activation 语义

### 3.1 统一 frame header（24 字节）

```text
frame+0   return_pc        raw  返回 caller 的 PC
frame+8   parent_offset    raw  caller 帧相对 seg 偏移；0 = 跨段边界/首帧
frame+16  return_gc_info   raw  caller 在 return_pc 处的 gc_info 指针
frame+24  slot 0 ...
```

- 帧内槽地址：`slot i = frame + 24 + 8*i`（scheme 帧头 24B；rt 的
  `abi-frame-header-bytes` 仍为 16B，v2 scheme 侧使用独立常量）；
- 帧大小按 16 字节对齐：

  ```text
  frame_size = align16(24 + 8 * slot_count)
  ```

- `return_pc` / `return_gc_info` 严格配对，**描述的是当前帧返回到 caller 时的
  caller 状态**；
- 当前正在执行函数的 metadata 来自它上面的帧：
  - GC helper/interrupt frame 的 `return_gc_info` 指向当前函数 safepoint 的
    `gc_info`（helper frame 与普通 callee frame 使用相同 24B header 约定）；
  - continuation 对象/frozen segment 顶部保存 `resume_gc_info` 描述顶部 activation；
- frame header 全为 raw，不参与 GC 扫描。

### 3.2 GC 扫栈状态机

```text
当前 GC 从 helper frame H 开始：
  frame = seg + H.parent_offset
  info  = H.return_gc_info

loop:
  if info == 0 or frame == sentinel: stop
  layout = mem[info + frame_layout_ptr]
  mask   = mem[info + live_mask_ptr]
  scan(frame, layout, mask)          ; O(1) metadata 访问 + 有界槽扫描
  next_info  = mem[frame + return_gc_info]
  next_off   = mem[frame + parent_offset]
  next_pc    = mem[frame + return_pc]
  if next_off != 0:
      frame = seg + next_off
  else:
      old_seg = seg
      if old_seg.flags.bottom: stop
      seg = old_seg.link
      frame = seg + old_seg.ur.parent_sfp
      ; 使用 next_pc / next_info：下一帧 caller 的返回点
  info = next_info
```

不再查 `code_table` / 函数范围 / safepoint PC 表。

### 3.3 普通调用

caller 在调用点生成 callee frame：

```text
new.return_pc      = 调用返回点 PC
new.parent_offset  = caller.sfp - seg
new.return_gc_info = &gc_info_call_return_site
```

callee 内触发 GC 时：

- helper frame 携带 callee 当前 safepoint 的 `gc_info`；
- GC 先扫 callee frame；
- 推进到 caller 时直接使用 callee frame 的 `return_gc_info`，O(1)。

### 3.4 尾调用

尾调用复用当前 frame，**不更新**当前 frame header 的
`return_pc` / `parent_offset` / `return_gc_info`：

- 这些字段描述“返回给原 caller”的状态，尾调用后仍然正确；
- 目标函数触发 GC 时，helper frame 的 `return_gc_info` 由目标函数的 safepoint
  常数直接生成，指向目标函数在该 safepoint 的 `gc_info`；
- 因此当前复用帧用目标函数 metadata 扫描；推进到原 caller 时使用 frame header
  的 `return_gc_info` 扫描 caller。

### 3.5 分段栈 overflow

调用/尾调用 overflow 在新段首帧建帧：

- 调用 overflow：caller 已知调用点 `gc_info` 指针，直接写入新帧
  `return_gc_info`；`return_pc` 为调用返回点；`parent_offset = 0`；
- 尾调用 overflow：把旧 frame header 的 `return_pc` 与 `return_gc_info` 一起
  复制到新目标帧 header，`parent_offset = 0`；段头 `ur.ret-addr / ur.parent-sfp`
  仍按原协议记录父段 caller 帧位置；
- GC 跨段回溯时，下一帧 caller 的 metadata 直接取当前帧 header 的
  `return_gc_info`，无需查 PC 或段级 metadata 表。

### 3.6 boot sentinel

最老 sentinel frame：

```text
return_pc      = sc_finish
parent_offset  = 0
return_gc_info = 0
```

GC 看到 `info == 0` 或 `return_pc == sc_finish` 即停止。

---

## 4. 静态 GC metadata 结构

所有结构固定宽度、8B 对齐、带版本/flags；精确偏移只在 `abi/scheme.rkt` 定义。

### 4.1 `gc_info`（48B，per safepoint）

```text
gc_info:
  +0   flags_version       ; version + site kind + flags
  +8   live_mask_ptr       ; -> live_mask words
  +16  frame_layout_ptr    ; -> frame_layout
  +24  aux_ptr             ; 0 或 site 级扩展 metadata
  +32  resume_pc           ; site 的 PC 标签（调试/continuation/backtrace）
  +40  reserved
```

- GC 热路径只读 `+8` / `+16`，固定 O(1)；
- `flags_version` 低 32 位版本、高 32 位 flags；
- site kind 建议枚举：

  ```text
  1 call-return safepoint
  2 alloc-slow-resume safepoint
  3 continuation-capture safepoint
  4 interrupt/polling safepoint
  5 FFI-boundary safepoint
  ```

- `aux_ptr` 预留给 capture/interrupt/MV/FFI 扩展；v2 第一版可为 0；
- `resume_pc` 用于调试/backtrace/continuation 顶层恢复身份，不用于 GC 查表。

### 4.2 `live_mask`

```text
live_mask: b64 word[ceil(frame_layout.slot_count / 64)]
```

- bit `i` 对应 frame slot `i`；
- 1 表示该 slot 在该 safepoint 属于 GC root 候选；
- GC 结合 `frame_layout` 槽 class：
  - `value`：读 tag 判断；
  - `ptr`：无条件按堆指针；
  - `raw`：不扫描（metadata 不应对 raw 槽置位）；
- 相同 mask 可在 rodata 去重（多个 site 指向同一份 mask）；
- mask 只描述 GC roots；continuation 冻结复制整帧字节，raw 槽自然随帧复制。

### 4.3 `frame_layout`（112B，per function）

```text
frame_layout:
  +0   frame_size          ; 字节数（含 24B header，16B 对齐）
  +8   frame_align
  +16  slot_count          ; 总槽数，决定 live_mask 字数
  +24  nparams             ; ABI 参数槽数（含 hidden self）
  +32  param_slots_ptr     ; 参数槽偏移表
  +40  flags_version
  +48  ptr_base            ; class 连续窗口：ptr 槽起始下标
  +56  ptr_count
  +64  raw_base
  +72  raw_count
  +80  value_base
  +88  value_count
  +96  class_bitmap_ptr    ; 0 = 仅用连续窗口；非 0 = 逐槽 class 扩展位图
  +104 reserved
```

- 当前所有槽为 `value`：`value_base=0, value_count=slot_count`；
- allocator 默认保证同类槽连续，使用 class 窗口即可；
- 未来 FFI/unboxed record 等需要混合 class 栈槽时，`class_bitmap_ptr` 指向
  逐槽 2-bit/bitmap 编码（`raw/ptr/value`），无需改结构大小；
- `frame_size` 与 `slot_count` 分开：frame_size 含对齐 padding。

### 4.4 `code_desc`（64B，per function；closure 调用与 GC 共享）

```text
code_desc:
  +0   entry_pc
  +8   frame_size
  +16  nparam
  +24  param_slots_ptr
  +32  flags_version
  +40  reserved            ; v2 不再放 code-map 指针
  +48  name_ptr
  +56  frame_layout_ptr
```

- 动态 closure 调用从 `closure+8` 取 `code_desc`，读 entry/frame-size/nparam；
- GC **不再**通过 code_desc 查 `gc_map`/`code_map`；site metadata 指针已直接在
  frame header 中；
- `code_desc.frame_layout_ptr` 与 `gc_info.frame_layout_ptr` 指向同一份函数 layout。

### 4.5 `type_desc` 与 `object_layout`

对象扫描 metadata 也按“固定描述 + 可选扩展 layout”设计：

```text
type_desc (56B):
  +0   type_code
  +8   kind_flags_version
  +16  ptr_off
  +24  n_ptr
  +32  name_ptr
  +40  layout_ptr        ; 0 = 使用 ptr_off/n_ptr；非 0 -> object_layout
  +48  reserved

object_layout (24B):
  +0   flags_version     ; all-value | bitvector | ...
  +8   field_count       ; payload word 数
  +16  bitmap_ptr        ; 每 word 1 bit 表示该字段是否为 GC value/ptr
```

- 简单对象（pair/symbol/closure/box/vector/record 全字段 value）继续走
  `ptr_off`/`n_ptr` 快速规则；
- 未来带 unboxed 字段的 record/数值对象使用 `object_layout` bit vector（借鉴
  Mezzano `heap-layout` 思路），避免每种类型写专门扫描代码；
- `n_ptr` 规则沿用：固定 count / `dynamic (-1)` / `n-free (-2)` /
  `fields (-3)` / `explicit (-4)`；
- continuation/prompt/segment/winder/mark 等显式类型由 `kind` 选择 runtime
  显式扫描逻辑，`layout_ptr` 可指向扩展描述；S4 前遇到 `explicit` 走 fatal。

---

## 5. Safepoint 与 assign/live-map 生成

### 5.1 Safepoint 点

safepoint 只出现在：

1. 调用点：`call` / `call-direct` 返回点；
2. 分配点：`box-alloc` / `obj-alloc` / `closure-alloc` 的 per-site slow stub；
3. continuation capture 点（S4）；
4. 显式 polling/interrupt 边界（未来）。

每条产生 safepoint 的 LIR 指令/终止符有唯一 `site-id`。assign 为每个 site 生成
`gc_info`：

```text
site -> {
  label,                  ; site gc_info rodata label（不是 PC 查找表条目）
  live-slots,             ; value/ptr root 槽下标集合
  save-map,               ; register-home live vreg -> site save 槽
  kind                    ; call / alloc / capture / ...
}
```

### 5.2 live 集合规则

- `live(site) = live-out(site) - defs(site)`；
- **alloc 站点**额外并入 `uses(site)`：box init / closure free-values 在 slow
  path 返回后仍需读取，不能因为“本指令处死亡”而丢失 GC 更新；
- slot-home live vreg：其槽进入 `live-slots`；
- register-home live vreg：assign 分配 site 专用/复用 save 槽，emitter 在进入
  safepoint 慢路径前后 save/reload，save 槽进入 `live-slots`；
- raw 槽不进入 `live-slots`；当前所有 scheme 帧槽为 `value` class；
- 所有 safepoint 满足 fully-spilled：函数返回后仍要被当前 activation 使用的
  值都在 fp 槽或 save 槽；寄存器不跨 safepoint 保活为 root。

### 5.3 emitter 生成

- 每个 safepoint 生成一个 `gc_info` rodata 记录（live_mask/frame_layout/flags/
  resume_pc/aux）；
- call/call-direct 建 frame 时写入 `return_gc_info = gc_info_site`；
- alloc slow stub 建立普通 scheme 24B runtime helper frame（大小由
  rt-interface helper frame-size 与静态 rt 调用链 stack budget 决定），写入：

  ```text
  helper.return_pc      = site_label
  helper.parent_offset  = caller_sfp - seg
  helper.return_gc_info = gc_info_alloc_site
  ```

  helper 自身帧不扫描；GC 从 helper 的 parent frame 开始，用
  `helper.return_gc_info` 作为当前 activation 的 site metadata；
- alloc slow stub 在 helper 返回点后恢复寄存器、取 `R-rv` 新对象指针、继续共享
  init 序列；
- 尾调用不产生当前帧之后存活的 root；tailcall 保持 frame header 不变；
- 栈 overflow 新建 helper/target frame 时按 §3.5 写/复制 `return_gc_info`。

---

## 6. 栈帧/分段/continuation 扫描规则

### 6.1 活动栈扫描

见 §3.2：每帧固定读取 `gc_info` 的 layout/mask，按 mask + class 扫描槽位：
- value 槽：tag `000` 且在堆空间内才视为指针；`001..100` 跳过；`101..111` fatal；
- ptr 槽：无条件按堆指针处理；
- raw 槽：跳过。

### 6.2 跨段回溯

当当前帧 `parent_offset == 0`：

- 当前段不是栈底：
  - 父段 `P = 当前段.link`；
  - 父段 caller 帧偏移 `p_off = 当前段.ur.parent_sfp`；
  - 下一帧 `F' = P + p_off`；
  - **更新当前扫描段 `seg = P`**（后续帧内偏移都相对于 P 解释）；
  - 下一 metadata `info' = 当前帧.return_gc_info`（该帧创建时写入，属于父段
    caller 在其调用返回点的 metadata）；`pc' = 当前帧.return_pc`（调试/恢复用）；
- 栈底段：结束。

### 6.3 冻结段（S4 协作）

捕获必须发生在 safepoint，且所有 live 值已 spill：

- continuation/frozen segment 顶部保存：

  ```text
  resume_pc
  resume_gc_info   ; 顶部 activation 的 gc_info 指针
  ```

- frozen segment 中每个 frame 保留自己的 24B header（含 `return_gc_info`）；
- frozen 段只读，但其 value 槽仍需被 GC 扫描并更新（段 immobile 但槽内容可写）；
- GC 扫描 frozen 段：

  ```text
  frame = frozen_top_frame
  info  = continuation.resume_gc_info
  ```

  之后复用 §3.2 同一循环；
- continuation 对象/frozen 段可被 GC 搬移时更新指针字段；
- multi-shot resume 每次从冻结段复制已更新帧字节回活动栈，metadata 指针指向
  immutable rodata，无需重定位。

---

## 7. 根集合与 Cheney 算法

### 7.1 根集合

1. 活动栈：当前段链上的全部帧，按 §3.2/§6.1 扫描；
2. `[ctx.globals-start, ctx.globals-end)` 每个 value 槽；
3. `[ctx.constants-start, ctx.constants-end)` 常量 root 表；
4. `ctx` 固定 value 字段（+80/+88/+96）与 extra-roots 数组；
5. S4：continuation/prompt/mark/winder 可达图与冻结段；
6. runtime 显式登记 roots。

### 7.2 alloc / GC 入口

- alloc fast path：

  ```text
  ap + size <= lim ?
    yes: obj = ap; ap += size; 初始化 header/字段
    no : 跳 per-site slow stub
  ```

- slow stub 满足 fully-spilled 与 helper frame 24B header 后调用
  `sc_gc_alloc_raw`：
  - 传参：请求字节数 raw；helper frame header 记录当前 site `return_gc_info`；
  - helper 内 stop-the-world 执行 Cheney GC 与新空间分配；
  - 返回：新对象指针（raw heap pointer，tag 000）在 `R-rv`；`ap/lim` 已更新；
  - helper 返回落到 site label，stub restore 寄存器并继续 init。

### 7.3 collect 步骤

```text
1. helper raw frame（24B header + runtime helper 局部/scratch 槽，16B 对齐；
   编译器检查 helper_base + stack budget <= slim）；R-ctx/R-seg/R-slim/R-sfp 固定角色
   在 helper 内保持语义；GC 工作寄存器可任意使用
2. to_ap = ctx.to-start
3. 根扫描：
   - 从 helper.return_gc_info + helper.parent_offset 开始按 §3.2 扫活动栈
   - globals/constants/extra-roots/context 固定 value 字段
   - S4 continuation/prompt/mark/winder 图（同一帧扫描算法）
4. Cheney 扫描 to-space：
   scan = to_start; while scan < to_ap:
     obj = scan; header = mem[obj];
     size = header[63:40]; type = header[39:16];
     desc = ctx.type_desc_table[type];
     按 type_desc/object_layout 扫描 value/ptr 槽并 copy_or_forward;
     scan += size;
5. 交换空间：
   ctx.from-start <-> ctx.to-start; ctx.from-end <-> ctx.to-end;
   R-ap = to_ap; R-lim = 新 from-end; ctx.gc-count += 1
6. 按请求 size 在新 from-space bump 分配，返回对象指针
```

### 7.4 `copy_or_forward`

```text
copy_or_forward(value):
  tag = value & 7
  if tag in 1..4: return value
  if tag in 5..7: fatal invalid-tag
  addr = value                     ; tag == 0

  if addr in [from_start, from_end):
      h = mem[addr]
      if h & 1: return h - 1       ; forwarding marker
      size = h >> 40
      new  = to_ap
      assert new + size <= to_end else fatal alloc-exhausted
      to_ap += size
      memcpy(new, addr, size)
      mem[addr] = new | 1
      return new

  if addr in [to_start, to_end):
      return value

  fatal heap-corrupt
```

- forwarding marker 低 3 位 `001` 仅出现在 GC 期间 from-space header；旧空间
  下一轮 GC 被覆写，无需清理；
- 所有根/对象字段扫描共用同一 copy_or_forward，保证对象只复制一次；
- 静态常量策略：含指针常量物化到 heap 并登记在 constants root 表；rodata 只放
  raw 数据/描述符/纯 immediate；后续若要支持 rodata 静态对象，再在 ctx 登记
  静态对象区间。

---

## 8. 对象扫描

- `value` 槽逐字读 tag 判定；`ptr` 槽无条件处理；raw 数据/bytes 跳过；
- `utf-string`/`utf-string-zero`/`bytevector` 不扫描；
- `pair`: `(0,2)`；
- `symbol`: name 槽 `(0,1)`；
- `closure`: payload word 1 (`+16`) 起 `n-free` 个 value；
- `vector`: payload word 0 起 `(size-8)/8`；
- `box`: 1 个 value；
- `record`: payload 全 value，或未来按 `object_layout` bitvector 扫 boxed 槽；
- `continuation`/`prompt`/`segment`/`winder`/`mark`: S4 显式扫描；冻结段按 §6.3；
- `segment`: immobile，不复制；先扫段头 GC 字段与帧槽（或作为 continuation 图
  的一部分单独处理）；
- 未知/非法 type 或 descriptor 走 fatal heap-corrupt。

---

## 9. metadata 自检与确定时间约束

### 9.1 编译期/单元测试校验

- 每个 `gc_info` 指针必须 8B 对齐、位于 rodata metadata 区；
- `live_mask` 字数必须等于 `ceil(frame_layout.slot_count/64)`；
- `live_mask` 置位槽在 `frame_layout` 中必须是 `value` 或 `ptr`（不得是 raw）；
- `gc_info.frame_layout_ptr` 与对应函数 `code_desc.frame_layout_ptr` 一致；
- 每个 call/alloc/capture safepoint 必须有唯一 `gc_info`；
- frame header 24B、slot 偏移 `24+8*i`、frame size 16B 对齐；
- metadata version 与 `ctx.metadata_version` 一致。

### 9.2 运行时扫描复杂度

- 每帧 metadata 访问：固定 2 次 load（`live_mask_ptr` / `frame_layout_ptr`）；
- 每帧扫描：固定读取 `slot_count` 范围内的 mask word，按槽 class 扫描；
- **不得包含任何按函数数量/站点数量变化的查找或遍历**；
- helper 内部子程序调用深度固定，不得递归扫描。

---

## 10. 验收与压力测试

1. **强制小半空间**：`current-scheme-semispace-bytes` 设为极小（如 8/16/64 KiB），
   运行分配循环触发多次 GC，结果正确；
2. **存活对象图**：pair 链/嵌套 closure/box 计数器/closure 捕获 pair 跨多次 GC
   值不变、引用更新；
3. **分段栈 + GC**：深递归跨多个段触发 GC，跨段调用者帧 metadata 正确；
4. **多模块/全局/常量 root**：模块 init 创建对象/global 跨 GC 存活；
5. **高寄存器压力**：alloc slow path 保存 live 寄存器到 save 槽，GC 后恢复并
   继续初始化；
6. **尾调用**：尾递归/不同 arity/staging 重叠/尾调用 overflow/underflow 后 GC
   扫描当前复用帧与 caller 均正确；
7. **metadata 负例**：非法 tag/非法堆指针/分配耗尽分别走明确 fatal；
8. **确定性**：同一程序/同一半空间/分配模式生成相同 metadata 与结果；
9. **O(1) metadata 契约单元测试**：
   - 检查 frame header 第 3 字就是 `gc_info` 指针；
   - 检查 `gc_info` 直接含 `live_mask_ptr` / `frame_layout_ptr`；
   - 检查生成代码中 GC 路径不引用 code table/code-map 查找。

---

## 11. v1 → v2 迁移记录（已完成）

早期没有提交的 v1 临时实现使用 16B frame header + `code_table` + `code_map`
按 PC 查找；以下迁移项已按本文件完成：

1. **ABI 常量**（`compiler/abi/scheme.rkt` / docs）
   - scheme 帧头 24B 常量必须与 rt 分离（rt 保持 `abi-frame-header-bytes = 16`）：
     在 `abi/scheme.rkt` 新增 scheme 侧常量（如 `abi-scheme-frame-header-bytes = 24`、
     `abi-scheme-frame-return-gc-info-offset = 16`），并让 scheme emitter/frame
     辅助使用它；
   - 新增 `abi-gc-info-bytes = 48` 及字段偏移；
   - `frame-layout` 升级为 112B（补 slot_count/class_bitmap_ptr）；
   - `code_desc` 改为 64B 新字段序（移除 code-map pointer）；
   - `type_desc` 升级为 56B + `object_layout`；
   - `ctx+112 type_desc_table`、`ctx+120 metadata_version`；
   - 保留 fatal 退出码约定。
2. **metadata 发射**
   - emitter/assign 为每个 safepoint 发射 `gc_info` + `live_mask` rodata；
   - 删除 GC 依赖的 `code_table` / `code_map` 生成（可保留独立 debug 表，但不能
     进入 GC 路径）；
   - 新 frame_layout/type_desc/object_layout rich-data。
3. **emitter**
   - call/call-direct 建帧写入 `return_gc_info`；
   - alloc slow stub 24B helper frame 写 `return_gc_info`；
   - 尾调用保持 header；overflow 建帧/复制 `return_gc_info`；
   - boot/sentinel frame 初始化 24B header；
   - 更新 frame/param/slot 偏移与 frame size 计算。
4. **GC runtime**
   - `runtime/srt/*.srt`（srt 模块，独立 reader/身份 + srt 自有 24B frame
     布局/emitter 编译）经普通 scheme 直调接收 `(size, caller_sfp, gc_info,
     caller_seg, ctx)`，从显式 gc_info 开始扫栈，不扫描 srt 帧，不再查
     code table/code map；
   - 每帧读取 `frame.return_gc_info` 推进；
   - 跨段/continuation 按 §6 使用 header 指针；
   - scheme emitter 负责 alloc slow-stub 的 24B scheme helper frame/overflow
     协议，`srt/compile.rkt` 负责 srt artifact 元数据/静态栈预算与 asm 合并；
     emitter 不再生成 GC 算法汇编。
5. **测试**
   - 更新现有 QEMU/GC/压力测试；
   - 新增 metadata 结构/O(1) 契约测试与 negative metadata 测试；
   - 保留并更新确定性 image 测试。
6. **文档**
   - 同步 `design/scheme-abi.md`、`design/scheme-backend.md`、
     `design/scheme-compiler.md`、`design/scheme-world.md`、README。
