# 裸机 Scheme ABI（RV64）

> scheme 值与对象、帧、metadata、分段栈、延续和 FFI 的 ABI 规范。
> GC 算法与扫描契约见 `design/scheme-gc.md`；rt raw ABI 见 `design/rt-abi.md`；
> scheme 编译器见 `design/scheme-world.md` / `design/scheme-compiler.md`。

## 0. 已确认的决策

1. **目标**：RV64，裸机，单 hart 起步；RISC-V 标准扩展在 ABI 中一次定齐。
2. **值表示**：统一对象头 + 低 3 位 tag；精确 GC。
3. **控制**：支持完整定界延续（Racket 风格 prompt/abort/composable/call/cc/marks/winders）。
4. **模块类型**：`scheme`、`rt`；规范协议形式用 Racket 风格 `require`/`provide`；模块路径用列表路径。
5. **边界**：只允许 `scheme -> rt`，rt 不回调 scheme；scheme 包装层消费 `rt-interface`，按
   `design/rt-abi.md` 生成 raw 调用；不向 rt 传 scheme context/GC 状态，rt 调用不触发 scheme GC。
6. **相位**：沿用命名 phase（`runtime` / `syntax` / `meta-syntax`）。
7. **栈模型**：固定 arena 中的不可搬分段活动栈 + 堆分配的不可变 continuation 栈快照；
   **不共享**：捕获时复制成 snapshot，每次 resume 从 snapshot 复制到全新活动段；
   active 段与 snapshot 禁止共享字节。underflow/abort 后不再活跃的整段回收到 arena free list 复用。
   独立的固定 runtime/GC stack 专供 srt helper（GC、capture、restore、abort）运行，不与 scheme
   活动栈混用；scheme→srt 调用切换 `seg/sfp/slim` 到 runtime stack，返回再恢复。
8. **GC**：精确单代 semispace stop-and-copy；无分代/写屏障；GC 在独立 runtime/GC stack
   上运行，通过显式 `(caller_seg, caller_sfp, gc_info)` 扫描 scheme 活动栈。
9. **ABI 分离**：scheme 值/对象/GC/continuation/live-map/stack-snapshot 属于本文；
   rt raw 寄存器/帧/段调用骨架见 `design/rt-abi.md`；两套语义不共享内部 ABI。

---

## 1. RISC-V 目标 Profile

### 1.1 指令集基线

ABI 以 **RV64GC** 为完整基线：

```text
RV64I + M + A + F + D + C + Zicsr + Zifencei
```

- XLEN = 64，little-endian，32 个通用寄存器（`x0..x31`）；
- F/D 浮点寄存器文件登记在 ABI 中；第一版后端可不生成浮点指令，但不得假设不存在 FPR；
- `C` 只影响代码尺寸；B/V 等后续扩展按显式扩展登记，不得与固定寄存器角色/对齐冲突；
- CSR/trap/特权级入口由 boot/trap adapter 负责；scheme/rt ABI 不依赖机器 `sp/ra`。

### 1.2 对齐与字长

- 机器字 8 字节；scheme 值、堆指针、栈槽按 8 字节存放；
- 堆对象大小 8 字节对齐；scheme 帧大小与起始 16 字节对齐；
- 活动段大小 16 字节对齐（默认 64 KiB）；对象推荐 16 字节对齐；
- 非对齐访问不进入语言 ABI。

---

## 2. Scheme 机器与调用骨架

```text
scheme world : 动态类型、closure、GC、精确栈扫描、完整控制
rt world     : 独立静态 raw 语言；scheme 只通过包装层按 rt-abi 调用 rt 函数
```

scheme 维护自己的活动分段栈、GC 堆、栈 arena 和运行期状态；scheme 帧带精确 live-map；
跨世界调用按 scheme wrapper 规则保存现场并切换到 rt ABI。

### 2.1 固定寄存器角色（scheme）

| 物理寄存器 | 名 | scheme 语义 |
|---|---|---|
| `x0` | `zero` | 恒 0 |
| `x10` | `rv` | 单值返回寄存器 |
| `x22` | `ctx` | scheme 运行时 context |
| `x23` | `seg` | 当前活动段基址 |
| `x24` | `slim` | 当前段上限（`seg + limit`） |
| `x25` | `lim` | GC 堆分配上限 |
| `x26` | `ap` | GC 堆分配指针 |
| `x27` | `sfp` | 当前 scheme 帧基址 |

- 其余 GPR 均为 caller-clobbered scratch；没有 callee-saved scratch；
- 跨调用存活值由 caller 按 liveness 放入自己的帧槽；
- 机器 `sp`/`ra` 不属于 scheme 调用 ABI；仅 boot/trap/adapter 使用；
- scheme 进入 rt 前由 wrapper 保存固定角色和 scheme 栈状态到 scheme 侧稳定位置；
  rt 侧不读取 scheme context。

### 2.2 FPR/向量寄存器

F/D 寄存器登记为浮点寄存器文件；若使用 FPR 传递/保存浮点值，必须作为显式调用约定扩展
写入本文。V 向量寄存器仅在后续显式扩展时定义。

---

## 3. 值表示

64 位 tagged word，低 3 位 primary tag：

| 低 3 位 | 含义 | 编码 |
|---|---|---|
| `000` | 堆指针 | 指向对象头，8 字节对齐；可直接解引用 |
| `001` | fixnum | `(n << 3) | 1`，signed 61-bit |
| `010` | char | Unicode scalar 左移 3 位后置 `010` |
| `011` | 其它 immediate | `#f/#t/'()/eof/undefined/unspecified/tombstone` |
| `100` | foreign pointer | `addr | 100`；8 字节对齐且非 0；不追踪、不移动 |
| `101` | interned symbol id | `(id << 3) | 101`，61-bit 无符号符号编号；不追踪、按数字身份比较 |
| `110`–`111` | 保留 | 在 value/ptr 槽出现即堆损坏并 trap |

Immediate 固定编码：

```text
#f          =  3     #t          = 11     '()        = 19
eof         = 27     undefined   = 35     unspecified = 43
tombstone   = 51
fixnum 0    =  1     fixnum 1    =  9
symbol id 0 =  5     symbol id 1 = 13
```

规则：

- 所有 scheme 值都是 tagged word；value/ptr 槽不得出现未标记机器字；
- 代码地址、metadata 指针、返回地址、raw 整数/指针是 raw 机器字，只能出现在 raw 槽；
- `#f` 是 immediate，无 null 指针歧义；
- 外部 raw 指针用 tag `100`，与堆指针 tag `000` 严格区分；
- rt raw 值不要求符合 scheme tag；跨边界由 scheme wrapper 显式转换。

---

## 4. 对象头与类型布局

### 4.1 对象头（8 字节）

```text
[63:40] size    24 位，对象总字节数（含 8B header）
[39:16] type    24 位，类型码
[15:8]  gc      8 位，GC 内部状态位（mark/weak 等，保留）
[7:3]   flags   5 位  immutable | weak | ...
[2:0]   000     恒为 0
```

- 对象大小包含 8B header，按 8 字节对齐；24 位 size 上限约 16 MiB；
- 类型码 `1..31` 为内置类型；`32` 起按确定性声明顺序分配用户 `define-struct` 类型码；
- 每个类型码对应 rodata 的 `type-desc`：`kind`、`ptr-off`、`n-ptr`、调试名、可选
  `object_layout` 指针；字段偏移见 `compiler-scheme/abi/scheme.rkt`；
- GC 对普通对象按 `ptr-off/n-ptr` 窗口或 `object_layout` bitmap 扫描；
- 活动栈段不是堆对象，没有对象头；栈快照是堆对象（type=`stack-snapshot`）。

### 4.2 内置类型

| code | kind | 字段布局（从 +8 起） | GC 扫描 | 备注 |
|---|---|---|---|---|
| 1 | `pair` | `car, cdr` | `(0,2)` | 24B；可变 |
| 2 | `utf-string` | `len(b32), bytes...` | 无 | R7RS 可变字符串；字面量可用 flags 标 immutable |
| 3 | `utf-string-zero` | `bytes..., 0` | 无 | immutable；边界/常量用 |
| 4 | `symbol` | `name` | `(0,1)` | 预留（运行期符号现为 tag `101` interned id 立即数） |
| 5 | `vector` | `elems...` | `(0,n)` | 长度由 size 推导 |
| 6 | `bytevector` | `bytes...` | 无 | 可变 |
| 7 | `closure` | `code-desc(raw), free...` | `(1,n-free)` | closure 头 16B |
| 8 | `box` | `v` | `(0,1)` | 可变 |
| 9 | `continuation` | `flags/resume/top-snapshot/...` | 显式扫描 | 逻辑只读；可 multi-shot；可搬 |
| 10 | `prompt` | 见 §10 | 显式/按布局 | 可搬 |
| 11 | `stack-snapshot` | 64B 段头 + 帧区 | 显式快照链扫描 | **可搬堆对象** |
| 12 | `record` | 字段... | `(0,n)` | 用户 struct 独立类型码 |
| 13 | `winder` | 见 §10 | 显式扫描 | 动态 winder 链节点 |
| 14 | `mark` | `key,val,next` | 显式扫描 | frame mark map 节点 |
| 15..19 | `bignum`/`hash`/`hash-storage`/`case-closure`/`flonum` | 预留 | 占位 descriptor（0 字段） | 尚未分配；占位保证 `type_desc_table` 按 `type_code-1` 连续索引 |
| 20 | `values` | `count raw, values...` | 显式扫描 `+16..size` | 多值 bundle（size=16+8*count；`(values x)` 归一化为单值）；不视为普通单值 |
| 21 | `mark-set` | `count raw, key/val...` | 复用 values 显式扫描 `+16..size` | continuation mark set 普通单值对象（type 21，避免复用 values bundle） |

扩展类型（`winder`、`mark`、`bignum`、`hash`、`hash-storage`、`case-closure`、flonum 等）
按 type code 继续分配；不实现也不得复用其 type code。`abi-type-descriptors` 必须覆盖
`1..max-builtin-code` 的连续表项，因为 GC 用 `type_desc_table[type_code-1]` 直接索引。

说明：

- `string?` 对 `utf-string`/`utf-string-zero` 为真；R7RS 字符串支持 `string-set!`，
  字面量/常量字符串标记 immutable 并在写入时按错误路径处理；
- `record` 字段全为 tagged word；raw 字段不进入用户 record；
- `stack-snapshot` 不能按普通对象窗口扫描，必须按帧链显式扫描；活动栈段是 raw arena 内存，
  不是堆对象。

---

## 5. 槽分类与 safepoint 契约

### 5.1 三类槽

| 类 | GC 处理 | 用途 |
|---|---|---|
| `raw` | 永不扫描 | 返回地址、metadata 指针、rt 标量/addr/ptr、聚合存储 |
| `ptr` | 无条件按堆指针追踪 | 可证明只持堆指针的槽 |
| `value` | 读 tag，仅 `000` 时追踪 | 默认动态类型槽；`001/010/011/100` 跳过，`101..111` trap |

- 默认无法证明则用 `value`，不得为得到 `ptr/raw` 而装箱；
- rt 帧只有 raw 槽，不产生 GC 根；
- scheme 帧槽统一为 `value`（由 live_mask 决定哪些槽是根）；raw 只出现在帧头和独立 raw 结构，
  不进入 scheme 帧槽。

### 5.2 safepoint 契约

safepoint 只出现在：

1. 调用点（call/call-direct 返回点）；
2. 分配点（`box-alloc`/`obj-alloc`/`closure-alloc` 的 per-site slow stub）；
3. continuation capture/resume 恢复点；
4. 显式 polling/interrupt/FFI 边界。

铁律：

- **fully-spilled**：safepoint 上所有仍存活的 value/ptr 值必须位于被 `live_mask` 标记的
  帧槽/保存槽中；寄存器不承载 GC root，也不需要寄存器 live-map；
- `rv` 在返回边界由调用者立即读取，不跨调用保活；
- 建帧“栈检查 → 写 header/参数 → 推进 `sfp`”之间无 safepoint；
- srt/runtime helper 若持有堆引用并可能触发 GC，必须使用正常 scheme 帧的 live 槽或把引用
  放入 `ctx.runtime_roots`；
- GC 单帧 metadata 访问为 O(1) 固定访存：frame header 直接携带 `gc_info` 指针，
  禁止按 PC 查 code table/code-map。

---

## 6. 帧与 GC metadata

### 6.1 帧头与布局（24 字节）

```text
frame+0   return_pc        raw  返回 caller 的 PC/code label
frame+8   parent_offset    raw  caller 帧相对 seg 的偏移；0 = 本段最老帧/跨段边界
frame+16  return_gc_info   raw  caller 在 return_pc 处的 gc_info 指针
frame+24  slot 0 ...            帧槽
```

- `slot i = frame + 24 + 8*i`；
- `frame_size = align16(24 + 8*slot_count)`；
- caller 建帧，callee 不在入口调整 `sfp`；
- `return_pc`/`return_gc_info` 描述当前帧返回 caller 时的 caller 状态；
- 当前正在执行函数的 metadata 由 GC 入口保存的当前 safepoint `gc_info` 提供（活动栈）或
  `continuation.resume_gc_info` 提供（快照）；
- 尾调用复用当前帧时 `return_pc/parent_offset/return_gc_info` 保持不变；
- frame header 全 raw；帧间引用用段内偏移；metadata 在 rodata，不随 activation/snapshot 复制；
- 帧槽全为 value，根集合由当前 safepoint `gc_info.live_mask` 精确描述。

### 6.2 GC metadata

```text
gc_info (48B, per safepoint):
  +0   live_mask_ptr       ; -> live_mask words
  +8   slot_count          ; 当前帧槽数量（live_mask 有效位范围）
  +16  site_kind           ; call-return / alloc-slow-resume / capture / poll / ffi
  +24  resume_pc           ; site PC label（调试/恢复身份，不用于 GC 查找）
  +32  reserved
  +40  reserved

live_mask:
  b64 word[ceil(slot_count / 64)]
  ; bit i = frame slot i 是否 GC root；scheme 帧槽全为 value，raw 永不置位
```

- 每帧扫描固定读取 `gc_info+0/+8`，无搜索、无哈希、无 range lookup；
- site kind：call-return=1、alloc-slow-resume=2、continuation-capture=3、
  interrupt/polling=4、FFI-boundary=5、prompt-boundary=6；
- `live_mask` 可去重共享；只描述 GC roots，continuation 冻结整帧字节；
- 无 `frame_layout`、无 `class_bitmap`，无 metadata/type-desc version 字段；
- `gc_info`/`live_mask`/`type_desc`/`object_layout` 字段偏移以
  `compiler-scheme/abi/scheme.rkt` 为单一来源。

### 6.3 函数/对象描述符

```text
code_desc (64B, per function):
  +0   entry_pc
  +8   frame_size
  +16  nparam
  +24  param_slots_ptr
  +32  arity_flags      ; 0 = exact arity；1 = variadic（rest lambda）
  +40  min_nparam       ; variadic 最小总 nparam（含 hidden self）
  +48  name_ptr
  +56  reserved

type_desc (56B):
  +0   type_code
  +8   kind                ; 普通窗口/动态窗口或 explicit 类型路由
  +16  ptr_off
  +24  n_ptr
  +32  name_ptr
  +40  layout_ptr          ; 0 = 使用 ptr_off/n_ptr；非 0 -> object_layout
  +48  reserved

object_layout (24B):
  +0   reserved
  +8   field_count         ; payload word 数
  +16  bitmap_ptr          ; 每 word 1 bit 表示是否为 GC value/ptr
```

- `code_desc` 由 closure 动态调用和调试共享；只保留调用约定字段，不含 code-map/frame-layout；
  正常 closure `arity_flags=0` 且 `min_nparam=nparam`；variadic closure `nparam` 为固定
  布局总槽数（self + required + 8 extra-args + argc + rest），`arity_flags=1`、
  `min_nparam=1+required`；调用者检查动态/直接调用的 arity 范围，并写入 tagged argc 槽；
- `type_desc` 简单对象走 `ptr_off/n_ptr`；混合 boxed/unboxed 对象走 `object_layout`；
  explicit 类型（continuation/prompt/stack-snapshot/winder/mark 等）由运行时显式扫描器路由；
- 编译器与 runtime 同源生成，无 version 协商字段；ctx 只保存 `type_desc_table`。

### 6.4 栈回溯规则

- 活动栈：GC 入口使用显式 `(caller_seg, caller_sfp, gc_info)` 从当前 safepoint frame 开始；
  srt 帧不扫描；
- 快照：从 `continuation.resume_gc_info`、`top_snapshot`、`top_sfp_offset` 开始；
- 循环扫描 frame `F`：
  1. 用当前 `info` 读取 `live_mask_ptr`/`slot_count`；
  2. 按 mask 扫描 `F+24+8*slot` 中置位的 value 槽并 `copy-or-forward` 更新；
  3. `next_info = mem[F+return_gc_info]`、`next_off = mem[F+parent_offset]`；
  4. `next_off != 0`：`F = seg + next_off`；否则：
     - 活动段：`parent = seg.link`（raw arena 地址），`F = parent + seg.ur.parent_sfp`；
     - snapshot：`parent = seg.link`（value 堆指针，需更新），
       `F = parent + seg.ur.parent_sfp`；
  5. bottom/`next_info == 0` 结束；
- 每帧 metadata 固定 load，无 PC 查找；活动栈、跨段调用者帧、continuation snapshot 复用同一规则。

---

## 7. 分段栈与快照对象

### 7.1 活动段布局（64B raw header + 帧区）

```text
seg+0   link            raw arena 地址 -> 父活动段；0 = chain 结束
seg+8   reserved        raw = 0
seg+16  limit           raw b64：容量字节数
seg+24  used            raw b64：有效帧区最高水位相对 seg 的偏移（>=64）
seg+32  flags           raw b64：bit0 frozen | bit1 bottom | ...
seg+40  ur.ret-addr     raw code addr：跨段 underflow 返回地址
seg+48  ur.parent-sfp   raw b64：父段 caller frame 段内偏移
seg+56  reserved        raw = 0
seg+64  first frame     ; 24B frame header + slots；16B 对齐
```

- 活动段位于固定 stack arena，不是 GC 对象；`link` 是 raw arena 地址，GC 不更新；
- active 段从 arena free list 优先分配，无可用段时 bump；underflow/abort/resume 丢弃后
  整段回收进 free list 复用；段不搬移；
- 独立 runtime/GC stack 位于 arena 与 semispace heap 之间（`0x80600000..0x80610000`，
  64KiB），固定 helper frame base 在 +64；srt helper 静态调用链预算必须装入该栈，因此 srt
  内部调用不会走 scheme 的 overflow/underflow；helper 返回通过非零 sentinel parent offset
  回到 scheme stub，再恢复 scheme `seg/sfp/slim`；
- free list 复用段头的 reserved 字（`abi-segment-free-next-offset = 56`）存 next 指针，
  段被重新分配为 active 时清零；
- snapshot 与 active 段不共享字节（捕获复制、resume 复制），因此回收 dead segment 不需要
  引用计数，GC 不扫描 free list；静态 boot 段位于 arena 之外，永不进入 free list；
- `seg` 指向当前段，`slim = seg + limit`，`sfp` 指向当前帧；
- `ur` 记录跨段返回时恢复父段 caller 帧的位置；
- active 段每次 GC 由显式 caller 参数开始扫描，帧槽中的堆指针原地更新；active 与 snapshot
  禁止共享段。

### 7.2 快照布局（stack-snapshot，64B 固定头 + 帧区）

```text
snap+0  object header   ; type=stack-snapshot；可搬；size=对象实际字节数
snap+8  link            value ptr -> 父 snapshot；0 = chain 结束
snap+16 limit           raw b64：resume 容量提示
snap+24 used            raw b64：有效帧区末尾相对 snap 的偏移（>=64）
snap+32 flags           raw b64：bit0 frozen | bit1 bottom | ...
snap+40 ur.ret-addr     raw code addr
snap+48 ur.parent-sfp   raw b64：父 snapshot caller frame 段内偏移
snap+56 reserved        raw = 0
snap+64 first frame     ; 24B frame header + slots；16B 对齐
```

- snapshot 是普通可搬堆对象，逻辑内容对 mutator 只读；
- snapshot 与 active 段帧区都从 `+64` 开始，帧偏移相同：捕获/恢复不需改写帧内
  `parent_offset` 链；边界帧只需把 `parent_offset` 置 0；
- `link` 是唯一 GC 指针字段；`limit/used/flags/ur` 是 raw；
- `flags.bottom`（bit1）置位且 `link=0` 表示链底；最老帧 `parent_offset=0`；
- 捕获/恢复/扫描算法见 `design/scheme-gc.md §5`。

---

## 8. 调用、返回、尾调用与跨段

### 8.1 非尾调用（caller 建帧）

```text
1. 求值实参，结果放调用者 temp/home 槽
2. 取被调 code-desc（直接调用编译期已知；动态调用从 closure+8 读取）
3. arity 检查（动态/可变参数时）；直接已知 arity 可省略
4. 栈检查：sfp + self-frame-size + callee-frame-size <= slim
   不满足 -> stack overflow 路径（§8.4）
5. 建帧（24B header）：
   new = sfp + self-frame-size
   new[0]  = 返回地址（调用点 PC）
   new[1]  = sfp - seg
   new[2]  = gc_info_call_site
   参数槽 <- 从 temp/home 槽复制（slot i 位于 new + 24 + 8*i）
6. sfp = new; jump callee.entry
```

### 8.2 返回

```text
r = mem[sfp+0]
p = mem[sfp+1]
sfp = seg + p
if p == 0 and seg not bottom:
    -> underflow entry（§8.5）
jr r
```

- header 第 3 字 `return_gc_info` 只供 GC 扫描 caller 使用，返回本身不读它；
- 单值返回在 `rv`（`x10`）；
- closure 函数 hidden self 参数 slot 0，用户参数从 slot 1 起；正常 closure
  `code-desc.nparam = 1 + user-arity`；
- variadic closure（rest lambda，`abi-max-extra-args=8`）布局：
  ```text
  slot 0                      hidden self
  slot 1..required            required user params
  slot required+1..+8         extra args（user arg i 始终写入 slot 1+i）
  slot required+9             argc（tagged fixnum，总用户实参数）
  slot required+10            rest list（callee 入口按 argc 分支构造，最多 8 个元素）
  slot nparam                  hidden mark_map
  slot nparam+1                hidden frame_id
  ```
  其中 `nparam = required + 11`；extra args 超过 8 个走 runtime arity trap；
- 多值协议：单值直接 `rv`；多值用 type 20 `values` bundle（`+8` 为 raw payload count，
  `+16` 起为 payload values；`(values)` 为 count=0 bundle，`(values x)` 归一化为 `x`）。
  bundle 只在受信控制层内部（`(scheme control)`）和 `call-with-values`/handler/
  `dynamic-wind`/prompt 等专用边界传输；普通源语言单值上下文由编译器插入
  `%single-value` 检查：若结果为 values bundle 走 `abi-exit-result-arity = 20`。
  continuation 应用/abort handler/prompt handler 与普通返回一致交付 bundle，由
  `call-with-values`/handler 调用层按 count 解包；`(scheme control)` 是唯一豁免模块
  内部检查的受信 facade；
- 本 ABI 无 callee-saved scratch；跨调用存活值由 caller 放入帧槽。

### 8.3 尾调用

```text
; 检查目标帧大小：sfp + max(self-frame-size, target-frame-size) + staging <= slim
; 24B frame header：
;   return_pc / parent_offset / return_gc_info 全部保持不变
; 参数槽 <- 从 temp/home 槽或已有槽安全复制（重叠用 staging/安全顺序）
jmp target.entry
```

- 尾调用复用当前帧地址和 header；
- 目标函数内发生 GC 时，入口 `gc_info` 指向目标函数 safepoint metadata，扫描当前帧用目标
  layout/mask；推进到原 caller 用 frame header 的 `return_gc_info`；
- 参数复制必须处理源/目标重叠；
- rt 聚合参数/返回值按 rt ABI 处理，不引入 scheme 语义。

### 8.4 栈溢出

栈检查失败时进入 overflow 路径：

1. 该点必须满足 safepoint/fully-spilled；
2. 从 stack arena free list 优先取空闲段，否则 bump 分配新活动段 `S'`（不是堆对象，不触发 GC）；
3. 初始化 `S'` 段头：`limit=段容量`、`used=64`、`link = 当前 seg`、
   `flags=0`、`ur.ret-addr = 本应写入新帧的返回地址`、
   `ur.parent-sfp = sfp - seg`；
4. `seg = S'`、`slim = S' + limit`；
5. 按调用协议在新段首帧建 24B header：`return_pc = 返回地址`、
   `parent_offset = 0`、`return_gc_info = caller 调用点 gc_info`；复制参数，跳到被调入口；
6. 尾调用 overflow：把旧 frame header 的 `return_pc`/`return_gc_info` 复制到新段目标帧 header，
   `parent_offset=0`；`ur` 保留调用者位置；不再含存活帧的旧段回收进 free list；
7. arena 无可用段时走确定 fatal（`stack-overflow`/`alloc-exhausted`）。

### 8.5 段底 underflow

当 `p == 0` 且当前段非 bottom：

```text
old = seg
seg = mem[old+0]            ; link = 父活动段（raw arena 地址）
slim = seg + mem[seg+16]    ; limit
sfp = seg + mem[old+48]     ; ur.parent-sfp
jump mem[old+40]            ; ur.ret-addr
```

- 旧段已不在 active chain，回收进 arena free list 供后续分配复用；由于 snapshot 与 active
  段不共享字节，回收不需要额外引用计数；
- 跨段返回地址/`ur.ret-addr` 是静态 code 地址，不受 GC 影响。

---

## 9. 堆与 GC ABI 约定

- 堆为两个等大 semispace `from`/`to`；`R-ap`/`R-lim` 始终指向当前 from 空间；
- 对象指针仅按地址区间判定；forwarding 使用对象首字低 bit=1（`new_addr | 1`）；
- `value` 槽仅 tag `000` 且在堆区间时追踪；`ptr` 槽无条件追踪；tag `100`、`101`
  （foreign pointer / interned symbol id）不追踪；tag `110..111` fatal；
- GC 搬移对象后更新所有扫描到的堆指针槽；活动栈槽原地更新，活动段不搬移；
- continuation snapshot 由堆对象图和显式扫描器覆盖；无全局 continuation 表；
- GC 在独立 runtime/GC stack 上由 srt 显式入口运行；runtime/srt helper 帧不进入 scheme
  活动栈，也不被 GC 扫描；scheme 活动栈只通过显式 `(caller_seg, caller_sfp, gc_info)` 参数扫描；
- 算法、root 顺序、扫描规则见 `design/scheme-gc.md §6`；
- context 语义字段（160B）：堆区间、globals/constants/extra_roots/runtime_roots 区间、
  `symbol_table`/`current_exception`/`current_parameters`/`current_prompt`/
  `current_winders`/`reserved_root` value 根、`gc_count`、`type_desc_table`；偏移由
  `compiler-scheme/abi/scheme.rkt` 定义。`current_prompt` 位于 +136，
  `current_winders` 位于 +144，`reserved_root` 位于 +152；GC 与 continuation
  resume 同步保存/恢复 prompt/winder 动态状态。continuation marks 是 frame-indexed，
  不占 context 动态根。

---

## 10. 完整定界延续（scheme）

> 本节记录已落地/冻结的 ABI 与基本语义；S4 完整目标设计（动态状态三字段、
> prompt/winder/mark 对象、prompt barrier、切片/composable、call/cc、多值）
> 见 `design/scheme-continuation.md`。

控制语义对齐 Racket；底层暴露 prompt/abort/capture/resume/marks/winders 操作，由
runtime/prelude 组合出 `call/cc`、`call/ec` 等。

### 10.1 核心对象

- `continuation`（type 9）固定头（48B）+ 4 个动态状态 value 字段（当前 capture 80B）：

  ```text
  +0  object header
  +8  kind/flags                ; raw：call/cc/composable/escape/full/delimited flags
  +16 resume_pc                 ; raw code label
  +24 resume_gc_info            ; raw rodata ptr（顶部 frame safepoint gc_info）
  +32 top_snapshot              ; value heap ptr -> 顶部 stack-snapshot
  +40 top_sfp_offset            ; raw offset（顶部 frame 在 top_snapshot 内的偏移）
  +48 prompt_chain              ; value：slice 内相对 prompt 链
  +56 winders                   ; value：slice 内相对 winder 链
  +64 boundary_tag              ; value：定界 prompt tag；full 为 null
  +72 reserved_state            ; value：保留（当前 null）
  ```

  continuation 分配 80B；GC 按 +48..size 的尾部 value 字段扫描；full capture 写
  `full-boundary` flag 并把 `ctx.current_prompt/current_winders` 保存进对应字段，resume
  时写回；`abi-continuation-dynamic-state-offset = 48`、
  `abi-continuation-capture-bytes = 80`。marks 不在这里，随 snapshot 帧隐藏槽携带。

- `prompt`（type 10，size 64，已落地）：`tag(+8)`、`handler(+16)`、`parent(+24)`、
  `outer_k(+32)`、`entry_winders(+40)`、`reserved_value(+48)`、`boundary_flags raw(+56)`；
  `(scheme control)` 已迁移到 typed prompt 对象，GC `sc_gc_scan_prompt` 扫描六个 value 槽；
  没有 `entry_marks`（marks 是 frame-indexed）；
- `winder`（type 13，size 48）：`before(+8)/after(+16)/parent(+24)/origin(+32)` value 字段与
  raw `depth(+40)`；`origin` 让相对 clone 节点保留原动态 extent 身份；
- `mark`（type 14，size 32）：`key/val/next` value 字段；Racket continuation marks 按
  continuation frame 索引，目标实现把 per-frame mark map 放在帧隐藏 value 槽中（S4.2），
  不使用全局动态 extent 链；
- `stack-snapshot`（type 11）：不可变、可搬的栈快照链，见 §7.2；
- `values`（type 20，size=16+8*count）：`+8` raw count，`+16..size` 全 value payload 槽；
  GC `sc_gc_scan_values` 扫描 payload，`%values-count`/`%values-ref` 做边界检查；源语言
  单值上下文由 `%single-value` 检查拒绝 leak 的 bundle（exit 20）；
- `mark-set`（type 21，size=16+8*count）：与 values 同扫描布局（type-desc kind 复用
  values scanner），表示 mark set 普通单值对象；提供 `%mark-set?`/`%mark-set-count`/
  `%mark-set-ref`，不再把 mark set 伪装成 values bundle；
- root default prompt：编译器在默认模块初始化后以 `%run-under-root-prompt` 建立 default tag
  的 root prompt/barrier 包裹 `main`；`(scheme control)` 提供 handler=#f 默认 handler
  （接受单 thunk 并在同 tag prompt 下调用）、可选 prompt tag 与 mark set API；
- 所有对象字段按 GC 显式/type-desc 窗口标记 raw/value/ptr。

### 10.2 捕获（capture）

- 捕获点必须位于 safepoint，所有 live 值已 spill；
- 目标边界：full call/cc 为最老 bottom sentinel；delimited capture 为最近匹配 tag 的
  prompt barrier frame（32B，slot0=prompt；`abi-prompt-barrier-frame-bytes=32`、
  `abi-prompt-barrier-prompt-offset=24`），proc 帧 `return_gc_info` 使用
  `site_kind=prompt-boundary` 的 barrier gc_info（slot_count=1、slot0 live）；
- delimited slice 只复制 barrier 之上的帧（不包含 barrier 本身），最低被复制帧
  `parent_offset=0`；链底 snapshot `flags.bottom=0`、`flags.cut=abi-snapshot-flag-cut(4)`、
  `link=0`，`cut_sfp_offset(=+56)` 保存最低被复制帧偏移；GC 扫描遇到 cut flag 即停止；
- full capture 仍复制到 boot bottom sentinel，链底 snapshot 保留 `flags.bottom=1`、`link=0`；
- 把活动段有效帧区复制为新的 `stack-snapshot` 链（堆分配）；
- 不保留任何指向原活动段的指针，不与原活动段共享任何字节；原活动栈不修改；
- 填 continuation 的 `resume_pc`/`resume_gc_info`/`top_snapshot`/`top_sfp_offset`；
- snapshot 逻辑只读，mutator 之后不写；GC 搬移时更新其中指针槽/link；
- multi-shot：同一 continuation 可反复 resume，每次从 snapshot 复制到全新活动段。

### 10.3 恢复（resume）与 abort

- 恢复：restore helper 在独立 runtime/GC stack 上运行；先回收旧活动链上的 arena 段进
  free list（静态 boot 段保留），再从 `top_snapshot` 沿 `link` 取得各段 `used`/`limit`，
  从 arena free list/新段分配全新活动段链，复制 `[64, used)` 帧区、`limit/used/flags/ur`，
  重建 `link` 指向新活动段（不指向 snapshot，不与 snapshot 共享字节）；flags.bottom 的底
  snapshot 恢复进静态 boot 段，不再额外占用 arena 段；最后切换 `R-seg/R-slim/R-sfp` 到
  新链顶部与 `top_sfp_offset`，设返回寄存器值并跳到 `resume_pc`；
- 原 snapshot 和 continuation 一字节不改；每次 resume 独立；多 fiber/process 共享安全；
- 禁止把 snapshot 直接当活动栈使用；
- resume 不分配堆对象，不触发 GC；若实现需要临时堆对象，必须通过 `runtime_roots`/scheme
  live 槽保活；
- abort 到 prompt：按 winder 链执行必要的 `post`/`pre` 转移后，由 `sc_stack_abort` 在
  runtime stack 上沿帧 metadata 找最近匹配 tag 的 barrier，截断活动栈到该 barrier 的返回
  目标，回收其上 arena 段并收缩同段 `used`；barrier 在溢出段首帧时经段 underflow 记录
  返回父段。操作不分配、不触发 GC，之后在 prompt 外调用 handler；
- composable continuation：应用时与当前 continuation 组合，保留当前上下文继续点，恢复目标
  snapshot 切片并在边界返回时交付结果；
- non-composable（`call/cc`）：应用时中止当前上下文到目标 prompt 边界（不调用该 prompt 的
  abort handler），恢复捕获栈并交付值；`sc_stack_apply` 已实现 barrier/shared-frame cutoff
  与 slice frame splice 基础路径；
- composable splice：`sc_stack_apply` mode 1 保留调用者帧并将 slice 拼接到其父 frame，
  最低 slice 帧经 underflow 返回调用点；
- escape continuation（`call/ec`）：由 fresh prompt + abort 构造，不持有大段快照链。

### 10.4 不变量

- 捕获/恢复只在 safepoint/明确恢复点发生；活值在 live-mask 描述的帧槽中，寄存器不承载 root；
- 捕获的栈段只包含 scheme 帧；rt 不回调 scheme，故 continuation 中不出现 rt 帧；
- continuation/snapshot 是普通 GC 对象：不可达即由 GC 回收，无特殊 root 表、无 consumed 状态；
- snapshot 不可写；active 与 snapshot 链禁止共享段；multi-shot 每次 resume 复制；
- marks 随帧 hidden mark_map 槽复制/恢复/截断；`with-continuation-mark` 已按 Racket
  tail 替换/非 tail 独立 frame 语义实现，`%current-mark-set-first` 沿帧 metadata 查询；
- winder/prompt chain 以相对 slice 的链保存并在应用时拼接；`dynamic-wind` 正常路径与
  abort 的可重入 after/before 转移已落地；
- `call/cc` 在 Racket 语义下是按 prompt tag 定界、不可组合的 continuation；应用时删到当前
  最近同 tag prompt 或最近共享 continuation frame，再拼接捕获 slice，不调用 handler。

---

## 11. scheme → rt 调用（scheme 侧 FFI）

- 方向严格单向：`scheme -> rt`；rt 不得 `require` scheme，也不得回调 scheme 闭包；
- scheme 编译器消费 `rt-interface`（`design/rt-interface.md`）获取 rt 导出函数的 raw 参数/返回
  分类、参数槽偏移、frame-size、link-label、模块 init 依赖；
- scheme 侧 FFI/wrapper 负责：
  - scheme 值到 raw 参数的显式转换；
  - 对象跨边界只在受控 raw 指针/opaque word/复制到 rt 可访问内存方式下传递；
  - 保存 scheme 活动栈现场/固定寄存器/根；切换到 rt 栈/arena（如需要）；
  - 按 `design/rt-abi.md` 建帧并调用 `link-label`；
  - 返回时读 raw 结果、转换回 scheme 值、恢复 scheme 状态；
  - 按 rt-interface 的 init 依赖调用 rt 模块 init；
- rt 调用不触发 scheme GC；需要跨调用存活的 scheme 对象由 scheme pin/复制或生命周期策略保证；
  rt 帧 raw/no-scan；
- `rt-interface` 只描述 raw 调用 ABI；scheme 转换、wrapper 状态、根保存、生命周期属于 scheme 侧。

---

## 12. 模块全局、常量与镜像

- 每个 scheme 模块的值绑定分配全局槽：scheme 全局为 `value`（初始 `undefined` immediate）；
  rt 全局/模块 init 由 rt artifact/interface 描述；
- 模块初始化按 provider-first 拓扑顺序执行；scheme 模块隐藏 `#%module-init` 初始化非字面量
  全局与顶层表达式；
- `quote`/常量在初始化期物化到 heap，并在 constants root 表占 value 槽；常量池是 GC 根；
- scheme 镜像 section 至少区分：boot/scheme text、rodata（code-desc/param_slots/gc_info/
  live_mask/type-desc/object_layout/常量）、data、bss、scheme heap、stack arena；
  rt artifact/interface 的链接由 raw linker/image 处理；
- 所有镜像内地址引用由 linker 解析；生成结果确定、可打印、可复现；
- 第一版目标可先跑 QEMU `virt` 裸机镜像；固定地址/加载方式在 boot/平台文档确定。

---

## 13. ABI 单一来源与实现约束

- scheme ABI 常量（tag 编码、对象头位域、type code、槽 class、scheme frame header、
  code-desc、gc_info、live_mask、type-desc/object_layout、segment/snapshot/continuation、
  ctx/heap/stack arena/exit code）定义在 `compiler-scheme/abi/scheme.rkt`；
  rt raw ABI 常量（rt frame/segment/profile）定义在 `compiler/abi/raw.rkt` 与
  `compiler/abi/riscv64.rkt`；`compiler/abi/layout.rkt` 为聚合 facade；
- `abi/raw.rkt` 的 `abi-frame-header-bytes = 16` 属于 rt 链路；scheme 使用
  `abi-scheme-frame-header-bytes = 24`，不得改写 rt raw 常量；
- 禁止在多个文件手写重复魔数；生成的常量应与本文一致并可测试校验；
- 不得引入本文或 `design/rt-abi.md` 之外的隐式 ABI（例如 C 调用约定、未登记的 callee-saved
  规则、机器 `sp` 栈）；
- 任何 ABI 修改必须同时更新：本文、`compiler-scheme/abi/scheme.rkt`、GC/栈/延续消费方、
  wrapper 与测试。
