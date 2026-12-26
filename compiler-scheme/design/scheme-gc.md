# scheme GC、栈与延续设计（编译器固定 ABI）

> 相关：`design/scheme-abi.md`（值/对象/帧/栈/延续 ABI）、
> `design/scheme-compiler.md`、`design/scheme-backend.md`、`design/scheme-srt.md`。
>
> 原则：**值布局、对象布局、帧布局、栈布局和 GC metadata 全部由 scheme 编译器确定，
> 是单一 ABI，不做外部布局定义、provider、profile 或 metadata 版本协商。**
> 编译器和运行时一起生成、一起测试；参考 Mezzano/Loko 的是 GC 的存活点、根集、
> 精确栈扫描、对象描述和复制式回收机制。

## 0. 结论与取舍

当前编译器的方向基本正确，不需要重写：

- **值布局**保留当前 Chez 风格：低 3 位 tag + 8B 对象头（size/type/gc/flags）；
- **帧布局**保留当前编译器固定布局：24B frame header + tagged value 槽；
- **存活分析**由编译器在 Core/LIR 上完成：每个 safepoint 得到精确的 live value 集合；
- **根集**由编译器生成的 stack map + runtime 具名根组成，布局无关的是“哪些值存活”，
  物化到帧槽由编译器分配阶段完成；
- **精确扫描**只看 live 槽和对象 type-desc，不猜地址、不做 conservative 堆扫描；
- **复制式 GC**采用 Loko 风格的单代 semispace stop-and-copy（Cheney）；
- **栈/延续**沿用分段活动栈 + 堆上不可变快照（Loko 风格栈复制/恢复）；
- **GC/运行时栈独立**：srt helper（GC、capture、restore、abort、apply）运行在固定 runtime/GC stack，
  不与 scheme 程序活动栈混用；GC 通过显式 caller 参数扫描 scheme 栈；
- **Mezzano 吸收的是**：每个代码位置都有精确栈 layout/liveness 元数据、对象按类型/布局
  精确扫描、根来源显式枚举、GC 与编译器 metadata 强绑定；
- **不引入** Mezzano 当前的多区/分代/写屏障/card table，也不引入 Loko 的 PC-keyed
  查找；这些是后续策略层扩展，不是当前 ABI 的前提。

核心不变量：

1. 编译器是值布局、对象布局、帧布局、metadata 格式的唯一来源；
2. safepoint 上所有仍存活的 scheme 值都在被 `live_mask` 标记的帧槽中，
   寄存器不承载 GC root；
3. 对象字段按 type-desc / object layout 精确扫描，raw 永不扫描；
4. 半初始化对象在 header/字段写完前不可被 GC 观察；
5. metadata 放 rodata，不随 activation/snapshot 复制，不做版本检查；
6. 根扫描顺序、Cheney 队列顺序固定，结果确定可复现。

---

## 1. 参考映射（Mezzano / Loko）

| 机制 | Loko | Mezzano | 本方案 |
|---|---|---|---|
| 存活分析 | 编译器生成 live mask，编码到返回地址后的 NOP | 编译器为每个 PC/返回点生成压缩 GC metadata | 编译器生成 per-site `live_mask`；帧头 `return_gc_info` 直接 O(1) 指向 |
| 栈 metadata 获取 | 返回地址 + code 内 NOP | 返回地址查函数 metadata 表 | 帧头 `return_gc_info` 直接携带，无 PC 查找 |
| 栈根扫描 | cleanup-stack 清 dead slot 后扫 live 区 | 按 PC layout 位图扫描栈槽/寄存器 | 按 `live_mask` 只扫存活 value 槽；寄存器不在 safepoint 保活 |
| 寄存器根 | 寄存器保存区 + 栈 | 固定寄存器角色 + 中断帧 | **fully-spilled**：safepoint 无寄存器 root，简化 root 集 |
| 堆对象 | 低 tag + box header/seek mark 自描述 | 对象头 tag + type/layout 描述 | 低 3 位 tag + 8B 对象头 + type-desc/bitmap |
| 回收 | 双 semispace Cheney | 多区/分代/复制/标记 | 先做单代 semispace Cheney |
| 栈/延续 | 整个栈复制到堆 box，恢复复制回栈 | 线程栈 + 帧 metadata + NLX | 分段活动栈不可搬；continuation 为不可变堆快照 |
| 根来源 | process vector + 栈 + 寄存器 | 线程对象/寄存器/栈/全局 | 显式 active stack chain + globals/constants/context/runtime roots |

关键判断：

- **不要照搬 Mezzano/Loko 的返回地址查表**：当前帧头 `return_gc_info` 已经实现
  O(1) 元数据访问，且 segmented stack / snapshot 都需要显式 `gc_info`；保留现状更简单、
  更确定。
- **不要照搬 Mezzano 的分代/多区 ABI**：当前只需要把精确栈扫描、根覆盖、对象扫描和
  延续扫描做完整；分代/weak/finalizer 以后在 runtime 内部扩展，不改变本 ABI 的核心帧/值
  布局。
- **要吸收 Loko 的 dead-slot 纪律**：虽然 `live_mask` 已经保证 dead slot 不被扫描，
  但捕获/恢复/栈清理路径应尽量不留过期指针；正确性依靠 mask，卫生清理可作为实现细节。
- **要吸收 Mezzano 的 metadata 纪律**：每个 safepoint 的 stack map 必须由编译器直接从
  存活分析生成，不在运行时推导，不靠保守猜测。

---

## 2. 值、对象与类型描述（编译器固定）

### 2.1 值表示

保持当前 `abi/scheme.rkt` 的 Chez 风格编码：

```text
tag 000  heap pointer，指向 8B 对齐对象头
tag 001  fixnum
tag 010  char
tag 011  immediate (#f/#t/'()/eof/undefined/unspecified/tombstone)
tag 100  foreign pointer（不追踪、不搬移）
101..111 保留，GC 见到即致命错误
```

- 所有 scheme 值都是 tagged word；
- raw 地址、返回地址、metadata 指针、size/offset 只在帧头/raw 槽/runtime 寄存器；
- scheme 帧槽统一为 `value` 类：GC 读 tag，`000` 按堆指针追踪，`001/010/011/100` 跳过，
  保留 tag trap。不需要 `ptr`/`raw`/`value` 三窗口布局。

### 2.2 对象头

保持 8B header：

```text
[63:40] size  24 位，总字节数（含 header）
[39:16] type  24 位，类型码
[15:8]  gc    8 位，保留给 GC 内部位
[7:3]   flags immutable/weak/... 保留
[2:0]   000
```

- 内置类型码和字段布局固定由 `abi/scheme.rkt` 定义，不再加类型描述版本号；
- `type-desc` 是编译器生成的只读表项，只描述扫描方式：
  - 固定窗口：`ptr_off` + `n_ptr`；
  - 动态窗口：`closure` 从 `+16` 起的 free 槽、`vector` 按 size 推导；
  - 无指针：string / bytevector；
  - 混合布局：可选的字段 bitmap（字段数 + bitmap 指针），用于未来 raw/value 混合的
    内置或 record 类型；
  - 显式类型：continuation / snapshot / prompt / winder / mark / values 等由 runtime
    显式扫描器处理，type-desc 记录 kind 并路由到对应扫描器；type_desc_table 必须按
    `type_code-1` 连续索引，未实现的保留类型码放置占位 descriptor。
- GC 按对象头的 type 在 `ctx.type_desc_table` 中取 descriptor，不按堆地址猜字段；
- `abi-type-descriptors` 已覆盖内置普通对象与 continuation/prompt/stack-snapshot/winder/mark/
  values/mark-set 等显式类型（并为保留 type code 15..19 提供占位 descriptor 保持表连续）；
  GC 按 kind 路由到显式扫描器：continuation/snapshot 链扫描、prompt（+8..+48 六个 value
  槽）、winder（before/after/parent/origin 四个 value 槽，跳过 raw depth）、mark（key/val/
  next）、values/mark-set（+16..size 全 payload value 槽，共用 kind=values scanner）均已实现；
- continuation marks 是 frame-indexed，不放在 continuation 对象或 context 动态根中；
  S4.2 已落地 per-frame `mark_map`/`frame_id` 隐藏槽（参数槽之后）：
  `mark_map` 是每个 safepoint live_mask 固定置位的 value root，GC 搬移时更新活动帧与
  snapshot 帧中的指针；`frame_id` 为 interned symbol id 立即数不扫描；`gc_info+32` 记录
  `aux_slot_base=nparams`。

### 2.3 分配与半初始化

- fast path：`ap + size <= lim`，在 `obj = ap` 写 header 和字段，最后才推进 `ap`；
- slow path：进入 per-site alloc stub，保存 safepoint 活寄存器到帧槽，构造 24B helper 帧
  调用 `sc_gc_alloc_raw`；GC 完成后返回新对象地址，stub 重装 `ap/lim`，再走共同初始化序列；
- 初始化完成前对象不被任何 root/snapshot/全局槽引用，也不会被 Cheney 扫描到。

---

## 3. 帧、Safepoint 与前缀分析（编译器固定）

### 3.1 帧布局

保留当前 24B header：

```text
frame+0   return_pc        raw  返回 caller 的 PC/code label
frame+8   parent_offset    raw  caller 帧相对 seg 的偏移；0 = 本段最老帧/跨段边界
frame+16  return_gc_info   raw  caller 在 return_pc 处的 gc_info 指针
frame+24  slot 0 ...            帧槽，全部是 tagged value
```

- `slot i = frame + 24 + 8*i`；
- `frame_size = align16(24 + 8*slot_count)`；
- 帧头全 raw，不进入扫描；
- 尾调用复用当前帧时保留 `return_pc/parent_offset/return_gc_info`；
- metadata 在 rodata，不复制到栈或 snapshot。

### 3.2 存活点与 live 分析

存活点是编译期语义决定的：

1. `call`/`call-direct` 的返回点；
2. `box-alloc`/`obj-alloc`/`closure-alloc` 的 slow stub 返回点；
3. continuation capture/resume 恢复点；
4. 显式 polling / interrupt / FFI 边界（需要时）。

编译器在 LIR 上做逆向数据流：

- 每个指令/terminator 有 `uses/defs`；
- 逆向 fixpoint 得到 block live-in/live-out，再逐 item 得到 live-in/live-out；
- safepoint site 的 live 集合按精确语义得到：
  - call 返回点：`live-out(site) - defs(site)`（返回值在 `rv`，由 caller 在返回后立即写入结果位置）；
  - alloc slow stub：返回后还会读取的初始化源操作数必须仍存活，因此 site live 集合显式包含
    这些 source operands（不要依赖隐式的 live-out）；
- live 集合是抽象 vreg 集合，与堆/对象/栈布局无关；
- L5 pcode home allocation 把 safepoint 的 live pvreg 全部强制为 slot home：
  - `pcall*`/`psafepoint` 是 pcode barrier，其 live-out 中所有 pvreg 都落帧槽；
  - slot offset 在固定 home 池内按 pcode 干涉图分配/复用；
  - 得到每个 site 的 `live-slots`（帧槽索引集合）；
- `live-slots` 生成 rodata `live_mask` 位图；位 i 对应 slot i，只标记 live value 槽。

保留 fully-spilled 规则：

- 任何可能触发 GC 的 safepoint 上，所有 live value 都落在帧槽；
- 寄存器不进入 GC root 集，也不需要 per-site save-map；
- 这样无需扫描寄存器、无需寄存器 root 描述，也无需区分 callee-save 根。

### 3.3 元数据形状（当前即可，去掉版本/复杂布局）

`gc_info` 48B + `frame_layout` 112B 中的类窗口/bitmap 已经冗余，因为 scheme 帧槽
全部是 value。当前实现采用简化形状：

```text
gc_info (48B, per safepoint, rodata):
  +0  live_mask_ptr   ; -> live_mask words
  +8  slot_count      ; 当前帧槽数量（live_mask 有效位范围）
  +16 site_kind       ; call / alloc / capture / prompt-boundary / ...
  +24 resume_pc       ; 恢复/调试标签（不参与 GC 定位）
  +32 aux_slot_base   ; = nparams：定位 frame 隐藏 mark_map/frame_id 槽
  +40 reserved

live_mask:
  b64 word[ceil(slot_count / 64)]   ; bit i = slot i 是否扫描
```

- 扫描当前帧：入口参数/`resume_gc_info` 给 `gc_info`，遍历 live_mask 中置位的 slot，
  读 tag 并 `copy-or-forward` 写回；
- 推进到 caller：`next_info = frame[return_gc_info]`、`next_off = frame[parent_offset]`；
- 不需要 `frame_layout` 的 ptr/raw/value 窗口、`class_bitmap`；
- 不保留 `metadata_version`、`gc_info_version`、`type_desc_version` 等版本字段；
  编译器和 runtime 同源生成，发现不一致是编译/链接错误，不是运行时协商；
- `code-desc` 只保留调用约定所需信息（entry、frame_size、nparam、param_slots、debug name），
  不承担 GC 热路径查找。

---

## 4. 根集（编译器 stack map + 具名 runtime 根）

根集判定本身在编译器侧由“safepoint live 集合”决定；runtime 只按生成的 metadata 和
显式根表扫描。

根扫描顺序固定：

1. **活动栈链**：从 GC 入口显式参数 `(caller_seg, caller_sfp, gc_info)` 沿帧链扫描，
   跨段通过活动段 `link` 和 `ur.parent_sfp` 回溯；活动段在 arena 中不搬移，槽内堆指针原地更新；
2. **globals**：`[ctx.globals_start, ctx.globals_end)`；
3. **constants**：`[ctx.constants_start, ctx.constants_end)`；
4. **extra roots**：`[ctx.extra_roots_start, ctx.extra_roots_end)`；
5. **runtime roots**：`[ctx.runtime_roots_start, ctx.runtime_roots_end)`；
   供 srt helper / FFI wrapper 临时持有的堆引用压栈使用；未用槽填 immediate undefined；
6. **context value 根**：`symbol_table`、`current_exception`、`current_parameters`、
   `current_prompt`、`current_winders`、`reserved_root`；marks 不在 context 根中；
7. **continuation/snapshot 链**：由 continuation 对象显式扫描器继续；
8. **Cheney 队列扫描**普通堆对象图。

约束：

- 任何 srt/runtime helper 若跨可能触发 GC 的调用持有堆引用，必须放入 scheme frame 的
  live 槽或 `ctx.runtime_roots`；srt 帧本身不扫描；
- 不存在隐藏的线程/寄存器根：单 hart 裸机下当前活动栈由显式入口参数给出，safepoint
  上所有 scheme live 值已物化到帧槽；
- globals/constants/extra/runtime roots 的槽都是 tagged value 槽；
- 根范围和扫描顺序固定，不随分配次数/对象数量变化。

---

## 5. 对象扫描与 Cheney 复制

### 5.1 copy-or-forward

```text
copy_or_forward(value):
  tag = value & 7
  tag 1..4 -> return value
  tag 5..7 -> fatal invalid-tag
  addr = value
  if addr in to-space: return value          ; 已复制
  if addr outside from-space: fatal heap-corrupt
  header = mem[addr]
  if header & 1: return header - 1           ; forwarding marker
  size = header >> size-shift
  if to_ap + size > to_end: fatal alloc-exhausted
  new = to_ap; to_ap += size
  copy size bytes
  mem[addr] = new | 1
  return new
```

- 转发只用对象头最低位标记（header 低 3 位 tag 恒 0，bit0 空闲）；
- from-space 整块废弃，不恢复 forwarding；
- 对象 size 包含 8B header，按 8B 对齐；超过 semispace 容量走 `alloc-exhausted`。

### 5.2 对象扫描

- 按 header type 查 `type-desc`：
  - 普通固定窗口：扫描 `payload + ptr_off*8` 起 `n_ptr` 个 value 槽；
  - 动态窗口：`vector` 扫描 `(size-8)/8` 个 value；`closure` 从 `+16` 扫描到对象尾；
  - 无指针：string/bytevector 直接跳过；
  - 混合布局：按 bitmap 扫描；
  - 显式类型：continuation/snapshot/prompt/winder/mark/values 等走显式扫描器；
- 每个被扫描的 value 槽执行 `copy-or-forward` 并写回；
- raw 字段/返回地址/metadata 指针永不进入扫描窗口；
- 扫描对象类型/指针窗口非法直接 fatal `heap-corrupt`。

### 5.3 GC 流程

- GC 只在分配 slow path 触发；入口为 `sc_gc_alloc_raw(size, caller_sfp, gc_info,
  caller_seg, ctx)`；
- GC 在独立 runtime/GC stack 上运行，不占用/不混入 scheme 活动栈；runtime/srt 帧不扫描；
- 步骤：
  1. 读 ctx 的 from/to 区间，清空 to-space bump；
  2. 按固定顺序扫描全部根；
  3. Cheney 扫描 to-space，从 `to_start` 到 `to_ap` 按对象 size 推进；
  4. 交换 from/to，写回 ctx，`gc_count += 1`；
  5. 在新 from 空间为请求对象预留 size，返回地址；stub 重装 `ap/lim` 并完成初始化；
- 无分代、无写屏障、无 remembered set（单代 Cheney 的前提）。

---

## 6. 分段栈、快照与 continuation

> S4 完整定界延续目标设计（prompt/winder/mark 显式 scanner、动态状态字段、
> prompt barrier 与 composable slice）见 `design/scheme-continuation.md`。

### 6.1 活动段

- 活动段位于固定 stack arena，不是堆对象，不搬移；
- 64B raw header + 帧区；`link`/`ur.ret-addr`/`ur.parent-sfp` 都是 raw；
- 帧内 `parent_offset`、`ur.parent_sfp` 是相对段基址偏移；
- overflow 从 arena free list 优先取空闲段，否则 bump 新段；underflow/abort/resume 后整段
  回收进 free list 复用；free next 存段头 reserved 字（+56）；
- GC 只更新帧槽里的堆指针，不改段/帧地址；free list 段不属于 active chain，GC 不扫描。

### 6.2 快照与 continuation

- continuation 是普通可搬堆对象，持有 `top_snapshot`、`top_sfp_offset`、
  `resume_pc`、`resume_gc_info` 及控制状态 value 字段；
- `stack-snapshot` 是 64B 固定头 + 帧区的堆对象，头部字段与活动段对齐，
  `link` 是父 snapshot 的 value 指针（0 为链底）；
- 捕获只在 safepoint 发生：逐段复制 `[64, used)` 帧区到 snapshot；边界段把边界帧
  `parent_offset` 置 0；原活动栈不改；active 与 snapshot 不共享任何字节；
- 恢复：在独立 runtime/GC stack 上运行 restore；先回收旧活动链的 arena 段，再从 free list/
  新段分配等量活动段，复制 snapshot 帧区并重建段 `link`；bottom snapshot 恢复进静态 boot
  段；snapshot 不变，multi-shot 每次得到独立活动栈，不与 snapshot 共享字节；
- 扫描 continuation 时：
  1. `copy-or-forward` `top_snapshot`；
  2. 扫描 continuation 自身 value 字段；
  3. 从 `top_snapshot + top_sfp_offset` 开始，用 `resume_gc_info` 和帧头
     `return_gc_info` 按同样的 `live_mask` 规则扫描各帧 value 槽；
  4. 跨段通过 `snapshot.link`（value，需更新）和 `snapshot.ur.parent_sfp` 进入父 snapshot；
  5. 遇到 `flags.bottom` 或 delimited slice 的 `abi-snapshot-flag-cut` 时停止，不沿
     link 越界扫描 boundary 以下帧；队列中遇到 stack-snapshot 不重复扫描帧区；
  6. delimited capture 的相对 prompt/winder 克隆链是普通 prompt/winder 堆对象，由对应
     显式 scanner 扫描；prompt barrier frame 的 slot0 由 slot_count=1 的
     `prompt-boundary` gc_info 作为 value root 扫描；
- continuation 的动态状态尾部字段（+48..+72，当前保存 prompt_chain/winders/boundary_tag/
  reserved_state）按普通 value 槽扫描；
- 快照对 mutator 只读；GC 只更新其中指针槽和 `link`。

---

## 7. 编译器/运行时当前要做的具体修改

不需要换掉值/帧布局，不需要做 provider/版本系统；按以下顺序补齐/收紧当前实现：

1. **稳定 compiler-owned ABI**
   - 删除 metadata version 字段/运行时检查：`abi-gc-info-version`、`abi-type-desc-version`、
     `abi-object-layout-version`、`ctx.metadata_version` 及 `flags/version` 打包；
   - 保留 `abi/scheme.rkt` 作为唯一常量来源；不做外部布局/profile。

2. **简化 GC metadata**
   - 去掉 `frame_layout` 的 raw/ptr/value 三窗口与 `class_bitmap`（所有帧槽都是 value）；
   - `gc_info` 简化为 `live_mask_ptr + slot_count + site_kind(+resume_pc)`；
   - `live_mask` 直接从 L5 后的 `safepoint-live-slots` 生成；扫描按置位 bit 遍历槽；
   - 清理已废弃的 code_table/code_map 遗留函数和测试期望，只保留 code-desc 的调用约定字段。

3. **把 safepoint live 集合定义干净**
   - 在 analyzer/liveness 层显式定义每个 site 的 live 集合（call 用 live-out；
     alloc 显式包含 slow stub 返回后初始化需要的 source operands）；
   - analyzer/liveness 固定 site 语义；L5 home allocation 只按 pcode barrier/
     safepoint 做 pvreg -> register/slot home 映射；最终 metadata 从最终 slot
     分配生成 live-slot 集合；
   - 增加 host 测试验证 no-dead-root、no-missed-root、alloc 源操作数存活。

4. **补全根覆盖**
   - 在 `ctx` 增加 `runtime_roots_start/end` 固定字段，并在 GC 中按固定顺序扫描；
   - srt helper 持有堆引用且可能触发 GC 时必须使用 root 栈；
   - 确保 globals/constants/extra roots/context value 根与文档一致。

5. **补全类型与显式扫描器**
   - 给 `abi-type-descriptors` 补齐 continuation/stack-snapshot/prompt/winder/mark/values/
     mark-set 等类型路由；GC 中实现 continuation/snapshot 链扫描器；保留 type code 15..19
     的占位 descriptor 以保持 1-based 连续表；
   - 明确 record 全 value 扫描；若以后引入 raw/value 混合对象再用 compiler-generated
     field bitmap（不带版本）；
   - 新类型未实现扫描器时必须在编译期或明确 fatal 中发现，不能误扫。

6. **栈/延续落地（capture/resume + snapshot 扫描已实现）**
   - 按 §6 实现 capture/resume 和 snapshot 扫描；活动段不搬移，snapshot 可搬移；
   - scheme emitter 暴露底层 `%capture-continuation` / `%resume-continuation` /
     `%abort-to-prompt` / `%resume-delimited-continuation` / `%resume-composable-continuation`
     原语，srt 提供 `sc_stack_capture` / `sc_stack_restore` / `sc_stack_abort` /
     `sc_stack_apply`，segment `used` 由各建帧点、abort 截断与 apply 切点维护；
   - 测试覆盖：跨段栈、multi-shot resume、GC 在 snapshot 存活期间搬移堆对象并更新
     snapshot 帧槽/link、snapshot 不可达回收；prompt/winder/mark 显式 scanner 已落地并
     有 GC 覆盖；frame-hidden mark_map 槽按 value root 扫描；
   - 快照 cut 边界与 prompt barrier 已由 delimited capture 落地；abort 已通过
     `sc_stack_abort` 直接截断 barrier 并回收旧段；delimited/composable frame splice 已由
     `sc_stack_apply` 落地基础路径；`values` bundle 与 type 21 mark-set 显式 scanner
     （共用 values kind）以及 mark-set collection 的动态 size allocation safepoint（经
     `sc_gc_alloc_raw`）已落地并有 GC 压力测试。

7. **保持简单，不提前做 Mezzano 全功能 GC**
   - 当前单代 semispace 足够验证精确根集/存活分析/栈扫描/延续；
   - 以后若上分代：只需在 runtime 增加 remembered set/写屏障和额外根来源，编译器生成的
     safepoint live map 与对象 type-desc 不变；届时再扩展 ABI，不在现在引入版本或 profile。

---

## 8. 验收

- 同一源码、同一分配序列，GC 结果确定；
- 小 semispace 下反复 GC：pair/closure/box/vector/record/全局/深递归分段栈正确；
- 跨段返回/underflow 正确，arena 耗尽明确 fatal；
- continuation capture → 多次 resume，snapshot 字节不变、每次活动栈独立；
- snapshot 边界在段中间时扫描不越过边界，恢复后帧链正确；
- GC 搬移对象时，活动帧槽、snapshot 帧槽、`snapshot.link`、continuation 字段全部更新；
- dead slot 不保活、raw 槽不被误扫、非法 tag/堆指针/窗口走确定 fatal；
- srt helper 通过 runtime_roots 持有的堆引用在 GC 后仍有效。
