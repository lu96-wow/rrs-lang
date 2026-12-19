# scheme GC：Chez 参考、精确指针判定与移动 GC 设计

> 状态：设计稿 + v1 精确 GC 已实现 + **第一版冻结见 `scheme-v1.md §4–§5`**
> （closure/box/prompt/continuation/winder/mark 对象扫描、精确栈/全局根扫描、
> 有界帧切片 snapshot 扫描、moving 更新、双 semispace）。v1 栈模型为固定单栈 +
> 从 prompt 帧边界到 top-end 的帧切片 snapshot；旧稿中的多段栈链/underflow 为后续演进。精确槽级 live-map 与
> frame-layout/code-map 元数据见 `scheme-core-ir.md`；固定单栈 A/B 栈块与有界
> 帧切片 snapshot 控制语义已实现；generation/weak 与整栈（非有界）snapshot 仍待后续。
> 目标位置是 `compiler/` 的 scheme consumer。
> 本文分两部分：
> 1. 记录 Chez Scheme 的 GC 工作方式与指针判定机制（源码依据）；
> 2. 给出本项目纯 Scheme ABI 下的 GC 设计：精确、stop-the-world、单线程、
>    semispace copying，scheme 活动 A/B 栈块按 Chez copy_stack 搬移；snapshot
>    stack-block 位于固定 immobile snapshot arena，由 GC 精确扫描并 mark/sweep
>    回收到 free-list（不随 GC 搬移）。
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
  scheme 固定单栈由 A/B 两个可搬移栈块组成，帧随栈块一起搬移；
  continuation 快照为 prompt 帧边界到 top-end 的有界帧切片 stack-block，
  内容只读；位于固定 immobile snapshot arena，GC 不搬移块，只扫描/回收
  固定双 semispace（首版默认各 64 KiB）；耗尽 fatal
  严格 corruption trap（tag 101..111 / 非法 tag000 / 非法 ptr）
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
- 活动固定栈块可整体搬移（Chez copy_stack 模型），帧内只用 seg-relative 链接，
  GC 搬移后更新 ctx/boundary-state/prompt 的栈基址并原地更新 live 槽内堆指针；
  快照 stack-block 位于固定 immobile snapshot arena，GC 原地扫描并更新
  continuation.stack/owner 与 live 槽堆指针，并通过 mark/sweep 维护 free-list；
- 常量图在 scheme heap 中建立（由编译生成的 scheme 初始化代码构造）并登记
  global roots，rodata 中不放指向可移动堆的指针；
- GC 运行在 `rt` 栈上，只使用 raw 地址与 forwarding 信息，GC 自身不分配
  scheme heap；
- snapshot arena 通过 GC mark/sweep 回收不可达 snapshot block 并重建 free-list
  （`runtime-state+56`）；分配优先 free-list（first-fit + 按需切分），否则 bump；
  free-list 与 bump 都无法满足 live snapshot 时打印 `SNAPSHOT OVERFLOW` 停机；
  snapshot 池化/压缩留作后续。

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

其中 `managed scheme heap 区域` 在 v1 中严格为当前 from-space/to-space
（可移动对象区）；scheme 值不得直接指向 segment/snapshot（它们只以 raw 段指针
出现在 raw 槽/对象 raw 字段），因此 tag `000` 不在 from/to 即损坏 trap。
未来若引入 immobile scheme value 对象，再增加显式 immobile 区间。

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
| `closure` (type 7) / `case-closure` (type 18) | `desc-ptr`/`case-desc-ptr` 是 raw；`free[0..n-free)` 按 `value` 扫描 |
| `box` | 一个 `value` 槽 |
| `continuation` | `tag, prompt-boundary, winders, marks, mark-splice` 等 GC 字段；`kind/stack/top-off/resume-addr/flags` raw |
| `prompt` | `tag, handler, parent, winders, marks` 是 GC 字段；`seg-pos/sfp-off/resume-addr` raw 边界描述 |
| `segment` | 活动固定栈块/有界快照切片：活动栈块按 copy_stack 搬移后，从顶层帧按每帧 live-map + frame-layout 沿 `SFP[1]` 扫描；snapshot 在固定 arena 内原地扫描，从 `stack+top-off` 扫到 `stack+off` 边界帧；两者扫描后按精确 live-map 更新堆指针 |
| `record` | 所有字段都是 tagged `value`；canonical type 12 与 user `>=32` 均扫 `+8..size`；v1 无需运行时 type-desc 表 |
| `bignum` (type 15) | 无指针；`+8 sign`、`+16 limb count`、`+24` 起 raw 32-bit limbs |
| `hash` handle (type 16) | 只扫 `+16` storage 指针 |
| `hash` storage (type 17) | `+8 capacity`/`+16 count` raw；`+24..size` 的 key/value 表逐槽按 value 扫描 |

bignum 按 raw 对象处理，不进入指针窗口；hash handle/storage 已加入精确扫描分支。
GC 遇到未实现的保留 type（19..31 或未知类型）进入 fatal trap；
user record type `>=32` 按全字段 value 扫描。

### 6.5 栈扫描

v1 有两类栈视图：固定活动栈（A/B 可搬移栈块）与有界 continuation snapshot
（prompt 帧边界 off 到 top-end 的帧切片 stack-block，位于 immobile snapshot
arena，GC 原地扫描并 mark/sweep 回收）。两者都使用同一个帧扫描器：

```text
scan_stack(seg, top_frame, top_lm):
  scan_field(seg.link)       ; 段头 +0（v1 固定栈为 0）
  scan_field(seg.owner)      ; 段头 +8（snapshot 指向 continuation）
  frame = top_frame
  lm = top_lm
  loop:
    layout = frame_layout_for(lm)
    for i in 0..live-map.nslots-1:
      if live-mask bit i == 1:
        slot = frame + slot-table[i].offset
        kind = slot-table[i].kind  ; 0 raw, 1 value, 2 ptr
        if kind == value: 按 tag 判定，仅 tag 000 且 managed =>
                           relocate from-space / forwarding
        if kind == ptr:   必须合法 tag000 managed，relocate
        if kind == raw:   跳过
    ret = frame[0]          ; 返回地址
    parent-off = frame[1]   ; 父帧段内偏移
    if parent-off == 0: stop
    frame = seg + parent-off
    lm = code_map_lookup(ret)
```

- 帧头固定 2 字（16B）：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；
- **活动栈**：`seg = ctx.scheme-seg`、`top_frame = ctx.scheme-sfp`、
  `top_lm = ctx.scheme-live-map`（跨世界 rt 边界调用期间则由 rt 入口的 hidden
  `boundary-state*` 提供 live-map 与 saved scheme 状态）；`SFP[1]==0` 到主帧底部结束；
- **有界快照切片**：`seg = continuation.stack`、
  `top_frame = seg + continuation.top-off`、
  `top_lm = code_map(continuation.resume-addr)`；沿 `SFP[1]` 扫描到
  `seg + continuation.off` 的 prompt 所属完整帧为止，不再跟随 slice 外父帧；
- snapshot stack-block 位于固定 immobile snapshot arena（不搬移）；GC 扫描
  live continuation 指到的 snapshot 时置 header live bit，只更新其活槽中的堆指针
  与 `owner`，不改 `SFP[0]/SFP[1]/off/top-off/used`；Cheney 扫描后 sweep
  `[snapshot-base, ap)`，清除 live bit 并把不可达 block 挂回 free-list；
- v1 正常没有多段 underflow；段头 `link/ur.*` 与 underflow 检查保留作未来多段
  扩展；v1 扫描器遇到非法 `parent-off`/缺失 live-map 进入 fatal trap；
- 不扫描机器 `sp` 栈；rt 栈/rt 帧不进入 scheme 扫描。

与 Chez 的对应关系：

| | Chez | 本项目 v1 |
|---|---|---|
| 栈元数据 | per-return-point `rp-header` + livemask + frame-size | 代码侧 per-safepoint/return-point `live-map` + `frame-layout` |
| 死槽 | 按返回点精确跳过 | 按 `live-map` 精确跳过 |
| 帧头 | `SFP[0]` 返回地址 + 代码内 header | 2 字头：`SFP[0]` 返回地址、`SFP[1]` 父帧偏移 |
| 栈形态 | 多段 continuation stack + copy_stack | 固定单栈（A/B 可搬移栈块）+ 有界帧切片 snapshot（immobile arena，GC 原地扫描并 mark/sweep 回收） |

### 6.6 roots

```text
scheme roots =
  { 固定活动栈：ctx.scheme-seg + ctx.scheme-sfp + 当前 live-map }
  ∪ { continuation 的有界帧切片 snapshot（含 snapshot.owner/[off,top-off] 帧区） }
  ∪ { scheme globals 中 value 槽（含隐藏常量 globals） }
  ∪ { 显式 root table }
  ∪ { segment/snapshot header 的 link/owner 等 GC 字段 }
```

- `rt` 的 raw 栈/raw 局部变量不持有 scheme heap 指针；
- scheme → rt 调用时所有 scheme 活值在 home 槽，当前 return-point live-map 写入
  该调用点的 frame-local `boundary-state+0` 并把 state 指针作为 rt 隐藏尾参数；
  不再写全局 `world-context.scheme-live-map`；跨世界只传 raw 标量/地址；
- GC 运行在 `rt` 栈上，只使用 raw 地址和 forwarding 信息；
- rodata 只保存不含可移动堆指针的描述符/布局/代码描述；复合常量图由 scheme
  初始化代码构造在 scheme heap，并通过 hidden globals 进入 global roots。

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
- 活动栈块按 Chez copy_stack 整体搬移；GC 更新 ctx/boundary-state/prompt 的
  栈基址与块内帧的 `SFP[0]` 相对偏移语义，不改 continuation 的 `off/top-off`；
  snapshot block 位于固定 immobile arena 不搬移，GC 只扫描并更新 owner/live 槽
  堆指针，并在 Cheney 扫描后 sweep 不可达 block 重建 free-list。

### 6.9 指针损坏检测

v1 采用严格判定（去掉早期“tag000 不在 from-space 直接透传”的临时宽容）：

在 `value` 槽：

- `101`–`111`：保留 tag，视为堆损坏，进入 fatal trap；
- `100`：合法外来指针，不追踪；
- `001/010/011`：合法 fixnum/char/immediate，不追踪；
- `000`：必须落在 from-space（未转发则复制/已转发取 forwarding）或 to-space
  （GC 中已迁移对象）；否则视为“裸地址当 scheme 值”，进入 fatal trap。

在 `ptr` 槽：

- 必须是 `tag=000` 且落在 from-space/to-space（v1 无 immobile value 区）；
- 否则 trap。

`raw` 槽永不扫描，内容可为任意机器字。

### 6.10 GC 入口

```text
gc-collect-boundary(boundary-state*)
  ; rt 函数；不把 rt 世界的 x25/x26 当作 scheme ap/lim
  ; 输入：per-call boundary-state 地址（scheme caller frame 内 64B raw 槽）：
  ;   +0 live-map (may-gc?)、+8 ctx、+16/+24/+32 saved scheme seg/slim/sfp、
  ;   +40/+48 saved scheme heap-lim/ap
  ; 通过 ctx 读取 scheme-runtime-state/code-map/underflow-entry/global-roots；
  ; 搬移/扫描 scheme 活动栈块、继续扫描有界 snapshot 切片与全局根、翻转 semispace，
  ; 并 sweep 不可达 snapshot block 重建 free-list；
  ; 输出：根槽与 snapshot 帧槽原地更新，新 heap lim/ap 写回 boundary-state
  ; 自身帧/局部只用 raw 槽，不持有 scheme heap 指针
```

- 边界调用点把 ctx 与 scheme 状态保存在 per-call `boundary-state` 并经隐藏
  trailing raw 8B 参数传给 rt；GC 返回后 scheme 边界 ret-label 从 state 恢复
  `x23–x27`，其中 `x25/x26` 是 GC 后新的 to-space lim/ap；
- GC 只沿 scheme 固定活动栈、continuation snapshot、global roots 扫描，不扫描
  rt 栈/rt 帧；
- 具体世界切换/边界协议见 `scheme-v1.md §3`、`scheme-rt-boundary.md §4–§5`；
  GC 自身不分配 scheme heap；snapshot stack-block 空间由 GC sweep 标记/回收并
  维护 free-list（+56），分配优先复用 free-list 否则 bump。

如果 GC 需要用 rt 栈/临时根，它使用：

- raw 地址；
- forwarding 表/Cheney scan 指针；
- 显式 root block（在 rt 栈或静态区，按 `ptr`/`value` 槽规则标注）。

---

## 6.11 v1 实现落地

当前落地位置与具体约定：

- 生成 asm 的 `compiler/core/emit/scheme-gc.rkt` 已删除；alloc slow path 与
  may-gc 边界调用改由 rt `runtime/scheme/gc.rt` 的 `gc-collect-boundary`
  （hidden `boundary-state*` 参数）调用 `gc-collect-stack` 完成精确 GC；
- `runtime/scheme/gc.rt` 已用普通 rt 模块独立实现同语义 GC core，并修正/补齐
  了生成 asm bring-up 的若干缺口：对象复制与 Cheney 步进按 8B 对齐、semispace
  溢出/非法 ptr 槽进入 `scheme-runtime-trap`、对象扫描支持 canonical type
  1/4/5/7/8/9/10/12/13/14（raw 2/3/6 跳过）、continuation `+56/+64/+72`
  有界帧切片 snapshot/栈块帧区递归扫描、以及 segment header `link/owner` 扫描；压力验证见
  `runtime-rt-stress-qemu-test.rkt`（50 次 full-heap semispace 翻转 + 精确
  复制字节/死槽/raw 槽/冻结段/segment.owner 检查）。
- 独立内存区域：`compiler/core/scheme-boot.rkt` 预留 `scheme-seg-arena`
  （由 `runtime/scheme/world_init.rt` 拆成 A/B 两个固定栈块）、
  `scheme-snapshot-arena` 与 `scheme-heap-a/b` 两块 semispace；
  `scheme-seg-ap/lim` data 变量仅保留兼容（当前不使用）；64B
  `scheme-runtime-state` 保存 heap from/to、snapshot-arena ap/lim、
  gc-alloc 与 snapshot free-list（+56）；snapshot arena base 保存在
  `world-context+88`（复用退役 scheme-resume 槽位；0 表示 legacy RB1 禁用 sweep），
  boot 初始化、GC 翻转/回收；
- `x26/x25` 只表示当前 from-space 的 `ap/lim`；`x23/x24/x27` 继续表示
  `seg/slim/sfp`；分配慢路径与显式 may-gc 调用共用
  `scheme.gc/gc-collect-boundary`（per-call `boundary-state` + hidden trailing
  参数），GC 返回后写回新 `ap/lim` 并重试一次，仍不足则 trap；
- forwarding 记录只用旧 semispace 的 header：`new-address | 1`（原 header
  低 3 位恒 0）；对象复制按 header 的 size 复制 header+payload，随后扫描新对象
  字段；
- v1 对象扫描窗口：
  - closure (`type=7`) / case closure (`type=18`)：`+8 desc/case-desc` 为 raw，仅扫 `+16..` free 字段；
  - box (`type=8`)：扫 `+8`；
  - prompt (`type=10`)：扫连续 value 窗口 `+8..+40`；`+48..` raw；
  - continuation (`type=9`)：扫 `+8..+40`；96B 布局的 `stack` raw 指针 `+56`
    指向有界 snapshot stack-block，GC 用 `off(+64)`/`top-off(+72)` 与
    `resume-addr(+80)` -> `live-map` 走 `gc-scan-bounded-stack` 从顶层帧精确
    扫描到 `stack+off` 边界帧为止（旧 88B fixture 布局仍保留兼容扫描分支）；
  - winder (`type=13`)：扫 `+8..+24`，`+32 depth` raw；
  - mark (`type=14`)：扫 `+8..+24`；
- 活跃 prompt/winders/marks 链通过模块内部 control globals
  (`(%scheme-control prompt-chain/winders/marks)`) 进入
  `scheme-global-roots`，因此移动 GC 自动更新根指针；
- 进入每个段时先按 segment header 的 GC 窗口扫描 `+0 link` 与 `+8 owner`
  （`owner` 指向 continuation 时随移动 GC 更新）；冻结 continuation 的
  `+56 stack/+64 top-off/+72 resume-addr` 与 active 栈复用同一扫描器；
- 栈根扫描从当前 `sfp` 开始：顶层帧用当前 boundary-state 的 live-map（或
  `ctx.scheme-live-map` 兼容路径），随后每帧用 `SFP[0]` 返回地址经
  `scheme-code-map` 精确查 `live-map`；
  v1 固定单栈在 `SFP[1] == 0` 结束；underflow 跨段分支保留作未来多段扩展；
  有界 snapshot 切片用 continuation `resume-addr` 查顶层 live-map，并从
top-off 扫到 off 边界帧；
- 全局根由 `scheme-module-metadata-items` 发射 `scheme-global-roots`
  （count + 相对 cell offset 表），GC 逐个 value 追踪并写回；
- 第一版冻结设计将 corruption 策略收紧为严格 trap（tag `101..111`、非法 tag
  `000`、非法 `ptr` 槽均 fatal）；`runtime/scheme/gc.rt` 已按该策略实现
  `scheme-runtime-trap`（含对象 size/type、semispace 溢出、非法栈槽检查）；
- `compiler/tests/scheme/backend-qemu-test.rkt` 已加入 GC 压力测试：
  跨 semispace 移动后的闭包/box 存活与调用、全局根更新、动态闭包递归 +
  固定栈溢出诊断与 GC 压测下跨多次 GC 的指针更新；控制对象 v1 增加
  prompt 链/嵌套 prompt、continuation marks key/value、dynamic-wind 正常
  路径在 GC 压测下的存活与查找测试。

---

## 7. 不变量

| ID | 不变量 |
|---|---|
| SG1 | v1 GC 是指针判定与活跃性都精确、stop-the-world、单线程、固定双 semispace Cheney copying；scheme 活动 A/B 栈块可整体搬移；snapshot block 位于 immobile snapshot arena（不搬移，GC sweep 回收） |
| SG2 | 所有 scheme heap 对象可移动；rodata 不保存指向可移动 scheme 堆对象的直接指针 |
| SG3 | Scheme 值低 3 位 tag：`000` 堆指针、`001` fixnum、`010` char、`011` immediate、`100` foreign、`101..111` 保留/损坏 |
| SG4 | `value` 槽只追踪 tag 000 且地址在 managed heap 区的值；`ptr` 槽必须是合法 managed heap 指针；`raw` 槽永不扫描 |
| SG5 | 对象字段按 canonical type 窗口（及 vector/closure 动态长度）扫描；record type12 与 user `>=32` 全字段 value 扫描；raw 类型不进入指针窗口；v1 无运行时 type-desc 表 |
| SG6 | 固定活动栈与有界帧切片 snapshot 按 segment header + 每帧 live-map/frame-layout 扫描；只扫 live-mask=1 的 value/ptr 槽，死槽/raw 槽跳过；活动栈沿 `SFP[1]` 到 0，snapshot 到 `off` 边界帧为止 |
| SG7 | GC 只在 safepoint 进入；safepoint 上所有 scheme 活值都在帧槽，寄存器不是 GC root |
| SG8 | GC 自身不分配 scheme heap；复制使用 to-space 的 scan/alloc 指针，forwarding 只存在旧 semispace |
| SG9 | scheme 活动栈 A/B 栈块按 Chez copy_stack 搬移并更新 ctx/boundary-state/prompt 栈基址（帧内 seg-relative 链接不变）；snapshot block 在 immobile arena 内原地扫描，GC 更新 live 槽堆指针与 owner，sweep 回收不可达 block 到 free-list；snapshot 扫描范围由 off/top-off 限定 |
| SG10 | 不扫描机器 `sp` 栈；不持有 scheme heap 指针的 raw 槽不得被当作 GC 根 |
| SG11 | 与 Chez 的 tag 常量不同：不得把 Chez 的 `Sfixnump`/`Simmediatep` 编码直接搬到本项目 |
| SG12 | 指针判定必须同时满足 tag 检查与 managed heap 区间检查；v1 严格 trap 非法 tag `101..111`/非法 tag `000`/非法 ptr，禁止保守猜测或静默透传 |
| SG13 | 有界 continuation/prompt 的 GC 字段按 `scheme-control.md` 扫描；snapshot 通过 continuation `+56 stack/+64 off/+72 top-off/+80 resume-addr` 扫描；GC 入口从独立 `world-context` 段读取栈/分配/元数据状态，不依赖 rt 的 x25/x26 语义 |
| SG14 | 栈扫描使用精确 live-map：GC 只扫当前 safepoint/return point 活跃的 value/ptr 槽，死槽不保活；snapshot block 由 GC mark/sweep 回收，真正耗尽（free-list+bump 均无可用）时 fatal；帧内不存 layout 指针 |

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
| 栈段 | continuation stack 对象 + `copy_stack` | 活动 A/B 栈块可整体搬移；有界帧切片 snapshot stack-block 在 immobile arena 内扫描/回收 |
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
