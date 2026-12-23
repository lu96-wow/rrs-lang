# 裸机 Scheme ABI（RV64）

> 状态：scheme 世界 ABI 规范。
> rt raw ABI 见 `design/rt-abi.md`；rt 接口产物见 `design/rt-interface.md`；
> scheme 编译器/FFI 设计见 `design/scheme-world.md`。
> 机器 profile 与 rt 共享同一硬件平台，但 scheme/rt 语义 ABI 独立；只有
> `scheme -> rt` 的 raw 调用包装跨世界。

## 0. 已确认的决策

1. **目标**：RV64，裸机，单 hart 起步；RISC-V 标准扩展在 ABI 中一次定齐。
2. **值表示**：统一对象头 + 低 3 位 tag；**精确 GC**。
3. **控制**：支持**完整定界延续**（Racket 风格 prompt/abort/composable/call/cc/marks/winders）。
4. **模块类型**：`scheme`、`rt`；规范协议形式用 Racket 风格 `require`/`provide`；模块路径用列表路径。
5. **边界**：只允许 `scheme -> rt`，**rt 不回调 scheme**；scheme 包装层消费
   `rt-interface`，按 `design/rt-abi.md` 生成 raw 调用；不向 rt 传 scheme
   context/GC 状态，rt 调用不触发 scheme GC。
6. **相位**：沿用 backa 的命名 phase（`runtime` / `syntax` / `meta-syntax`）。
7. **栈模型**：分段栈 + 冻结段链 + 多 shot resume。
8. **ABI 分离**：scheme 值/对象/GC/continuation/live-map/frame-layout 属于本文；
   rt raw 寄存器/帧/段调用骨架见 `design/rt-abi.md`；两套语义不共享内部 ABI。

## 1. RISC-V 目标 Profile

### 1.1 指令集基线

ABI 以 **RV64GC** 为完整基线：

```text
RV64I  + M + A + F + D + C + Zicsr + Zifencei
```

- XLEN = 64，little-endian，通用寄存器 64 位，标准 32 个 GPR（`x0..x31`）；
- F/D 浮点寄存器文件（`f0..f31`）在 ABI 中完整登记；第一版后端可以不生成浮点指令，但不得假设“不存在浮点寄存器”；
- `C`（压缩指令）只影响代码生成尺寸，不改变寄存器/值/栈 ABI；
- 若以后启用 B（位操作）或 V（向量），按“可选标准扩展”登记；不得与已固定寄存器角色/对齐/帧布局冲突；
- CSR、trap、特权级入口（M/S/U）属于平台/启动层，由 boot/trap adapter 负责；scheme/rt ABI 都不依赖机器 `sp/ra`。

### 1.2 对齐与字长

- 基本机器字：8 字节；scheme 值、堆指针、栈槽均按 8 字节存放；
- 堆对象大小按 8 字节对齐；**scheme 帧大小与帧起始按 16 字节对齐**；
  段起始按 16 字节对齐、段大小按 8 字节对齐（当前段为 64 KiB）；
  对象起始至少 8 字节对齐（推荐 16）；
- 非对齐访问不进入语言 ABI；后端需保证加载/存储自然对齐。

---

## 2. Scheme 机器与调用骨架

```text
scheme world : 动态类型、closure、GC、精确栈扫描、完整控制
rt world     : 独立静态 raw 语言；scheme 只通过包装层按 rt-abi 调用 rt 函数
```

- scheme 维护自己的活动分段栈、GC 堆和运行期状态；scheme 帧带精确 live-map；
- scheme 内部 ABI 由本文定义；跨世界调用不共享语义 ABI，由 scheme wrapper
  保存 scheme 固定角色/现场、按 `rt-abi` 与 `rt-interface` 准备 raw 参数并调用；
- rt 不回调 scheme，因此 scheme continuation 中不会混入 rt 帧。

### 2.1 固定寄存器角色（scheme）

| 物理寄存器 | 名 | scheme 语义 |
|---|---|---|
| `x0` | `zero` | 恒 0 |
| `x10` | `rv` | 单值返回寄存器（调用/返回边界） |
| `x22` | `ctx` | scheme 运行时 per-process context（仅 scheme 内部使用，不要求 rt 理解） |
| `x23` | `seg` | 当前 scheme 栈段基址 |
| `x24` | `slim` | 当前段上限（`seg + limit`） |
| `x25` | `lim` | GC 堆分配上限 |
| `x26` | `ap` | GC 堆分配指针 |
| `x27` | `sfp` | 当前 scheme 帧基址 |

- 其余所有 GPR（`x1..x9, x11..x21, x28..x31`）都是 **caller-clobbered scratch**；
  **没有 callee-saved scratch**；
- 跨调用仍存活的值由调用者按 liveness 放入自己的帧槽；
- 机器 `sp`（`x2`）与 `ra`（`x1`）不属于 scheme 调用 ABI；
- scheme 进入 rt 前由 wrapper 保存本表固定角色/scheme 栈状态到 scheme 侧
  稳定位置；rt 侧只按 `design/rt-abi.md` 运行，无需读取 scheme ctx。

### 2.2 FPR/向量寄存器

- F/D 寄存器登记为浮点寄存器文件；第一版 scheme 不强制使用 unboxed flonum；
- 若使用 FPR 传递/保存浮点值，必须作为显式调用约定扩展写入本文；
- 向量寄存器（V）仅在后续显式扩展时定义。

## 3. 值表示（scheme）

64 位 tagged word，低 3 位为 primary tag：

| 低 3 位 | 含义 | 编码 |
|---|---|---|
| `000` | 堆指针 | 指向对象头，8 字节对齐；可直接解引用 |
| `001` | fixnum | `(n << 3) | 1`，signed 61-bit |
| `010` | char | Unicode scalar 左移 3 位后置 `010` |
| `011` | 其它 immediate | `#f/#t/'()/eof/undefined/unspecified/tombstone` 等固定编码 |
| `100` | foreign pointer | `addr | 100`；8 字节对齐且非 0；**GC 不追踪、不移动** |
| `101`–`111` | 保留 | 在 value/ptr 槽出现即视为堆损坏并 `trap` |

Immediate 固定编码沿用 backa `value-abi`：

```text
#f          =  3     #t          = 11     '()        = 19
eof         = 27     undefined   = 35     unspecified = 43
tombstone   = 51
fixnum 0    =  1     fixnum 1    =  9
```

规则：

- 所有 scheme 值都是 tagged word；`value`/`ptr` 槽中不得出现未标记机器字；
- 代码地址、gc_info/frame_layout 指针、返回地址、raw 整数/指针是 raw 机器字，只能出现在 raw 槽；
- `#f` 是 immediate，不存在 null 指针歧义；
- 外部 raw 指针用 tag `100`，与 GC 堆指针 `000` 严格区分；
- rt 的 raw 值不要求符合 scheme tag 规则；跨边界时由 scheme wrapper 显式转换。

---

## 4. 对象头与类型布局

### 4.1 对象头（8 字节，位于对象起始处）

```text
[63:40] size    24 位，对象总字节数
[39:16] type    24 位，类型码
[15:8]  gc      8 位  age / remembered / mark（GC 使用）
[7:3]   flags   5 位  immutable | immobile | forwarded | weak | ...
[2:0]   000     恒为 0；头字本身永不呈现为合法 immediate tag
```

- 对象大小包含 8 字节头，按 8 字节对齐；24 位 size 上限约 16 MiB，超大对象/分段大对象策略如需要再显式扩展；
- 类型码 `1..31` 为内置类型；`32` 起按确定性声明顺序分配用户 `define-struct` 类型；
- 每个类型码对应 rodata 的 `type-desc`：`kind`、`ptr-off`、`n-ptr`（动态长度规则）、
  调试名、可选 `object_layout` 指针；`type-desc` 固定 56 字节，混合字段对象可引用
  `object_layout` 逐字段 bit vector；精确字段见 §6.3 与 `compiler/abi/scheme.rkt`；
- GC 对普通对象按 `ptr-off/n-ptr` 窗口扫描：窗口内逐字读 tag，仅 `000` 按堆指针追踪；`ptr` 槽无条件追踪；raw 数据跳过。

### 4.2 内置类型（第一版基线）

| code | kind | 字段布局（从 +8 起） | GC 窗口 | 备注 |
|---|---|---|---|---|
| 1 | `pair` | `car, cdr` | `(0,2)` | 24B；可变 |
| 2 | `utf-string` | `len(b32 字节数), bytes...` | `(0,0)` | immutable |
| 3 | `utf-string-zero` | `bytes..., 0` | `(0,0)` | immutable；边界用 |
| 4 | `symbol` | `name` | `(0,1)` | interned；immutable |
| 5 | `vector` | `elems...` | `(0,n)` | 长度由 size 推导 |
| 6 | `bytevector` | `bytes...` | `(0,0)` | 可变 |
| 7 | `closure` | `code-desc(raw), free...` | `(1,n-free)` | closure 头总 16B（header+desc） |
| 8 | `box` | `v` | `(0,1)` | 可变 |
| 9 | `continuation` | 见 §11 | 见 §11 | immutable / 只读快照 |
| 10 | `prompt` | 见 §11 | 见 §11 | 链式记录 |
| 11 | `segment` | 段头 + 帧区 | 特殊扫描 | **immobile** |
| 12 | `record` | 字段... | `(0,n)` | 每个用户 struct 独立类型码；字段全为 tagged word |

扩展类型（backa 已有或后续需要）按 type code 继续分配：`winder`、`mark`、`bignum`、`hash-storage`、`hash`、`case-closure`、flonum（boxed）等。第一版若不实现，也不得复用它们的 type code。

说明：

- `string?` 对 `utf-string` / `utf-string-zero` 都为真；字符串不可变；`string-ref` 在 UTF-8 上按字符扫描，`string-length` 可 O(n)；
- `record` 字段全部是 tagged word；raw 字段不进入用户 record；
- `segment` 不能按普通对象窗口扫描，必须先扫段头 GC 字段，再按帧 live-map 扫描帧区（§7、§10）。

---

## 5. 槽分类与 safepoint 契约

### 5.1 三类槽

| 类 | GC 处理 | 用途 |
|---|---|---|
| `raw` | 永不扫描 | 返回地址、code/layout 指针、rt 标量/addr/ptr、聚合存储 |
| `ptr` | 无条件按堆指针追踪 | 可证明只持堆指针的槽（字符串/closure 等） |
| `value` | 读 tag，仅 `000` 时追踪 | 默认动态类型槽；`001/010/011/100` 跳过，`101..111` trap |

- 默认：无法证明则 `value`，不得为得到 `ptr/raw` 而装箱；
- `rt` 帧只有 raw 槽，不产生 GC 根；
- scheme 帧内槽按 `class` 分区/布局，具体偏移与类别由代码侧 `frame-layout` 描述。

### 5.2 safepoint 契约（scheme）

safepoint 只出现在：

1. 调用点（call/call-direct 返回点）；
2. 分配点（`box-alloc`/`obj-alloc`/`closure-alloc` 的 per-site slow stub）；
3. continuation capture/resume 恢复点（S4）；
4. 显式 polling/interrupt/FFI 边界（未来扩展）。

铁律：

- **fully-spilled**：在 safepoint 上，所有仍存活的 `value`/`ptr` 值必须位于被
  `live_mask` 标记的帧槽/保存槽中；寄存器不承载 GC root，也不需要寄存器 live-map；
- `rv` 在返回边界由调用者立即读取，不跨调用保活；
- 建帧的“栈检查 → 写 header/参数 → 推进 `sfp`”之间没有 safepoint，GC 不会看到
  半填好的新帧；
- 从任意 runtime/GC helper 进入 GC 时，helper 自身使用同一 24B 帧 header/段协议
  （raw 帧，不扫描自身）；其 `return_gc_info` 直接指向当前 activation 在该
  safepoint 的 `gc_info`，GC 从 helper 的 parent frame 开始扫描；
- GC 单帧 metadata 访问必须是 O(1) 固定访存：frame header 直接携带 `gc_info`
  指针，**禁止按 PC 查 code table/code-map**。

---

## 6. 帧与 GC metadata（v2 定稿设计）

> 状态：v2 ABI 已实现；scheme 采用 24B frame header + 直接 `gc_info` 指针，
> rt 仍保持 raw 16B 帧头。运行时落地见 `design/scheme-gc.md`。

### 6.1 帧头与布局（24 字节）

统一帧头 3 字（24 字节）：

```text
frame+0   return_pc        raw  返回 caller 的 PC
frame+8   parent_offset    raw  caller 帧相对 seg 偏移；0 = 本段最老帧/跨段边界
frame+16  return_gc_info   raw  caller 在 return_pc 处的 gc_info 指针
frame+24  slot 0 ...            帧槽
```

- 帧槽地址：`slot i = frame + 24 + 8*i`（scheme 帧头 24B；v2 迁移时必须从
  `abi/raw.rkt` 的 rt 共享 `abi-frame-header-bytes = 16` 分离为 scheme 侧常量，
  例如 `abi-scheme-frame-header-bytes = 24`）；
- 帧总大小按 16 字节对齐：`frame_size = align16(24 + 8*slot_count)`；
- 调用者建帧，callee 不在入口调整 `sfp`；
- `return_pc` / `return_gc_info` 严格配对，描述当前帧返回 caller 时的 caller 状态；
- 当前正在执行函数的 metadata 来自它上面的帧：GC helper/interrupt frame 的
  `return_gc_info` 指向当前函数 safepoint 的 `gc_info`；continuation/frozen segment
  顶部保存 `resume_gc_info`；尾调用复用当前帧时 `return_pc/parent_offset/
  return_gc_info` 全部保持不变；
- frame header 全为 raw 字段，不参与 GC 扫描；**不存其他动态 metadata 指针表**；
- 所有帧间引用使用段内偏移；continuation 复制整帧字节时 metadata 指针指向
  immutable rodata，无需重定位或复制 metadata；
- 帧槽可包含 raw/ptr/value class；具体槽数/类别/参数槽偏移/frame size 由代码侧
  `frame_layout` rodata 描述。

### 6.2 GC metadata：O(1) 直接指针模型

GC 不再做 PC 查找；每帧直接通过 header 中的 `gc_info` 指针访问 site metadata：

```text
gc_info (48B, per safepoint):
  +0   flags_version       ; version + site kind + flags
  +8   live_mask_ptr       ; -> live_mask words
  +16  frame_layout_ptr    ; -> frame_layout
  +24  aux_ptr             ; 0 或 site 级扩展 metadata
  +32  resume_pc           ; site PC 标签（调试/continuation/backtrace）
  +40  reserved

live_mask:
  b64 word[ceil(frame_layout.slot_count / 64)]
  ; bit i 对应 frame slot i；只对 value/ptr root 槽置位；raw 永不置位

frame_layout (112B, per function):
  +0   frame_size          ; 含 24B header，16B 对齐
  +8   frame_align
  +16  slot_count          ; 总槽数
  +24  nparams             ; ABI 参数槽数（含 hidden self）
  +32  param_slots_ptr
  +40  flags_version
  +48  ptr_base
  +56  ptr_count
  +64  raw_base
  +72  raw_count
  +80  value_base
  +88  value_count
  +96  class_bitmap_ptr    ; 0 = 使用连续 class 窗口；非 0 = 逐槽 class 扩展
  +104 reserved
```

- 每帧扫描固定读取 `gc_info+8` / `gc_info+16`，无搜索、无哈希、无 range lookup；
- site kind 枚举：call-return、alloc-slow-resume、continuation-capture、
  interrupt/polling、FFI-boundary；
- `aux_ptr` 预留给 continuation capture/多值/extra roots/interrupt/FFI 扩展；
- `live_mask` 可去重共享；live mask 只描述 GC roots，continuation 冻结的是整帧字节；
- `frame_layout` 三种 class 窗口各自连续，空窗口为 `(base=0,count=0)`；
  `class_bitmap_ptr` 为未来混合 raw/ptr/value 栈槽预留；
- 槽 class 语义：raw 不扫；ptr 无条件按堆指针；value 读 tag（`000` 追踪，
  `001..100` 跳过，`101..111` trap）。

### 6.3 函数/对象描述符

```text
code_desc (64B, per function):
  +0   entry_pc
  +8   frame_size
  +16  nparam
  +24  param_slots_ptr
  +32  flags_version
  +40  reserved            ; v2 不使用 code-map 指针
  +48  name_ptr
  +56  frame_layout_ptr

type_desc (56B):
  +0   type_code
  +8   kind_flags_version
  +16  ptr_off
  +24  n_ptr
  +32  name_ptr
  +40  layout_ptr          ; 0 = 使用 ptr_off/n_ptr；非 0 -> object_layout
  +48  reserved

object_layout (24B):
  +0   flags_version       ; all-value / bitvector / ...
  +8   field_count         ; payload word 数
  +16  bitmap_ptr          ; 每 word 1 bit 表示是否为 GC value/ptr
```

- `code_desc` 由 closure 动态调用和 GC 共享（entry/frame-size/nparam/frame-layout）；
  删除 `code_desc` 到 `code_map` 的 GC 依赖；若保留 PC 索引表仅供调试/disassembler，
  不进入 GC 契约；
- `code-desc.nparam = 1 + user-arity`；动态调用从 `closure+8` 取 code-desc；
- `type_desc` 简单对象继续走 `ptr_off/n_ptr` 固定规则；混合 boxed/unboxed 字段对象
  使用 `object_layout` bit vector；`explicit` 类型（continuation/prompt/segment/
  winder/mark 等）由 S4 runtime 显式扫描逻辑处理；
- `gc_info` / `live_mask` / `frame_layout` / `type_desc` / `object_layout` 的字段
  偏移与 flags 位以 `compiler/abi/scheme.rkt` 为单一来源；ctx+112 指向
  `type_desc_table`，ctx+120 保存 metadata version（v2 = 2）。

### 6.4 栈回溯规则（无查找）

- GC helper frame H（24B header）的 `return_gc_info` 指向当前 activation 的
  safepoint `gc_info`；从其 `parent_offset` 得到当前 frame；helper frame 自身不扫描；
- 循环扫描 frame `F`：
  1. 用当前 `info`（首次来自 helper.frame，之后来自上一帧 header）读取
     `live_mask_ptr` / `frame_layout_ptr`；
  2. 按 layout class 与 mask 扫描 F 的 live value/ptr 槽并转发更新；
  3. `next_info = mem[F+return_gc_info]`、`next_off = mem[F+parent_offset]`、
     `next_pc = mem[F+return_pc]`；
  4. `next_off != 0`：`F = seg + next_off`；否则若当前段非 bottom：
     `F = seg.link + seg.ur.parent_sfp`（caller 帧），`info = next_info` 继续；
     bottom/`next_info == 0`/sentinel `sc_finish` 结束；
- 每帧 metadata 访问为固定 load，无 PC 查找；活动栈、跨段调用者帧、continuation
  frozen segment 都复用同一规则；
- `rt` 函数使用 raw frame 描述符（frame-size/参数槽/入口/调用描述符），不产生
  scheme live-map；GC helper raw frame 不扫描自身。

---

## 7. 分段栈

### 7.1 段头（64 字节）

```text
seg+0   link          GC 字段  父段基址；0 = 栈底/无父段
seg+8   owner         GC 字段  冻结时 = continuation 对象；否则 0
seg+16  limit         raw b64  本段总字节数
seg+24  used          raw b64  冻结时活跃字节数
seg+32  flags         raw b64  bit0 frozen | bit1 bottom | ...
seg+40  ur.ret-addr   raw ptr  underflow 记录：父段中的返回地址
seg+48  ur.parent-sfp raw b64  underflow 记录：调用者帧段内偏移
seg+56  reserved      raw b64
seg+64  第一个帧
```

### 7.2 段对象与 GC

- 段是 `type = segment`、`flags.immobile` 的 GC 对象，位于独立段空间（immobile segment arena）；
- **GC 不搬移段**；段空间按 mark/sweep/free-list 回收不可达的冻结段；
- 活动段链是根；continuation/prompt 对象引用的冻结段通过 GC 标记保活；
- 扫描段：先扫段头 GC 字段（`link`、`owner`），再在 `used`/有效帧范围内按 24B 帧头
  的 `return_gc_info` 与 `gc_info` 精确扫描帧槽（无 PC 查找）；
- 段大小/增长/空闲复用由段分配器管理；栈溢出时向运行时申请新段。

### 7.3 活动栈

- `seg` 指向当前段，`slim = seg + limit`，`sfp` 指向当前帧；
- 当前段通过 `link` 指向父段；最老帧 `parent_offset = 0`；
- 分段栈替代 backa v1 的“固定单栈 A/B 块”；不再使用固定大小的 snapshot arena 作为有界 continuation 存储；
- 机器 `sp/ra` 不参与栈操作；仅在 boot/trap/adapter 中使用。

---

## 8. 调用、返回、尾调用与跨段

### 8.1 非尾调用（caller 建帧）

```text
1. 求值各实参，结果放调用者自己的 temp/home 槽
2. 取被调 code-desc（直接调用编译期已知；动态调用从 closure+8 读取 entry/frame-size/nparam）
3. arity 检查（动态/可变参数时）；直接已知 arity 可省略
4. 栈检查：sfp + self-frame-size + callee-frame-size <= slim
   不满足 -> stack overflow 路径（§8.4）
5. 建帧（24B header）：
   new = sfp + self-frame-size
   new[0]  = 返回地址（调用点 PC）
   new[1]  = sfp - seg
   new[2]  = gc_info_call_site（调用返回点的 gc_info 指针）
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

- header 第 3 字 `return_gc_info` 只供 GC 扫描 caller 使用，`ret` 本身无需读取它；
- 单值返回在 `rv`（`x10`）；
- 实现约定：closure 函数使用 hidden self 参数 slot 0（用户参数从 slot 1 起），
  `code-desc.nparam = 1 + user-arity`；动态调用从 closure+8 取 code-desc，
  从 code-desc 读取 entry/frame-size/nparam（第一版子集完全按此执行）；
- 多值/多返回值协议目前保留（后续扩展需修订本文）；第一版子集按单值处理；
- 本 ABI 没有 callee-saved scratch：callee 不保存/恢复任何可分配寄存器；
- 跨调用仍存活的值由 caller 负责保活。当前 scheme 实现为：值为寄存器 home，
  在 call 点由 assign 分配复用 caller-save 帧槽，emit 在调用前后 save/reload
  （见 `design/scheme-backend.md` 与 `design/scheme-compiler.md §2.4`）；

### 8.3 尾调用

```text
; 检查目标帧大小：sfp + max(self-frame-size, target-frame-size) + staging <= slim
; 24B frame header：
;   return_pc / parent_offset / return_gc_info 全部保持不变
;   它们描述“返回给原 caller”的状态，尾调用不改变返回点
参数槽 <- 从 temp/home 槽或已有槽安全复制（重叠用 staging/安全顺序）
jmp target.entry
```

- 尾调用复用当前帧地址与 header（3 字全部保持不变）；
- 目标函数内发生 GC 时，GC helper frame 的 `return_gc_info` 指向目标函数 safepoint
  的 `gc_info`，因此当前复用帧用目标函数 layout/mask 扫描；推进到原 caller 时
  使用当前 frame header 的 `return_gc_info`，仍然正确；
- 参数复制必须处理源/目标重叠（可先 staging 或按安全顺序）；
- `rt` 聚合参数/返回值按 backa rt 规则处理（hidden sret 等），不引入 scheme 语义。

### 8.4 栈溢出

栈检查失败时进入 runtime 的 `stack.overflow` 路径：

1. 作为正常同 ABI 函数调用 runtime helper（保留调用点现场；此点在 caller 已有完整 home 槽，满足 safepoint 约束）；
2. runtime 从段分配器申请新段 `S'`（大小 >= `64 + target-frame-size`），可能触发 GC；原段 immobile，安全；
3. 初始化 `S'` 段头：`link = seg`、`flags = 0`、`ur.ret-addr = 本应写入新帧的返回地址`、`ur.parent-sfp = sfp - seg`；
4. `seg = S'`、`slim = S' + limit`；
5. 按调用协议在新段首帧建 24B header：`return_pc = 返回地址`、
   `parent_offset = 0`、`return_gc_info = caller 调用点 gc_info 指针`；
   复制参数，跳到被调入口；
6. 尾调用 overflow：把旧 frame header 的 `return_pc` 与 `return_gc_info` 一起复制到
   新段目标帧 header，`parent_offset = 0`；段头 ur 仍记录父段 caller 帧偏移，
   之后 GC 跨段回溯直接从当前帧 header 取 caller 的 `return_gc_info`。

### 8.5 段底 underflow

当 `p == 0` 且当前段不是栈底时，由 `underflow` 入口修正到父段：

```text
h = seg
p_parent = mem[h+48]  ; ur.parent-sfp
r_parent = mem[h+40]  ; ur.ret-addr
n = mem[h+0]          ; link = 父段基址
seg = n
slim = n + mem[n+16]
sfp = n + p_parent
jr r_parent
```

---

## 9. 堆与 GC

### 9.1 堆布局

- 普通 scheme 堆对象采用 **双 semispace stop-and-copy（Cheney）**，按 8 字节对齐、bump 分配；
- 固定寄存器 `ap/lim` 指向当前分配指针/上限；快路径内联 bump，慢路径调用 runtime `alloc`/GC；
- 大对象、分代、弱引用/guardian 等作为后续扩展；第一版不做；
- 段空间与普通堆分离：段在 immobile arena 中，不随 semispace 搬移。

### 9.2 根集合

GC 根必须精确且封闭：

1. 活跃栈：当前段链上的全部帧，按代码侧 live-map 扫描；
2. 全局槽：所有模块的 `value`/`ptr` 全局槽（raw 全局不扫）；
3. rodata 常量池：不可变常量对象；
4. 冻结段/continuation/prompt 对象可达图（含 marks/winders/prompt chain）；
5. runtime/context 中显式登记的根（当前异常/参数/端口/symbol 表等）；
6. scheme 侧 FFI/边界 wrapper 保存的 scheme 现场与根（由 `scheme-world` 定义）。

### 9.3 指针判定与更新

- `value` 槽：仅 tag `000` 且地址落在 GC 管理的堆空间（from-space/to-space）时追踪；
- `ptr` 槽：无条件按堆指针处理，必须合法；
- tag `100`（foreign pointer）不追踪；`101..111` 在 value/ptr 槽出现即 trap；
- 堆对象搬移后，更新所有被扫描到的堆指针槽（栈帧、全局槽、对象指针槽、段内槽、continuation/prompt/winder/mark 字段）；
- 段本身不搬移；段内帧偏移/`seg` 不变，无需重定位帧间链接。

### 9.4 段空间回收

- 段空间中的活动段链始终是根；
- 冻结段通过 continuation/prompt 等对象的 GC 字段可达；
- 标记阶段标记可达段；清扫阶段把不可达冻结段放回 free-list（按 first-fit/确定性规则）；
- 段分配失败/耗尽进入明确 fatal/trap 路径，不静默覆盖。

---

## 10. 完整定界延续（scheme）

控制语义对齐 Racket；底层只暴露 prompt/abort/capture/resume/marks/winders 操作，由 runtime/prelude 组合出 `call/cc`、`call/ec` 等。

### 10.1 核心对象

- `prompt`（type 10）：`tag`、`handler`、`parent`、边界位置 `(seg, sfp)`、marks/winders 关联、resume 信息；
- `continuation`（type 9）：`kind`（composable/non-composable/escape）、冻结段链、`top-off`、`resume-pc`、prompt 边界、marks、winders、flags；
- `winder` / `mark`：`dynamic-wind` 与 `with-continuation-mark` 的记录链；
- 所有对象字段严格按 GC 窗口标记 raw / value / ptr；prompt chain、winder chain、mark chain 是可扫描 GC 图。

### 10.2 捕获（capture）

- 捕获到目标 prompt 边界（`(seg, sfp)`）：
  - 若 prompt 边界位于当前段中间，把边界帧到段顶的帧切片复制为一个新的冻结段，再接上后续完整段；
  - 不能把 prompt 之前的帧带入 continuation；
  - 冻结段置 `frozen`，`owner` 指向 continuation；原活动执行切换到新的活动段继续（或按 composable/non-composable 语义执行相应截断）；
- continuation/frozen segment 顶部记录 `top-off`、`resume-pc` 与 `resume-gc-info`
  （顶部 activation 在捕获 safepoint 的 `gc_info` 指针）；frozen 帧保留各自 24B
  header；捕获点必须 fully-spilled；
- multi-shot：冻结段链只读；每次应用 continuation 时从冻结链复制到活动分段栈。

### 10.3 恢复（resume）与 abort

- 恢复：把冻结段链从最老到最新复制回活动栈，重连 `link` 到当前父段/目标边界，恢复 `seg/sfp/slim`、`resume-pc`、`resume-gc-info`、prompt 链、marks、winders，然后跳到 resume 点；
- abort 到 prompt：截断活动栈到目标 prompt 边界，按 winder 链执行必要的 `post`/`pre` 转移，调用 prompt handler；
- composable continuation：应用时与当前 continuation 组合；保留当前上下文继续点，恢复目标冻结切片并在边界返回时交付结果；
- non-composable（`call/cc`）：应用时中止当前上下文到目标 prompt 边界（不调用该 prompt 的 abort handler），恢复捕获栈并交付值；
- escape continuation（`call/ec`）：由 fresh prompt + abort 构造，不持有大段冻结链（可视为特殊 continuation 对象）。

### 10.4 不变量

- 捕获/恢复只在 safepoint/明确恢复点发生；活值在 live-mask 描述的帧槽中，
  寄存器不承载 GC root；
- continuation 捕获的栈段只包含 scheme 帧；rt 不回调 scheme，故不出现 rt 帧；
- frozen 段不可写；multi-shot 每次 resume 复制，不消耗原 continuation；
- marks/winders/prompt chain 与 continuation 一起恢复/截断，不遗漏动态状态。

---

## 11. scheme → rt 调用（scheme 侧 FFI）

- 方向严格单向：`scheme -> rt`；rt 不得 `require` scheme，也不得回调 scheme 闭包；
- scheme 编译器消费 `rt-interface`（`design/rt-interface.md`）获取 rt 导出函数的
  raw 参数/返回分类、参数槽偏移、frame-size、link-label、模块 init 依赖；
- scheme 侧 FFI/wrapper 负责：
  - scheme 值到 raw 参数的显式转换（fixnum/boolean/raw/addr/void 等）；
  - 对象跨边界只以受控 raw 指针/opaque word/复制到 rt 可访问内存的方式传递；
  - 保存 scheme 活动栈现场/固定寄存器/根；切换到 rt 栈/arena（如需要）；
  - 按 `design/rt-abi.md` 建帧并调用 `link-label`；
  - 返回时读取 raw 结果、转换回 scheme 值、恢复 scheme 状态；
  - 按 rt-interface 的 init 依赖调用 rt 模块 init；
- rt 调用不触发 scheme GC；需要跨调用存活的 scheme 对象由 scheme pin/复制或
  生命周期策略保证；rt 帧 raw/no-scan；
- `rt-interface` 只描述 raw 调用 ABI；scheme 转换、wrapper 状态、根保存、
  生命周期均属于 scheme 侧，rt 不读取 scheme context/GC 状态。

## 12. 模块全局、常量与镜像

- 每个 scheme 模块的值绑定分配全局槽：scheme 全局为 `value`（初始为 `undefined` immediate）；rt 全局/模块 init 由 rt 自己的 artifact/interface 描述；
- 模块初始化按 provider-first 拓扑顺序执行；scheme 模块隐藏 `#%module-init` 初始化非字面量全局与顶层表达式；
- `quote`/常量第一版在初始化期物化到 heap，并在 constants root 表占 value 槽
  （见 `design/scheme-gc.md §7.4`）；若后续把无堆指针 immutable 对象放 rodata，
  必须先在 ctx 登记静态对象区间并由 `copy_or_forward` 识别；常量池是 GC 根；
- scheme 镜像 section 至少区分：boot/scheme text、rodata（code-desc/gc_info/live_mask/frame_layout/type-desc/object_layout/常量）、data、bss、scheme heap、scheme stack segments 空间；rt artifact/interface 的链接由 raw linker/image 处理；
- 所有镜像内地址引用由 linker 解析为标签/相对偏移（或固定加载基址下的绝对地址）；生成结果确定、可打印、可复现；
- 第一版目标可先跑 QEMU `virt` 裸机镜像；固定地址/加载方式在 boot/平台文档中确定。

---

## 13. ABI 单一来源与实现约束

- scheme ABI 常量（tag 编码、对象头位域、type code、槽 class、scheme frame header、frame-layout、gc_info、live_mask、type-desc/object_layout、ctx/exit code）定义在 `compiler/abi/scheme.rkt`；rt raw ABI 常量（rt frame/segment/profile）定义在 `compiler/abi/raw.rkt` 与 `compiler/abi/riscv64.rkt`；`compiler/abi/layout.rkt` 为聚合 facade；
- `abi/raw.rkt` 的 `abi-frame-header-bytes = 16` 属于 rt/当前共享链路；scheme v2
  的 24B 帧头必须使用 scheme 侧常量（如 `abi-scheme-frame-header-bytes = 24`），
  不得直接改写 rt 的 raw 常量；
- 禁止在多个文件手写重复魔数；生成的常量应与本文一致并可测试校验；
- scheme/rt 后端/profile 不得引入本文或 `design/rt-abi.md` 之外的隐式 ABI（例如 C 调用约定、未登记的 callee-saved 规则、机器 `sp` 栈）；
- 任何 ABI 修改必须同时更新：
  1. 对应 ABI 文档（scheme 改动更新 `design/scheme-abi.md`，rt 改动更新 `design/rt-abi.md`）；
  2. ABI 常量/布局生成（`compiler/abi/scheme.rkt` 或 `raw.rkt`）；
  3. GC 扫描/live-map 或 raw frame/segment 消费方；
  4. 相关 wrapper 与测试。

---

## 14. 第一版实现优先级（scheme ABI 相关）

1. scheme ABI 常量/facade + tagged value 编码/测试（已建立 `compiler/abi/scheme.rkt` 与
   `lang/scheme` 最小前端/测试）；
2. scheme 独立核心 AST/IR/对象布局/closure/调用约定；
3. scheme 24B 帧头/gc_info/live-mask/frame-layout 与精确 GC；
4. 完整定界延续（prompt/abort/composable multi-shot/marks/winders）；
5. scheme 侧 FFI wrapper 消费 `rt-interface`、调用 rt raw 函数；
6. 多值、flonum/完整数值塔、R7RS 标准库/`eval` 等后续扩展。
