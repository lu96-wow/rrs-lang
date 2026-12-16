# scheme GC：Chez 参考、精确指针判定与移动 GC 设计

> 状态：设计稿 + v1 精确 GC 已实现（closure/box/prompt/continuation/winder/
> mark 对象扫描、精确栈/全局根扫描、冻结段链扫描、moving 更新、独立栈段
> arena + 双 semispace）。精确槽级 live-map 与 frame-layout/code-map 元数据见
> `scheme-core-ir.md`；generation/weak 与 rt world-context trampoline 仍待后续阶段。
> 目标位置是 `compiler/` 的 scheme consumer。
> 本文分两部分：
> 1. 记录 Chez Scheme 的 GC 工作方式与指针判定机制（源码依据）；
> 2. 给出本项目纯 Scheme ABI 下的 GC 设计：精确、stop-the-world、单线程、
>    semispace copying，scheme 栈段 immobile。
>
> 帧/调用/段协议见 `scheme-abi.md`；控制与有界 continuation 见
> `scheme-control.md`；借鉴 `refs/chez` 的运行时栈段/恢复/扫描结构见
> `scheme-runtime.md`。对象/值表示对齐 `history-log/stable/02-values.md` 与
> `history-log/stable/05-objects.md` 的纯 Scheme 部分（旧文档只作术语参考，
> 不随 rebuild 维护），本文给出 GC 需要的自包含规则。

---

## 0. 结论

纯 Scheme GC 的判断链只有三层：

```text
1. 槽类别（静态已知）：
   raw    -> 永不扫描
   ptr    -> 已知是堆指针，直接追踪/转发
   value  -> 读 low-bit tag；只有 tag 000 才按堆指针处理

2. 对象形状（静态类型描述）：
   type-desc 的 ptr-off/n-ptr 窗口 + 动态长度规则
   pair/vector/closure/record/... 的窗口内才是可能的指针字段；
   bytevector/string/fxvector/flonum/bignum 等 raw 数据完全跳过

3. 地址确认：
   tag 000 的地址必须落在 GC 管理的堆区/immobile 区；
   外部地址、外来指针 tag 100、立即数、fixnum 都不追踪
```

Chez 的核心做法相同，只是它用 `low 3-bit primary tag + segment table`，
并且把对象遍历代码由 `s/mkgc.ss` 生成；栈扫描用 return point 的 `rp-header`/
`rp-compact-header` 提供 frame size 和 live pointer mask。

---

## 1. Chez GC 源码地图

| 文件 | 内容 |
|---|---|
| `refs/chez/c/gc.c` | GC 主实现：分代、copy/mark/sweep、forwarding、dirty card、weak/ephemeron/guardian |
| `refs/chez/c/gc-011.c` | 小 GC：generation 0 → 1，`NO_NEWSPACE_MARKS` |
| `refs/chez/c/gc-ocd.c` | 通用 GC：无 object count / backreference |
| `refs/chez/c/gc-oce.c` | object count / backreference / measure 版本 |
| `refs/chez/c/gc-par.c` | 并行 sweep 版本 |
| `refs/chez/s/mkgc.ss` | 根据对象类型声明生成 `gc-ocd.inc`/`gc-oce.inc`/`gc-par.inc` 的对象遍历代码 |
| `refs/chez/s/cmacros.ss` | primary low-bit tag、对象布局、`rp-header`/`rp-compact-header`、TC 字段 |
| `refs/chez/c/types.h` | `FIXMEDIATE`、`ENTRYFRAMESIZE`、`ENTRYLIVEMASK`、`ptr_get_segment` |
| `refs/chez/c/segment.h` | `SegInfo`/`MaybeSegInfo`，segment 表与 reference 编码 |
| `refs/chez/c/alloc.c` | `S_dirty_set`、dirty card、remembered set、`S_reset_scheme_stack` |
| `refs/chez/c/schsig.c` | `S_overflow`、栈复制/切分 |

`gc-011.c` / `gc-ocd.c` / `gc-oce.c` / `gc-par.c` 都 `#include "gc.c"`，通过
`GCENTRY`、`MAX_CG`、`MIN_TG`、`MAX_TG`、`ENABLE_OBJECT_COUNTS`、
`ENABLE_PARALLEL` 等宏生成不同专用版本。

---

补充参考：`refs/chibi-scheme` 使用 mark-sweep GC，并把栈/continuation 当作
普通 GC 对象扫描（`gc.c`、`sexp.c` 类型表、`vm.c` 的栈复制）。本项目不采用
mark-sweep，但保留“栈段与 continuation 是 GC 可扫描对象”的接缝；chibi 的
简单栈复制模型可作为早期语义验证参考（见 `scheme-runtime.md §0.2`）。

---

## 2. Chez GC 总体工作方式

### 2.1 分代与复制/标记混合

Chez 是分代 GC：

```text
基础对象：generation 0 .. max_nonstatic_generation
特殊对象：static generation（cmacros.ss 中 static-generation = 7）
```

进入 static generation 的对象不再移动；code object 进入 static generation 后
还可能丢弃 relocation table。

对某次收集，`gc.c` 用：

- `MAX_CG`：被收集的最大 generation；
- `MIN_TG..MAX_TG`：目标 generation 范围。

正常路径是 **copying**：

```text
0..MAX_CG 中可达对象 -> 复制到 MIN_TG..MAX_TG
旧对象改写成 forwarding 记录
```

但有两种情况走 **mark + sweep**：

1. segment/object 不可移动（immobile/locked）；
2. `MAX_CG == MAX_TG` 且 segment 在前一轮标记后足够 compact/稀疏。

相关标志在 `seginfo`：

```c
unsigned char old_space : 1;   /* 本轮被收集 */
unsigned char use_marks : 1;   /* 本 segment 原地 mark + sweep，而非 copying */
octet *marked_mask;            /* 对象起始位图 */
uptr marked_count;
octet dirty_bytes[cards_per_segment];
```

对象被复制后：

```text
old object word 0 = forward_marker
old object word 1 = new address
```

`forward_marker` 是 immediate 编码 `#b00111110`（`cmacros.ss`）。
`FORWARDEDP(p, si)` 检查 `FWDMARKER(p) == forward_marker`，flonum 通过
`TYPEBITS(p) != type_flonum` 排除特殊情况（`PRESERVE_FLONUM_EQ` 有独立
forwarded 位图/payload 处理）。

### 2.2 写屏障、dirty card 与 remembered set

老 generation 指向年轻 generation 的引用用 dirty card 记录：

- 64 位下 segment 大小 16 KB（`segment-offset-bits = 14`）；
- card 大小 512 字节（`card-offset-bits = 9`）；
- 每个 segment 有 `dirty_bytes[cards_per_segment]`；
- 写指针字段时：

```c
DIRTYSET(lhs, rhs) -> S_dirty_set(lhs, rhs)
```

`S_dirty_set`（`alloc.c`）：

1. 先执行 `*loc = x`；
2. 如果 `x` 是 fixnum，不记录；
3. 找到 `loc` 所在 segment；
4. 把对应 card 的 `dirty_bytes` 置 0，并把 segment 挂入
   `S_G.dirty_segments[from_g][to_g]` 链表；
5. 若 GC 正在进行（`si->use_marks`），则按目标 generation 记录新 dirty card。

生成的 Scheme 代码在需要的 store 后插入 `remember`（`cpprim.ss` 的
`build-remember-seq`、`cpnanopass.ss` 的 `%inline remember`）。GC 通过
`S_scan_dirty` / remembered set 只扫描 dirty cards，而不是 minor GC 全堆扫描。

### 2.3 特殊对象处理

- **weak pair**：car 可被清除，cdr 保留；
- **ephemeron**：key 可达时才保留 value；
- **guardian**：进入 pending/trigger 队列，GC 后重查；
- **TLC**：table/list/... 内部结构，有 `trace-tlc` 和重哈希处理；
- **code object**：代码字面量对象通过 relocation table 定位并更新；
- **continuation**：保存 stack 段、link、return-address、winders、attachments，
  stack 段通过 `trace-stack` 按帧头扫描；
- **thread**：TC 字段全部通过 `trace-tc` 追踪。

---

## 3. Chez 如何判断一个值是不是堆指针

### 3.1 low 3-bit primary tag

`cmacros.ss`：

```text
typemod = 8
primary-type-bits = 3

低 3 位：
000  type-fixnum
001  type-pair
010  type-flonum
011  type-symbol
101  type-closure
110  type-immediate
111  type-typed-object
100  64 位未使用（32 位曾占用）
```

- 64 位 fixnum：61 位有符号整数左移 3 位，低 3 位 `000`；
- immediate：`#f`、`#t`、`'()`、char、eof、void、unbound、forward-marker 等，
  低 3 位 `110`；
- 堆对象指针带 primary type：

```c
TYPE(x, type)   = x - typemod + type
UNTYPE(x, type) = x + typemod - type
UNTYPE_ANY(x)   = (x + typemod - 1) & ~(typemod - 1)
TYPEBITS(x)     = x & (typemod - 1)
```

所以一个 Scheme 值低 3 位就可以先分成：

- `000`：fixnum；
- `110`：immediate；
- `001/010/011/101/111`：可能的 Scheme 堆对象/特殊对象。

### 3.2 指针过滤宏

`types.h`：

```c
#define FIXMEDIATE(x) (Sfixnump(x) || Simmediatep(x))
```

生成的 `scheme.h`：

```c
#define Sfixnump(x)     (((uptr)(x) & 0x7) == 0x0)
#define Simmediatep(x)  (((uptr)(x) & 0x7) == 0x6)
```

因此 GC 的 `relocate_*` 宏第一步总是：

```c
if (!FIXMEDIATE(pp) && (SI = MaybeSegInfo(ptr_get_segment(pp))) != NULL) {
  ...
}
```

即：

1. 排除 fixnum 和 immediate；
2. 用 `ptr_get_segment` 找到 segment 表项；
3. `MaybeSegInfo(...) == NULL` 说明不是 GC 管理的堆对象，跳过；
4. 否则根据 `SI->old_space` 判断是否本轮收集：
   - `old_space` + `FORWARDEDP` -> 取 forwarding 地址写回；
   - `old_space` + 未标记 -> `copy` / `mark_object`；
   - `old_space` + `new_marked` -> 已处理；
   - `!old_space` -> 更老或未收集 generation，不搬移；必要时记录 dirty card。

`ptr_get_segment`：

```c
ptr_get_segment(p) = ((uptr)p + typemod - 1) >> segment_offset_bits
```

64 位下 `segment_offset_bits = 14`（16 KB/segment）。

**重要**：Chez 不靠对象头来判断“这是不是指针”。对一个 Scheme 值槽，
先 tag 过滤，再用 segment 表确认地址属于 GC 堆；只有确认是堆对象后才看
对象头里的具体 type field / 类型描述符。

**未类型化对象**（如 continuation stack 段、stack 段、reloc table 等）不会
作为普通 tagged Scheme 值出现。`type-untyped = typemod = 8`，其地址低 3 位
也是 `000`，会被 `FIXMEDIATE` 当成 fixnum 排除，因此不会误扫；它们由专门
路径（`copy_stack`、`trace-code` 等）处理。

### 3.3 `MaybeSegInfo` 和 `S_maybe_reference_to_object`

`segment.h`：

```c
MaybeSegInfo(seg) -> seginfo* | NULL
```

segment 表是按 `segment_offset_bits` 索引的多级表；未分配的 segment 表项
直接返回 `NULL`。所以外部地址/外来地址不会被当作堆指针对待。

reference array/remember-set 中还有 reference 编码：

```c
S_object_to_reference(p) = p + reference_disp
S_reference_to_object(p) = p - reference_disp
```

用于 `space-reference-array`、dirty/backreference 记录等内部用途，
不是普通 Scheme 值槽的编码；`S_maybe_reference_to_object` 先确认地址在
GC 管理页再减 `reference_disp`。

---

## 4. Chez 如何知道对象里哪些槽是指针

### 4.1 静态对象形状

`mkgc.ss` 的 `define-trace-root` 按类型声明遍历方式，`mkgc.ss` 把它编译成
`gc-ocd.inc` 等 C 文件。声明指令包括：

```scheme
(trace <field>)              ; 指针字段：copy/sweep/mark 时追踪
(trace-pure <field>)         ; 纯对象指针，无 generation tracking
(trace-early <field>)        ; 先 relocate，再处理
(trace-ptrs <offset> <len>)  ; 指针数组
(copy <field>)               ; 原样复制，不追踪
(copy-bytes <field> <len>)   ; 原始字节/标量
(trace-code <len>)           ; code object reloc table
```

每种 primary type / typed-object type field 都有固定分支：

| 类型 | 指针槽 |
|---|---|
| pair (`001`) | car、cdr |
| flonum (`010`) | 无指针，只有 double 数据 |
| symbol (`011`) | name、plist、value、pvalue 等按字段 trace |
| closure (`101`) | code 指针 + `closure-data` 数组，长度来自 `code-closure-length` |
| vector (typed-object, type field 0) | 长度头 + 所有元素槽都按 Scheme 值 trace |
| bytevector | raw 字节，不扫描 |
| string | raw 字符数据，不扫描 |
| fxvector | raw fixnum 数据，不扫描 |
| flvector | raw double 数据，不扫描 |
| bignum | raw bigit 数据，不扫描 |
| box | 一个 Scheme 值字段 |
| stencil-vector | header stencil mask 指定的槽才是指针 |
| record | record type descriptor 的 `record-type-pm` 位图；dirty sweep 用 `record-type-mpm` |
| code | 代码字节 raw；literals 通过 reloc table 追踪 |
| continuation | code、stack、stack-length、link、return-address、winders、attachments |
| thread | `trace-tc` 扫描 TC 字段 |
| port | handler、name、info 等字段按 port 类型 trace |
| guardian / ephemeron / weak-pair | 弱引用/条件保留特殊流程 |

### 4.2 record pointer mask

`trace-record`（`mkgc.ss`）读取 `rtd = record-type _`，再取：

- `record-type-pm`：pointer mask，描述哪些 record-data word 是 Scheme 值指针；
- `record-type-mpm`：mutable pointer mask，用于 dirty sweep；
- mask 可以是 fixnum（全指针等特殊值）或 bignum（大记录）；
- mask 中 bit 为 1 的 word 才调用 `trace`，bit 为 0 的 word 跳过；
- mask 本身是堆对象/bignum，GC 还需要处理它的 forwarding（`trace-record-type-pm`）。

### 4.3 stencil-vector

stencil-vector 在对象头/类型字段中携带 stencil mask；GC 按 mask 只扫描
被标记的槽，其他槽视为 raw 数据。

### 4.4 code object reloc table

code object 里的代码字节是 raw 数据；其中嵌入的 Scheme 字面量对象由
reloc table 描述：

```text
reloc table entry: type + code-offset + item-offset
```

`trace-code` 遍历 relocation table，对每个 literal 对象调用
`trace-pure`/`trace`，sweep 时调用 `S_set_code_obj` 把新地址写回代码内联
字面量槽。code object 进入 static generation 后可以丢弃 reloc table。

---

## 5. Chez 如何扫描 Scheme 栈

### 5.1 return point header

Chez 的返回地址不直接指向调用后的下一条指令，而是指向 return point 的
实际指令地址；在它前面有：

- `rp-header`（4 word = 32 B on RV64）：
  - `mv-return-address`
  - `livemask`
  - `toplink`
  - `frame-size`
- `rp-compact-header`（2 word = 16 B on RV64）：
  - `toplink`
  - `mask+size+mode`
    - bit0 = 1（compact）
    - bit1 = values-error
    - bits2..6 = frame size words（64 位 5 bit）
    - 剩余位 = livemask

`SFP[0]` 指向 header 后面的实际返回指令地址；header 紧挨在它前面：

```text
SFP[0] - size_rp_header -> rp-header 起始
SFP[0]                 -> 返回后执行的第一条指令
```

### 5.2 `trace-stack` 算法

`mkgc.ss` 的 `trace-stack`：

```scheme
(define-trace-macro (trace-stack base-expr fp-expr ret-expr)
  (while fp != base
    (set! fp (- fp (ENTRYFRAMESIZE ret)))
    (let* ([oldret ret]
           [num (ENTRYLIVEMASK oldret)]
           [pp (ptr* fp)])
      (set! ret (* pp))          ; caller 的返回地址
      (trace-return *pp)         ; 单独追踪代码对象
      ...                        ; 从 pp+1 开始按 livemask 扫描
      )))
```

调用点：

```scheme
(trace-stack (tc-scheme-stack tc)
             (SFP tc)
             (FRAME tc 0))     ; SFP[0]
```

对应关系：

- `pp[0]` = `SFP[0]` = 返回地址，单独 `trace-return`；
- livemask bit 0 -> `pp[1]` = `SFP[1]`；
- livemask bit 1 -> `pp[2]` = `SFP[2]`；
- ……
- 只有 mask 位为 1 的槽才当 Scheme 值槽 trace；
- 每个被选中的槽仍然经过 `FIXMEDIATE + segment` 检查。

所以栈扫描是精确的：

```text
return point header
  ├─ frame-size -> 退回 caller SFP
  └─ livemask   -> 哪些帧槽是可能的 Scheme 值
```

### 5.3 continuation stack

continuation 对象字段：

```text
code, stack, stack-length, stack-clength,
link, return-address, winders, attachments
```

GC 处理 continuation 时：

- `continuation-stack` 指向的栈段是 untyped 对象，由 `copy_stack` 整体复制；
- 然后调用：

```scheme
(trace-stack stack
             (+ stack (continuation-stack-clength _))
             continuation-return-address)
```

- 共享同一套 frame header + livemask 协议；
- `continuation-link` 指向下一段/父 continuation，按普通指针字段 trace。

### 5.4 C 栈不扫描

Chez 不把机器 `sp` 栈当 Scheme GC root 扫描：

- TC 字段（寄存器保存、虚拟寄存器、当前栈/continuation 等）是根；
- C 侧 `CCHAIN` 是 Scheme 列表对象，按普通对象 trace；
- C 机器栈只在 `setjmp/longjmp` 桥接时保存 C 上下文，不是 GC 扫描对象。

### 5.5 TC/全局/静态根

`trace-tc` 扫描：

- `arg-regs`、`ac0/ac1/cp/xp/yp/ts/td/save1` 等寄存器保存槽；
- `scheme-stack`、`stack-link`、`stack-cache`；
- `sfp`；
- `winders`、`attachments`、`handler-stack`、`parameters`；
- `current-input/output/error`；
- `virtual-registers`；
- 其他 runtime 指针字段。

其他根：

- `S_threads` 线程链；
- oblist/symbols/symbol value；
- `S_G.protected`（最多 `max_protected = 100`）；
- global variables；
- code object reloc table 中的字面量；
- static generation 对象；
- continuation/guardian/ephemeron/TLC 的等待处理链。

---

## 6. 纯 Scheme GC 设计（本项目）

### 6.1 基本选择

```text
v1：
  精确指针判定（precise pointer identification）
  精确活跃性（per-safepoint / per-return-point live map）
  stop-the-world
  单线程
  semispace copying（Cheney scan）
  所有 scheme heap 对象可移动
  scheme 栈段 immobile runtime 容器
  不做分代 / 增量 / 并发 / mark-compact
  不做弱引用/finalizer（以后再设计）
```

> **“精确”有两个轴，v1 两者都精确**：
> 1. **指针判定精确**：`raw` 不扫、`ptr` 按已知指针扫描、`value` 严格按
>    tag + managed heap 区间判定，不做“看地址像不像”的保守猜测；
> 2. **活跃性精确**：每个 safepoint / return point 都有代码侧 `live-map`
>    （Chez `rp-header`/`livemask` 思路），GC 只扫描 `live-mask` 为 1 的槽；
>    死槽即使残留合法堆指针也会被跳过，不产生 retention；帧内不再保存
>    layout 指针，也不需要 prologue 初始化整个 value/ptr 区。

与 `design/notes/scheme-moving-gc.md` 一致：

- scheme heap 从第一天就按 moving GC 设计；
- 栈段 immobile，段内 `ptr/value` 槽保存的堆指针需要更新；
- 常量图在 scheme heap 中建立并登记 root，rodata 中不放指向可移动堆的指针；
- GC 运行在 `rt` 栈上，只使用 raw 地址与 forwarding 信息，GC 自身不分配
  scheme heap。

### 6.2 值表示和指针判定

采用 `design/stable/02-values.md` 的 tag 方案（64 位字）：

| low 3 bits | 含义 | GC 处理 |
|---|---|---|
| `000` | 堆指针（指向对象头，8 字节对齐） | 可能是 movable heap pointer |
| `001` | fixnum：`(n << 3) \| 1` | 跳过 |
| `010` | char：码点左移 3 位后置 `010` | 跳过 |
| `011` | 其它立即数：`#f/#t/'()/eof/undefined/unspecified` | 跳过 |
| `100` | 外来指针：`addr \| 0b100`，GC 不追踪、不移动 | 跳过 |
| `101`–`111` | 保留 | 出现即堆损坏/错误 |

GC 指针判定：

```text
is_heap_pointer(x):
  x 是 value/ptr 槽里的字
  if (x & 7) != 0:
      not heap pointer
  if x 不在 managed scheme heap 区域:
      not heap pointer
  return true
```

其中 `managed scheme heap 区域` 包括：

- 当前 from/to semispace（可移动对象区）；
- immobile scheme 对象区（主要是 `segment` 对象，以及将来明确标记
  `immobile` 的 runtime 容器）。

`raw` 槽里的字不做上述判断，直接跳过；`foreign` tag `100` 也永不被 GC
追踪或转发。

注意这和 Chez 的 tag 值不同，不能直接照搬 Chez 的 `FIXMEDIATE` 常量：

| | Chez | 本项目 |
|---|---|---|
| fixnum | `000` | `001` |
| pair/pair-like | `001` | 堆指针 `000` |
| immediate | `110` | `011` |
| typed-object | `111` | 通过对象头 type 字段 |

### 6.3 槽类别

沿用 `scheme-abi.md` 和 `design/stable/02-values.md` 的三类：

| 槽类 | 扫描规则 |
|---|---|
| `raw` | 永不扫描 |
| `ptr` | 已知是堆指针（`tag = 000` 且在 managed heap 区）；无条件追踪/转发 |
| `value` | 读 tag：`000` 才追踪；`001/010/011/100` 跳过；`101..111` 视为损坏 |

帧的槽 kind（`raw`/`ptr`/`value`）由代码侧 `frame-layout` 给出；当前点
哪些槽活着由 safepoint/return point 的 `live-map` 给出。只有
`live-mask=1` 的 `value`/`ptr` 槽会被扫描；`live-mask=0` 的死槽完全跳过。
对象字段通常是 `value` 槽，保证能容纳任意 tagged word。

### 6.4 对象扫描

对象头（`design/stable/05-objects.md`）：

```text
[63:40] size    24 位，字节
[39:16] type    24 位，类型码
[15:8]  gc      8 位，age/remembered/mark 等
[7:3]   flags   5 位，immutable | immobile | forwarded | weak
[2:0]   000     保留恒 0
```

类型目录（`type-desc`）：

```scheme
(type-desc
  (kind    pair | string | symbol | vector | bytevector
           | closure | box | continuation | prompt | segment | record)
  (ptr-off <word-index>)
  (n-ptr   <word-count>)
  (name    <debug>))
```

扫描规则：

```text
scan_object(obj):
  td = type_desc[header.type]
  for i in td.ptr-off .. td.ptr-off + td.n-ptr - 1:
      scan_value(field[i])

  ; 动态长度对象按 size 计算窗口：
  ;   vector:  n = (size - 8) / 8
  ;   closure: n-free = (size - 16) / 8（首字段是 raw desc-ptr）
```

内置对象：

| kind | 指针窗口 |
|---|---|
| `pair` | `car, cdr` 两个 value 槽 |
| `utf-string` / `utf-string-zero` | 无；raw 字节 |
| `symbol` | `name`（本设计 symbol 字段全部 tagged） |
| `vector` | 全部 elements，按 `value` 扫描 |
| `bytevector` | 无；raw 字节 |
| `closure` | `desc-ptr` 是 raw；`free[0..n-free)` 按 `value` 扫描 |
| `box` | 一个 `value` 槽 |
| `continuation` | `tag, prompt-boundary, seg-chain, winders, marks, mark-splice` 等 GC 字段；`kind/top-off/resume-addr/length/clength/flags` raw |
| `prompt` | `tag, handler, parent, winders, marks` 是 GC 字段；`seg-pos/sfp-off/resume-addr` raw 边界描述 |
| `segment` | 先扫头 `link/owner`，再按 `used`/活跃 sfp 与每帧 live-map + frame-layout 扫帧区 |
| `record` | 所有字段都是 tagged `value`；按类型码/字段窗口扫描 |

v1 没有 flonum/fxvector/flvector/bignum；如果以后加入，它们按 raw 对象处理，
不进入指针窗口。

### 6.5 栈扫描

`segment` 是特殊对象（`design/stable/05-objects.md` M17 / `scheme-abi.md` §3）：

```text
seg+0   link          ; 父段（GC 指针字段）
seg+8   owner         ; 冻结时 = continuation（GC 指针字段）；否则 0
seg+16  limit         ; raw
seg+24  used          ; raw
seg+32  flags         ; raw（bottom/frozen）
seg+40  ur.ret-addr   ; raw code
seg+48  ur.parent-sfp ; raw
seg+56  reserved      ; raw
seg+64  第一个帧
```

帧头固定 2 字（16B）：

```text
SFP[0] 返回地址（raw；指向代码侧 return point / live-map）
SFP[1] 父帧段内偏移（raw；0 = 本段最老帧）
```

扫描一个 segment：

```text
scan_segment(seg):
  scan_field(seg.link)
  scan_field(seg.owner)
  if frozen:
      top = seg.used
  else:
      top = (sfp - seg) + current_frame_size   ; 当前 safepoint 的 live-map/frame size
  p = seg + 64
  while p < seg + top:
      ret    = *(p + 0)        ; 返回地址
      meta   = live_map_for(ret or current safepoint)
      layout = frame_layout_for(meta/ret)
      ; 只扫 live-mask=1 的槽：
      for each slot i with live_mask bit i = 1:
          if slot.kind == value: scan value tag，仅 000 追踪/转发
          if slot.kind == ptr:  无条件追踪/转发
          ; raw 槽不在 live-mask 中
      p += meta.frame_size
```

- 每帧的 `frame-size` 和 `live-map` 来自代码侧返回点元数据（Chez `rp-header`
  风格）；顶层活跃帧用当前 safepoint 的 map，continuation 顶层帧用
  `resume-addr/safepoint` 对应的 map，其余帧用各帧 `SFP[0]` 指向的 return point；
- `live-map` 是精确活跃性：死槽 bit=0，即使残留合法堆指针也不会被追踪；
- 帧内存连续：调用者建帧 `new = sfp + self-frame-size`，后一帧起点等于前一帧
  起点 + 该帧 `frame-size`；
- 冻结段的 `used` 在 capture 时设为 `(sfp - seg) + frame-size`，扫描到
  `seg + used` 为止；
- 跨段链通过 segment `link` 和 `ur.parent-sfp` 遍历；
- continuation 的 `seg-chain` 指向的冻结段同样用 `scan_segment` 扫描；
- 当前活跃段通过固定在寄存器中的 `seg/sfp` 暴露给 GC 入口。

**不扫描机器 `sp` 栈**；纯 Scheme ABI 没有 C 栈参与的 Scheme 控制流。
与 Chez 的对应关系：

| | Chez | 本项目 |
|---|---|---|
| 栈元数据 | per-return-point `rp-header` + livemask + frame-size | 代码侧 per-safepoint/return-point `live-map` + `frame-layout` |
| 死槽 | 按返回点精确跳过 | 按 `live-map` 精确跳过（相同） |
| 帧头 | `SFP[0]` 返回地址 + 代码内 header | 2 字头：`SFP[0]` 返回地址、`SFP[1]` 父帧偏移 |
| 段 | continuation/stack 对象 | segment GC 对象（immobile） |

### 6.6 roots

```text
scheme roots =
  { 当前活跃段链：seg + sfp + segment.link }
  ∪ { continuation 的 seg-chain、prompt 栈 }
  ∪ { scheme globals 中 value 槽 }
  ∪ { scheme 常量图 roots（常量图在 scheme heap 中，登记为 root） }
  ∪ { 显式 root table }
  ∪ { segment.owner 等 GC 容器字段产生的内部根 }
```

- `rt` 的 raw 栈/raw 局部变量不持有 scheme heap 指针；
- scheme → rt 调用时通过显式 root 参数/root block 传递；
- GC 运行在 `rt` 栈上，只使用 raw 地址和 forwarding 信息；
- rodata 只保存不含可移动堆指针的描述符/布局/代码描述，不保存 scheme 对象
  的直接地址。

### 6.7 分配触发

```text
alloc:
  p = ap
  ap += align8(size)
  if p + size <= lim: return p
  save-current-safepoint-live-map()
  call gc-collect()       ; 在 safepoint 进入
  retry once; if still no room -> scheme-trap
```

- `ap/lim` 指向当前 semispace；
- GC 只在 safepoint 触发：
  1. `#%app` 求值完成后、跳转前；
  2. 分配点；
  3. `resume` 恢复点；
- safepoint 上所有 `value`/`ptr` 活值都在 home slot，寄存器不承载 GC root；
- GC 自身不分配 scheme heap（Cheney 的 scan/alloc 指针在 to-space 上移动，
  不调用 allocator）。

### 6.8 复制算法

```text
1. 保存/读取根：
   - 当前 seg/sfp 及 segment 链
   - continuation/prompt/globals/constants/root table
   - TC/运行时中的 scheme 值槽
2. 交换/准备 to-space：scan = alloc = to-space base
3. 对每个 root 槽调用 scan_slot：
   - raw -> skip
   - value -> tag 000 且 managed heap -> relocate
   - ptr -> 直接 relocate
4. relocate(x):
   - 如果 x 在 immobile 区：不动；但仍需扫描其字段（owner等）
   - 如果 x 在 from-space 且 header 是 forwarded：
       return forward-address
   - 复制对象到 alloc：alloc += align8(size)
   - 旧 header 写入 forwarding：
       old.header = new-address | forward-tag
       （forward-tag 只在旧 semispace GC 期间使用；新对象 header 仍低 3 位 000）
   - 返回 new-address
5. Cheney scan：
   while scan < alloc:
       obj = scan
       scan += align8(obj.size)
       scan_object(obj)  ; 更新 obj 内所有指针字段
6. 处理弱引用/特殊对象（v1 可以不做）
7. 交换 from/to；ap = to-space base；lim = to-space end
```

forwarding 的关键约束：

- forwarding 记录只出现在旧 semispace，mutator 不可见；
- 新对象 header 低 3 位恒为 `000`；
- 旧 semispace 回收后不再读取 forwarding；
- 栈段 immobile，GC 只更新帧内 `live-map` 选中的 `ptr/value` 槽中的堆指针，
  不改 `SFP[0]`、`SFP[1]`、segment 地址、continuation 的 `top-off`。

### 6.9 指针损坏检测

在 `value` 槽：

- `101`–`111`：保留 tag，视为堆损坏，进入明确错误路径；
- `100`：合法外来指针，不追踪；
- `001/010/011`：合法 fixnum/char/immediate，不追踪；
- `000`：若地址不在 managed heap 区，说明出现了“裸地址当 scheme 值”的
  编程错误，应视为损坏；GC 不应猜测，应报错/abort。

在 `ptr` 槽：

- 必须是 `tag=000` 且地址在 managed heap 区；
- 否则说明编译器槽分类错误或堆损坏。

### 6.10 GC 入口

```text
gc-collect(scheme-context ptr)
  ; rt 函数；不把 rt 世界的 x25/x26 当作 scheme ap/lim
  ; 输入：raw world context / root block 地址，内含 scheme 的
  ;       seg/slim/sfp/ap/lim、stack-link、prompt-chain、globals/root table
  ; 输出：根槽被更新，context 中 ap/lim 指向新 semispace
  ; 自身帧/局部只用 raw 槽，不持有 scheme heap 指针
```

- 进入 GC 前由 scheme→rt 边界/trampoline 保存 scheme 世界上下文并传入 raw
  指针；GC 返回后边界恢复 scheme 的 `x23–x27` 固定角色状态；
- GC 只沿 scheme 自己的段链/prompt 链/root table 扫描，不扫描 rt 段链或 rt 帧；
- 具体世界切换协议见 `scheme-overall.md §2` 与 `scheme-runtime.md §5`。

如果 GC 需要用 rt 栈/临时根，它使用：

- raw 地址；
- forwarding 表/Cheney scan 指针；
- 显式 root block（在 rt 栈或静态区，按 `ptr`/`value` 槽规则标注）。

---

## 6.11 v1 实现落地

当前落地位置与具体约定：

- `compiler/core/emit/scheme-gc.rkt` 发射 `scheme-gc`、`gc_relocate`、
  `gc_lookup_live_map` 等 raw asm helper（bring-up 临时实现；按
  `scheme-rt-boundary.md` RB2 迁到 rt `gc.collect(ctx)`）；
- `runtime/scheme/gc.rt` 已用普通 rt 模块独立实现同语义 GC core，并修正/补齐
  了生成 asm bring-up 的若干缺口：对象复制与 Cheney 步进按 8B 对齐、semispace
  溢出/非法 ptr 槽进入 `scheme-runtime-trap`、对象扫描支持 canonical type
  1/4/5/7/8/9/10/12/13/14（raw 2/3/6 跳过）、continuation `+56/+64/+72`
  冻结段链递归扫描、以及 segment header `link/owner` 扫描；压力验证见
  `runtime-rt-stress-qemu-test.rkt`（50 次 full-heap semispace 翻转 + 精确
  复制字节/死槽/raw 槽/冻结段/segment.owner 检查）。
- 独立内存区域：`compiler/core/scheme-boot.rkt` 预留
  `scheme-seg-arena`（不移动栈段 arena）与 `scheme-heap-a/b` 两块 semispace；
  `scheme-seg-ap/lim` 存在 data 变量中（不占 scheme 寄存器）；
  `scheme-heap-from/to` 及 end 变量由 boot 初始化、GC 翻转；
- `x26/x25` 只表示当前 from-space 的 `ap/lim`；`x23/x24/x27` 继续表示
  `seg/slim/sfp`；分配慢路径把前导 safepoint 的 live-map 地址写入
  `scheme-current-live-map` 后调用 `scheme-gc`，返回后重试一次，仍不足则 trap；
- forwarding 记录只用旧 semispace 的 header：`new-address | 1`（原 header
  低 3 位恒 0）；对象复制按 header 的 size 复制 header+payload，随后扫描新对象
  字段；
- v1 对象扫描窗口：
  - closure (`type=7`)：`+8 code-desc` 为 raw，仅扫 `+16..` free 字段；
  - box (`type=8`)：扫 `+8`；
  - prompt (`type=10`)：扫连续 value 窗口 `+8..+40`；`+48..` raw；
  - continuation (`type=9`)：扫 `+8..+40`；`stack` raw 指针 `+56` 指向冻结
    段链，GC 用 `top-off(+64)` 与 `resume-addr(+72)` -> `live-map` 走
    `gc_scan_stack` 扫描冻结段帧区（不移动段）；
  - winder (`type=13`)：扫 `+8..+24`，`+32 depth` raw；
  - mark (`type=14`)：扫 `+8..+24`；
- 活跃 prompt/winders/marks 链通过模块内部 control globals
  (`(%scheme-control prompt-chain/winders/marks)`) 进入
  `scheme-global-roots`，因此移动 GC 自动更新根指针；
- 进入每个段时先按 segment header 的 GC 窗口扫描 `+0 link` 与 `+8 owner`
  （`owner` 指向 continuation 时随移动 GC 更新）；冻结 continuation 的
  `+56 stack/+64 top-off/+72 resume-addr` 与 active 段链复用同一扫描器；
- 栈根扫描从当前 `sfp` 开始：顶层帧用 `scheme-current-live-map`，随后每帧用
  `SFP[0]` 返回地址经 `scheme-code-map` 精确查 `live-map`；
  `SFP[0] == underflow_entry` 时按段头 `ur.ret-addr/ur.parent-sfp` 跨段到父段，
  其余按 `SFP[1]` 父帧偏移前进，`SFP[1] == 0` 到主帧底部结束；
- 全局根由 `scheme-module-metadata-items` 发射 `scheme-global-roots`
  （count + 相对 cell offset 表），GC 逐个 value 追踪并写回；
- 当前 v1 对 tag `000` 但不在本轮 from-space 的地址直接透传，暂不报
  corruption trap（待 immobile 对象/rt 边界加入后收紧）；`ptr` 槽低 3 位非 0
  仍直接 trap；
- `compiler/tests/scheme/backend-qemu-test.rkt` 已加入 GC 压力测试：
  跨 semispace 移动后的闭包/box 存活与调用、全局根更新、动态闭包递归 +
  多段栈 overflow/underflow 下跨多次 GC 的指针更新；控制对象 v1 增加
  prompt 链/嵌套 prompt、continuation marks key/value、dynamic-wind 正常
  路径在 GC 压测下的存活与查找测试。

---

## 7. 不变量

| ID | 不变量 |
|---|---|
| SG1 | v1 GC 是指针判定与活跃性都精确、stop-the-world、单线程、semispace Cheney copying；scheme 栈段 immobile |
| SG2 | 所有 scheme heap 对象可移动；rodata 不保存指向可移动 scheme 堆对象的直接指针 |
| SG3 | Scheme 值低 3 位 tag：`000` 堆指针、`001` fixnum、`010` char、`011` immediate、`100` foreign、`101..111` 保留/损坏 |
| SG4 | `value` 槽只追踪 tag 000 且地址在 managed heap 区的值；`ptr` 槽必须是合法 managed heap 指针；`raw` 槽永不扫描 |
| SG5 | 对象字段按 `type-desc` 的 `ptr-off/n-ptr`（及 vector/closure 动态长度）扫描；raw 类型不进入指针窗口 |
| SG6 | 栈段按 segment header + 每帧 live-map/frame-layout 扫描；只扫 live-mask=1 的 value/ptr 槽，死槽/raw 槽跳过；帧按当前 return point 的 frame-size 连续步进 |
| SG7 | GC 只在 safepoint 进入；safepoint 上所有 scheme 活值都在帧槽，寄存器不是 GC root |
| SG8 | GC 自身不分配 scheme heap；复制使用 to-space 的 scan/alloc 指针，forwarding 只存在旧 semispace |
| SG9 | scheme 栈段 immobile；GC 不修改 SFP/SFP[1]/segment 地址/top-off，只更新 live 槽内堆指针 |
| SG10 | 不扫描机器 `sp` 栈；不持有 scheme heap 指针的 raw 槽不得被当作 GC 根 |
| SG11 | 与 Chez 的 tag 常量不同：不得把 Chez 的 `Sfixnump`/`Simmediatep` 编码直接搬到本项目 |
| SG12 | 指针判定必须同时满足 tag 检查与 managed heap 区间检查，禁止只凭“像地址”保守猜测 |
| SG13 | 有界 continuation/prompt 的 GC 字段按 `scheme-control.md` 扫描；GC 入口通过 raw world context 获取 scheme 栈/分配状态，不依赖 rt 的 x25/x26 语义 |
| SG14 | 栈扫描使用精确 live-map：GC 只扫当前 safepoint/return point 活跃的 value/ptr 槽，死槽不保活；帧内不存 layout 指针 |

---

## 8. 与 Chez 的对照

| 维度 | Chez | 本项目 |
|---|---|---|
| GC 类型 | 分代；copying + 必要时 mark/sweep；可并行 sweep | v1 精确 STW 单线程 semispace copying |
| 指针 tag | fixnum 000 / pair 001 / flonum 010 / symbol 011 / closure 101 / immediate 110 / typed 111 | heap ptr 000 / fixnum 001 / char 010 / immediate 011 / foreign 100 |
| 堆区确认 | segment 表 `MaybeSegInfo(ptr_get_segment(p))` | semispace/managed heap 区间 + immobile 区 |
| 对象形状 | `mkgc.ss` 生成 C 遍历；type field / pm / stencil mask / reloc | `type-desc` 的 `ptr-off/n-ptr` + 动态长度规则 |
| 栈元数据 | return point `rp-header` + livemask + frame-size | 代码侧 per-return-point `live-map` + `frame-layout` |
| 栈扫描精度 | per-return-point 精确 | per-return-point/safepoint 精确（死槽不保活） |
| 栈段 | continuation stack 对象 + `copy_stack` | `segment` immobile GC 对象 + 帧区扫描 |
| 写屏障 | dirty card + remembered set + `remember` | v1 无分代，不需要 write barrier |
| C 栈 | 不扫描；C↔Scheme 用 cchain 桥接 | 纯 Scheme ABI 无 C 栈参与控制流；FFI 将来走独立 adapter |
| GC 分配 | 不分配；使用 to-space/forwarding | 不分配；Cheney scan/alloc 指针 |

---

## 9. 后续演进

后续如需要，可在不改变基础帧/返回 ABI 的前提下增加：

1. **更细粒度 live-map 优化**：v1 已是 per-safepoint/return-point 精确 map；后续可做 compact header、大帧 bignum mask、按代码热点缓存 map 等；
2. **分代 GC**：增加 age/remembered/dirty card 或 write barrier，但需要同步
   对象头 `gc` 位与类型描述；
3. **大对象/immobile 区**：把大对象、segment 等 immovable 对象独立管理；
4. **弱引用/finalizer/guardian**：在 Cheney 复制完成后增加 weak/ephemeron 阶段；
5. **flonum/fxvector/flvector/bignum** 等 raw 类型：加入类型目录但保持不扫指针；
6. **并行/增量 GC**：需要重新定义 safepoint、root 快照与写屏障协议。
