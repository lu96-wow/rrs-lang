# rt 后端：活跃性、干涉图与寄存器分配

> 状态：B1–B9 已实现，并已追加 spill 槽复用、const remat、加权 move hint、
> barrier 权重、dead-pure DCE、spill-plan 寄存器段、栈 overflow/underflow、
> tailcall 与 inline asm。代码在 `compiler-rebuild/core/`，测试在
> `compiler-rebuild/tests/core/backend-test.rkt`、
> `tests/core/frame-emit-test.rkt`、`tests/core/image-qemu-test.rkt`、
> `tests/core/spill-plan-test.rkt`、`tests/core/tailcall-test.rkt`、
> `tests/core/asm-test.rkt`。
> 本文与 `rt-spill-plan.md` 一起细化 `rt-overall.md §8` 的数据形状与算法；
> 冲突时以当前实现与两文细节为准，并回写 `rt-overall.md`。

---

## 0. 结论

后端分析全部改成：

```text
dense id + bitset + fold
```

而不是：

```text
Racket 对象身份 + eq? hash + set! 累积
```

具体改动：

1. vreg 用 `0..n-1` 的整数 id；block 用布局顺序的整数 id；指令位置用扁平
   `pos`。所有排序、着色、spill 选择都按 id，不再按字符串 key。
2. `live-info` 保存**块级** `live-in/live-out`、`call-live`、`barrier-sites`
   与 `dead-pure`；`live-before/live-after` 不再是 pass 数据，而是对块做一次
   反向 fold 的派生视图。
3. 干涉图从分配器里拆出来，成为一个独立纯函数，输出显式数据 `ra-problem`。
   分配器只消费 `ra-problem`，不认识 core IR、liveness、槽、类型。
4. `call-live` 直接进入 `forced-spill`，不参与颜色竞争；代价模型不再需要
   “跨 call 减权重”。
5. spill 槽由独立 `spill-slots` pass 分配，段规划由独立 `spill-plan` pass
   生成；`materialize` 只做纯重写（按 plan 插 load/store，fallback 逐次
   scratch）。
6. 指令操作数角色写成数据表 `op-schema`；liveness、verify、materialize 共用
   同一张表，不再各自写一份 `case`。

目标不是把旧 `compiler/mir` 的代码搬过来，而是保留它的正确结论，换掉表示。

---

## 1. 旧实现哪些结论保留，哪些结构丢掉

| 维度 | 旧 `compiler/` | 新 `compiler-rebuild/` |
|---|---|---|
| 身份 | `mir-vreg` 对象 + `eq?` hash + 字符串 key | 整数 vreg id |
| 活集 | 每位置一个 `eq?` hash | 块级 bitset；逐位置活集是派生算法 |
| 逐位置活集 | `live-before/after` 是阶段数据 | 不再存，反向 fold 现场算 |
| 干涉图 | `alloc-node` + live-event 混在分配文件 | 独立 `interference` pass，输出 `ra-problem` |
| 着色 | `explain-color` 在对象图上工作 | 纯函数 simplify/select 在整数 id 上工作 |
| call | barrier save/restore + 代价减权 | `call-live -> forced-spill` |
| ranges | liveness 产物 | v1 不需要；将来作为派生视图 |
| spill 槽 | materialize 内部 `fresh` / 帧槽 | 独立 `spill-map`（槽复用/参数 home/remat） |
| scratch | 忙集里找分配寄存器 + 分段保留 | 固定 `x5/x6/x7` 逐次 fallback，段缓存用候选寄存器 |
| 物化 | 段规划 + 常量 remat + 帧槽 + 重写 | `spill-plan` 显式段 + 常量 remat + `materialize` 纯重写 |
| 确定性 | 字符串排序 + hash 遍历 | 整数 id + 显式排序（moves/adj/candidates） |

保留的正确结论：

- 一次 liveness、一次分配；spill 只是节点离图，不重算活集。
- 干涉边是 `defs × (live-after ∪ defs)`，不是 `defs × live-before`；
  这样 `mov d,s` / `add d,a,b` 允许 `d` 与最后一次读的源同色。
- 跨 call 存活的值在本 ABI 下必须离开寄存器。
- `materialize` 在分配之后，插入的 load/store 只用物理寄存器，不产生新 vreg。
- 帧布局在 materialize 之后一次定稿。

丢掉的旧结构：

- 参数“入口已活、函数内无 def”的 orphan 补丁；
- `call` 的 `save-count` 负权重；
- 每位置活集表；
- `fresh` 槽与区间合并；
- 段内常驻 scratch 与分配寄存器混用；
- `explain-color` 在没有可 spill 节点时提前结束 simplify，依赖调用方事后检查；
  新实现把“不可满足”作为 simplify 的直接结果。

---

## 2. 后端前提

这些是 core IR / lower 必须保证的，不是分配器临时修补的：

1. **vreg id 稠密**：函数内 `0..n-1`，无空洞。`storage-plan` 和 `lower` 负责
   顺序分配；`core verify` 检查。
2. **block id 稠密**：CFG 按 core IR 的 block 布局顺序编号 `0..b-1`；
   core IR 里的 label 只用于诊断和分支目标解析。不可达块在 lower 之后已经 prune，
   进入后端的 CFG 只有可达块。
3. **pos 扁平**：block 按 id 顺序拼接，每条指令（含 terminator）一个 pos。
4. **每个 vreg 至少有一个 def**，且 `live-in(entry) = ∅`。
   标量形参在 entry block 有显式 `load`，所以参数 vreg 有入口 def；
   不需要“入口活值团”补丁。`core verify` 检查这条。
5. **slot/global 不进入 vreg 活跃集**。只有 `(v id)` 参与分析；
   `(s id)` 的读写由指令语义表达，不参与分配。
6. **inline asm 已接入**：`fixed` / `unspillable` 由 asm 的 `fixed-reg` 产生；
   asm 的 reads/writes 直接来自分析结果，额外用 asm all-vregs clique 表达
   fixed 活跃整个 asm；不改变普通指令的数据流。
7. **候选寄存器集统一**。v1 所有可着色 vreg 共用同一个 16 元候选列表。
   预着色节点是唯一例外；它们不进入 simplify。
8. **所有集合输出为排序列表或 bitset**，不输出 hash 迭代顺序。

---

## 3. 数据契约

### 3.1 bitset

活集和邻接都可以用 bitset 表达。作为 s-exp 的形状固定为：

```scheme
(bits n (w0 w1 ... w_{m-1}))
;; n : vreg 数量
;; m = ceil(n / 32)
;; w : 0..2^32-1，第 i 位表示 vreg i；低位在低 word
```

约定：

- 长度固定为 `m`，不裁剪尾零，`equal?` 可直接比较。
- 空集是 `(bits n (0 ... 0))`。
- 内部算法可以用 `vector` 原地累加；跨 pass 输出必须是上面的 s-exp。
- 公开辅助：

```scheme
(bits-empty n)
(bits-full n)
(bits-member? b i)
(bits-add b i)
(bits-remove b i)
(bits-union a b)
(bits-diff a b)
(bits-intersect a b)
(bits=? a b)
(bits->ids b)          ; 升序 (listof id)，测试/诊断用
(ids->bits n ids)
```

`bits->ids` 是唯一允许把活集展开成列表的地方；内部流程不要反复列表化。

### 3.2 cfg

```scheme
(cfg
  (entry 0)
  (blocks
    ((0 label (1 2) () 0)          ; id label succs preds depth
     (1 label (3) (0) 0)
     ...))
  (rpo (0 1 3 2))
  (positions ((0 0 5) (1 5 9) ...)))  ; block id, first-pos, end-pos（不含）
```

- `succs` / `preds`：升序 block id，不重复。
- `depth`：自然循环嵌套深度，代价模型用。
- `rpo`：确定性遍历顺序。
- `positions`：扁平 pos 区间；`end = first + 指令数（含 term）`。

CFG 是 core IR 的只读派生数据。构造时一次确定 block id，后续不再重编号。

### 3.3 live-info

```scheme
(live-info
  (nvregs 42)
  (live-in  (bits0 bits1 ...))     ; 索引 = block id
  (live-out (bits0 bits1 ...))     ; 索引 = block id
  (call-live (3 7 9))              ; 升序 vreg id；所有 call barrier 并集
  (barrier-sites ((pos kind (v ...)) ...)) ; kind = call | tailcall | asm
  (dead-pure (pos ...)))           ; 纯指令且唯一结果在 live-after 不活跃
```

保存的结果：

- 块级不动点；
- 每个 call barrier 的 `live-after − defs` 并集；
- barrier sites（call/tailcall/asm 逐位置记录）；
- dead-pure 位置（供 DCE 删除）；
- `nvregs`；`cfg` 是独立 leaf，不在 live-info 内嵌；需要 cfg 的 fold/consumer
  显式接收 `fun + cfg + live-info`。

不保存：

- 每位置 `live-before/live-after`；
- 每个位置全部 `uses/defs` 表（`instr-reads/writes` + 反向 fold 即得）；
- ranges；
- clobbers 表。

`verify-live-info` 会用反向 fold 复核 barrier-sites、call-live、dead-pure 和
每块 `live-in = use ∪ (live-out − def)`。

### 3.4 ra-problem

干涉图构造的输出，分配器的唯一输入：

```scheme
(ra-problem
  (nvregs 42)
  (k 16)
  (candidates (x8 x9 x10 x11 x12 x13 x14 x15
               x16 x17 x18 x19 x20 x21 x22 x28))
  (adj ((1 4) (0 2) ...))          ; 索引 = vreg id，升序邻接表
  (fixed ((5 x10) ...))            ; 预着色（来自 asm fixed-reg）
  (forbidden ((7 (x8 x9)) ...))    ; 额外禁用色
  (forced (3 7 9))                 ; call-live；不参与着色
  (spillable (0 1 2 4 6 ...))      ; 可 spill 的节点
  (unspillable ())                 ; 目前为空；fixed 单独列出
  (cost (4 8 0 12 ...))            ; 索引 = vreg id，非负整数
  (moves ((1 0 6) ...)))           ; 加权 mov hint：((v1 v2 weight) ...)
```

规则：

- `adj[v]` 升序、无重复、无自环、对称。
- `forced` 节点已经**不在图里**：`adj[v] = '()`，也不出现在 `spillable`；
  分配后 `forced ⊆ spilled`。
- `fixed` 节点留在图里，参与邻居度数，但不进 simplify；`fixed` vreg 不可
  spill，进 `unspillable` 列表并预填 `colors`。
- `spillable` 与 `unspillable` 不交，且 `forced` 不属于两者。
- `k = (length candidates)`；候选 16 个包含 `x10`（`rv` 只在返回边界特殊）。
- `cost` 非负；`moves` 唯一表示为加权三槽，`interference` 必须显式传入
  `weights`，无隐式 weight=1 回退。

### 3.5 allocation

```scheme
(allocation
  (colors ((0 x8) (2 x9) ...))     ; 升序 vreg id
  (spilled (1 3 7 ...))            ; 升序；包含 forced
  (forced (3 7 ...))               ; spilled 的子集，诊断用
  (stats ((k 16) (nodes 12) (colored 10) (spilled 2))))
```

不变量：

- 每个 vreg 要么在 `colors`，要么在 `spilled`。
- `forced ⊆ spilled`。
- `colors` 的每个 preg 属于 `candidates`。
- 任一相邻节点不同色；固定色不冲突。

### 3.6 spill-map

spill 槽在分配之后、materialize 之前确定：

```scheme
(spill-map
  (slots ((slot 13 b32 spill "x")
          (slot 14 (ptr 8) spill "p")
          ...))               ; 新建 home 槽定义
  (homes ((1 13) (3 14) ...)) ; vreg -> home slot-id
  (remat ((5 (i 7)) ...)))    ; 可选：唯一 def 是纯 const 的 spilled vreg
```

- `spilled` 中除 remat 外的 vreg 需要 home 槽；按 vreg id 升序处理。
- 同 `(size align)` 类别的 spilled vreg 在不干涉时可复用槽；优先
  move-related 已分配槽；标量参数槽在唯一入口 load 且无其他引用时可作为
  home 复用。
- 唯一 def 是纯 `const`（imm 指向 global/code 也可）且未被 asm bind 的
  vreg 进入 `remat`，不占槽。
- slot id 从 core fun 已有槽之后继续递增；类型来自 vreg 表。
- `spill-map.slots` 是新建槽定义，`spill-map.homes` 是 vreg→slot-id 映射
  （可复用已有参数槽）；新建槽追加进 core fun slots，frame layout 之后统一给 offset。
- `materialize` 只把 `(v id)` 换成槽/常量/物理寄存器，不负责建槽。

### 3.7 final IR

与 core IR 同形状，但：

- `vregs` 为空；
- 指令里没有 `(v id)`；
- 值操作数是 `(p preg)` / `(s id)` / `(i n)` / `(g label)` / `(c label)`；
- `slots` 包含参数、局部、聚合、sret、spill。

---

## 4. 指令操作数 schema

### 4.1 为什么用 schema

旧实现把 `reads/defs` 写在 liveness 的 `case` 里，materialize 又写一遍操作数位置，
verify 再写一遍。三处漂移就会产生“分析认为不是 use，物化却读它”的错误。

新实现只有一张表：

```scheme
(op-schema
  (const      (args (0 dst-mem) (1 const))            (max-scratch 0))
  (mov        (args (0 dst-mem) (1 value))            (max-scratch 1))
  (binop      (args (1 dst) (2 value) (3 value))      (max-scratch 3))
  (cmp        (args (1 dst) (2 value) (3 value))      (max-scratch 3))
  (norm       (args (0 dst) (1 value) (2 type))       (max-scratch 2))
  (lea        (args (0 dst) (1 addr) (2 value))       (max-scratch 3))
  (load       (args (1 dst) (2 addr) (3 imm))         (max-scratch 2))
  (store      (args (1 addr) (2 imm) (3 mem-value))   (max-scratch 1))
  (copy-bytes (args (0 addr) (1 addr) (2 imm))        (max-scratch 2))
  (zero-bytes (args (0 addr) (1 imm))                 (max-scratch 1))
  (global-get (args (0 dst) (1 global))               (max-scratch 1))
  (global-set (args (0 global) (1 mem-value))         (max-scratch 0))
  (brz        (args (0 value) (1 label) (2 label))    (max-scratch 1))
  (brnz       (args (0 value) (1 label) (2 label))    (max-scratch 1))
  (ret        (args (0 mem-value))                    (max-scratch 0))
  (jump       (args (0 label))                        (max-scratch 0)))
```

`call` / `tailcall` / `asm` 是特例：

```scheme
(call     (args (0 dst-mem) (1 code) (2+ mem-value) (last ret-label)))
(tailcall (args (0 code) (1+ mem-value)))
(asm      reads/writes 来自 core asm 的显式字段)
```

### 4.2 角色

| role | 允许的最终操作数 | spilled vreg 的处理 | 读/写 |
|---|---|---|---|
| `dst` | `preg` | 物化到 scratch，指令后 store 到 spill 槽 | 写 |
| `dst-mem` | `preg` / `slot` | 直接换成 spill 槽 | 写 |
| `value` | `preg` / `imm` | load 到 scratch | 读 |
| `mem-value` | `preg` / `slot` / `imm` | 直接换成 spill 槽 | 读 |
| `addr` | `preg` / `slot` | load 到 scratch | 读 |
| `const` | `imm` / `code` / `global` | 不可能 spill | 不读 |
| `label` / `imm` / `code` / `global` | 原样 | 不可能 spill | 不读 |

- `reads(instr)` = 所有 `value` / `mem-value` / `addr` 位置里的 vreg。
- `writes(instr)` = 所有 `dst` / `dst-mem` 位置里的 vreg。
- slot/global 位置不产生 vreg 读写。
- `call` 的 args 是 `mem-value`，所以 spilled 参数不需要 scratch；
  emit 的 call 展开直接从槽 load 到 `x29`。

`max-scratch` 是 schema 的断言：物化时实际需要的 scratch 数不能超过它。
v1 最大值是 3，正好是 `x5/x6/x7`。

---

## 5. 活跃性

### 5.1 块 use/def

对每个 block，正向扫描一次：

```text
seen-def = ∅
use      = ∅
def      = ∅
for instr in block:
  reads*  = reads(instr)
  writes* = writes(instr)
  use  = use ∪ (reads* − seen-def)
  seen-def = seen-def ∪ writes*
  def  = def ∪ writes*
return (use, def)
```

`use` 是 upward-exposed：块内第一次 def 之前的 use。用 bitset 做并、差，
不需要 hash。

### 5.2 不动点

```text
live-out[b] = ∪ live-in[s]        s ∈ succ(b)
live-in[b]  = use[b] ∪ (live-out[b] − def[b])
```

算法：

```scheme
(define (liveness/dataflow cfg use def)
  (let loop ([in  (make-vector B (bits-empty n))]
             [out (make-vector B (bits-empty n))]
             [work (reverse (cfg-rpo cfg))])
    (cond
      [(null? work) (values in out)]
      [else
       (define b (car work))
       (define out* (foldl bits-union (bits-empty n)
                           (map (lambda (s) (vector-ref in s))
                                (cfg-succs cfg b))))
       (define in*  (bits-union (vector-ref use b)
                                (bits-diff out* (vector-ref def b))))
       (define changed? (not (bits=? in* (vector-ref in b))))
       (loop (vector-set in b in*)
             (vector-set out b out*)
             (if changed?
                 (worklist-merge (cdr work) (cfg-preds cfg b))
                 (cdr work)))])))
```

- 初始 worklist 用逆 RPO；`worklist-merge` 对 block id 排序去重，
  保证顺序确定。
- 活集是单调增长的，函数规模下几轮即收敛。
- 复杂度 `O((B + E) × W)`，`W = ceil(nvregs/32)`；比每位置 hash 活集低一个量级。

### 5.3 派生 live-before / live-after

不把逐位置活集写进 `live-info`。消费者对每个 block 做一次反向 fold：

```scheme
;; 返回 pos -> (values before after)，在 block 内从后往前算
(define (fold-block-live core cfg info b seed f)
  (define first (cfg-block-first cfg b))
  (define end   (cfg-block-end cfg b))
  (let loop ([pos (sub1 end)]
             [live (vector-ref (live-info-live-out info) b)]
             [acc seed])
    (if (< pos first)
        (begin
          (assert (bits=? live (vector-ref (live-info-live-in info) b)))
          acc)
        (let* ([instr  (core-instr-at core pos)]
               [u      (instr-reads-bits instr)]
               [d      (instr-writes-bits instr)]
               [before (bits-union u (bits-diff live d))]
               [after  live])
          (loop (sub1 pos)
                before
                (f pos instr before after acc))))))
```

关键点：

- 进入指令时，`live` 正好是 `live-after(pos)`；
- `before = reads ∪ (after − defs)`；
- 块结束时 `live` 必须等于 `live-in[b]`，作为断言。
- 同一位置 `live-after(pos) = live-before(pos+1)`；跨指令不需要额外存储。

`interference`、`cost`、`materialize` 都复用这个 fold。

### 5.4 call-live

对每个 block 做同样的反向 fold；遇到 barrier（`call` / `tailcall` / `asm`）：

```text
barrier-live(pos) = live-after(pos) − defs(pos)
```

- `call` 与 `tailcall` 的结果进入 `call-live` 并集（用于 forced-spill 分配）；
- `asm` 进入 `barrier-sites`，供 `spill-plan` 禁止寄存器段跨过，
  但 asm vreg 由局部 clique 约束，不强制整个函数 spilling；
- `barrier-sites` 逐位置记录 `(pos kind (v ...))`，升序输出。

本 ABI：

```text
call-live(v) ⇒ forced-spill(v)
```

`call` 的 clobber 集就是全部候选寄存器；因为跨 call 的值已经离开寄存器，
不需要 save/restore pass，也不需要“跨 call 减权重”。

### 5.5 ranges

v1 不计算 ranges。分配不需要它，materialize 逐次 load/store 也不需要它。
将来做 spill 槽复用、live range splitting 时，再加一个纯函数：

```scheme
(ranges core live-info) -> ((v ((start end) ...)) ...)
```

它是派生数据，不改变 `live-info` 契约。

---

## 6. 干涉图

### 6.1 事件

对每个位置：

```text
defs(pos)  = writes(instr) − forced
lives(pos) = live-after(pos) − forced
edges      = defs × (lives ∪ defs)
```

说明：

- 不加 `defs × live-before`。目标寄存器可以复用本条指令最后一次读的源，
  这是 `mov d,s` / `add d,a,b` 能同色的前提。
- `defs × defs` 让同一指令定义的多个值互相干涉。
- 两个非 def 但同时在 live-after 的值，它们更早的 def 事件已经连过边；
  不需要在每个位置做全活集团。
- `forced` 节点不参与图；它们的存在不影响其他节点两两干涉。

参数不需要特殊处理：标量形参在 entry 有显式 `load`，`load` 就是它的 def；
两个参数 vreg 的干涉由后来的 def 事件自然产生。

### 6.2 fixed / forbidden

- `fixed[v] = preg`：预着色。v1 为空；asm 的 `(fixed-reg v p)` 接入时填写。
- `forbidden[v] = (preg ...)`：该节点额外禁用的颜色。v1 为空。
- 建图时检查：两个 fixed 相邻且同色 ⇒ diagnostic；fixed 色不在 candidates ⇒
  diagnostic。

### 6.3 代价

```text
cost(v) = Σ_{pos ∈ accesses(v)} 4^min(depth(block(pos)), 5)
```

- `accesses(v)` 是 use 或 def 的位置；同一指令里 use+def 只算一次。
- 没有 `save-count` 负项；跨 call 的值已经 forced-spill。
- 代价只用于在 forced 之外选择 spill victim。

### 6.4 构造

```scheme
(define (interference core info)
  (define forced (live-info-call-live info))
  (define adj (make-vector nvregs '()))
  (define fixed ...)
  (for each block b:
    (fold-block-live core cfg info b (void)
      (lambda (pos instr before after acc)
        (define d (bits-diff (instr-writes-bits instr) forced))
        (define l (bits-diff after forced))
        (add-clique! adj (bits->ids d))
        (add-bipartite! adj (bits->ids d) (bits->ids l))
        acc)))
  (ra-problem ... (canonicalize adj) ...))
```

`add-edge!` 内部可以用 per-node hash 去重；输出前对每个 `adj[v]` 排序、
检查对称、去掉自环。输出是 s-exp，测试可以直接 `equal?`。

---

## 7. 分配

### 7.1 输入与状态

分配器只认识 `ra-problem`。内部状态：

```scheme
(ra-state remaining degree stack spilled)
;; remaining : bitset，尚未决定的节点
;; degree    : vector，索引 vreg id；邻居中 remaining 或 fixed 的数量
;; stack     : (listof id)，simplify 压栈顺序
;; spilled   : (listof id)，已离图节点
```

`fixed` 节点从一开始就在 `colors` 里，但不算 `remaining`；它们的颜色始终占位。

### 7.2 simplify

```text
while remaining ≠ ∅:
  v = 最小 (degree, id) 的 remaining 节点
  if degree(v) < k:
      push v; remove v; 对所有 remaining 邻居 degree -= 1
  else:
      victim = 最小 (cost, -degree, id) 的可 spill 节点
      if victim 不存在:
          return diagnostic(unspillable = remaining)
      remove victim; 加入 spilled; 对所有 remaining 邻居 degree -= 1
```

- 选择最小度数节点用线性扫描即可；v1 先简单，vreg 规模大时再换堆。
- `victim` 的 tie-break：
  1. `cost` 小；
  2. `degree` 大（spill 掉压力大的节点更划算）；
  3. `id` 小。
- 所有 remaining 节点在 v1 都可 spill；`unspillable` 为空。
- 没有可 spill 节点时直接返回诊断数据，不抛异常，也不依赖事后扫描。

### 7.3 select

```text
for v in stack（后进先出）:
  bad = { colors[n] | n ∈ adj[v], fixed 或已着色 }
        ∪ forbidden[v]
  pick = 第一个 candidates 中不在 bad 的 preg
  if pick = #f:
      return diagnostic(select-failed v)
  colors[v] = pick
```

正确性：

- simplify 删除节点时 `degree < k`；
- 所有可着色节点共享同一个 `k` 元候选集；
- 删除时未着色的邻居都在栈的更深处，select 时尚未占色；
- 已着色的邻居最多 `degree` 个，小于 `k`，所以至少有一个候选色可用。

因此 select 阶段不会失败。失败只可能是 fixed 冲突、候选集不一致或实现错误，
都应该作为 diagnostic 暴露，而不是静默产生错误着色。

### 7.4 输出

`colors` 按 vreg id 排序；`spilled = forced ∪ simplify-spilled`，排序；
`forced` 单独保留用于诊断。`allocation` 是 s-exp，直接进 golden。

---

## 8. spill 槽与物化

### 8.1 spill-slots

输入 `core fun + cfg + live-info + allocation + moves`，输出 `spill-map`：

```text
for v in sort(spilled):
  if unique def is pure const (and not asm-bound):
      remat[v] = const operand
  else:
      choose home slot:
        param slot home (if safe)
        else move-related reusable slot
        else first-fit same (size,align) non-interfering slot
        else new slot
```

- 槽复用以完整干涉图（含 forced 节点）判断不相邻；同 size/align 即可复用
  （signed/unsigned 可共享，实际访问宽度来自 vreg 类型）；
- 标量参数槽在入口只被一次 load 引用且没有其他 slot 操作数时作为 home；
- remat 只用于唯一 def 是纯 const 且未被 asm bind 的 vreg；
- slot id 顺序确定；槽追加到 core fun 的 slots；
- frame layout 之后统一给 offset；materialize 只引用 slot id/remat 数据。

### 8.2 materialize 的 fold

主流程 `materialize-fun` 消费显式 `spill-plan`：对每个线性 block 组用同一
cache 状态，反向 fold（和 5.3 用同一个 `fold-block-live`）并按 segment 插入
段首 load / 段尾 store；没有 segment 的访问退回逐次 scratch。

```text
live = live-out[b]
for pos from end-1 downto first:
  after  = live
  before = reads ∪ (after − defs)
  busy   = colored(before ∪ after) ∪ literal-pregs(instr)
  seg    = rewrite(instr, busy, colors, spill-map, plan, cache, src)
  live   = before
```

`rewrite` 返回前向指令序列 `(pre ... instr' post ...)`；反向 fold 收集后
整体反转拼接得到前向 block。`materialize-fallback-fun` 保留为无 plan 的
逐次 load/store 诊断/测试入口。

### 8.3 按角色重写

对每个操作数按 schema：

| role | vreg 状态 | 重写 |
|---|---|---|
| `dst` | colored | `(p color)` |
| `dst` | spilled | 用 scratch；`post` 加 `store type (s slot) 0 scratch` |
| `dst-mem` | colored | `(p color)` |
| `dst-mem` | spilled | `(s slot)`，不产生 post |
| `value` | colored | `(p color)` |
| `value` | spilled | 用 scratch；`pre` 加 `load type scratch (s slot) 0` |
| `mem-value` | colored | `(p color)` |
| `mem-value` | spilled | `(s slot)` |
| `addr` | colored | `(p color)` |
| `addr` | spilled | 用 scratch；`pre` 加 `load type scratch (s slot) 0` |
| 非 vreg | — | 原样 |

`pre` / `post` 继承原指令的 `src`。

### 8.4 scratch

v1 只用固定的 spill scratch：

```text
x5 x6 x7
```

选择顺序固定：

```text
for arg in schema 顺序（或操作数顺序）:
  if arg 需要 scratch:
     pick = 第一个不在 busy 且未被本指令其他 arg 占用的 scratch
     busy += pick
```

- `x5/x6/x7` 不在 `candidates` 里，分配器永远不会给它们颜色。
- `busy` 只需要考虑：本指令处颜色表里出现的 preg、指令字面里的 preg、
  本指令已经分配的 scratch。
- 一条指令最多 3 个需要 scratch 的值位置，所以三个 scratch 足够；
  schema 的 `max-scratch` 是构造性保证。
- 若实际需要的 scratch 超过 3，是 schema 或 IR 错误，报 diagnostic。

不需要像旧实现那样“在该位置空闲的分配寄存器里挑 scratch”，也不需要
spill 段与分配寄存器争用。

### 8.5 不需要 scratch 的指令

- `call`：`dst-mem` 直接写槽；args 是 `mem-value`，spilled 参数直接是槽。
  emit 的 call 展开自己用 `x29` load/存参。
- `ret`：值是 `mem-value`，spilled 时直接是槽；emit 负责装入 `rv`（x10）。
- `store` / `global-set`：源是 `mem-value`，spilled 时直接是槽。
- `mov` / `const`：`dst-mem`，spilled 时直接写槽。
- `jump` / `label`：无值操作数。

### 8.6 spill-plan（已实现）

`spill-plan.rkt` 生成、`materialize-fun` 消费：

```scheme
(spill-plan
  (segments ((v ((start end preg load? store?) ...)) ...))
  (stats ((segments n) (cached-vregs m))))
```

- 在 barrier（call/tailcall/asm）之间切 region；允许跨“唯一执行边”的连续
  布局 block（jump 到布局下一块且下一块单前驱）；
- 同一位置多个 segment 不共用 preg；preg 不能是 busy 颜色/字面 preg/fixed；
- `load?` 表示段首第一次访问是读；`store?` 表示段内有 def 且最后一次访问后仍 live；
- 没有空闲候选寄存器则不建段，materialize 退回 `x5/x6/x7` 逐次访问；
- 语义与逐次 load/store 等价，`verify-spill-plan` 独立校验全部不变量。

数据细节、权重、DCE、槽复用与跨 block 规则见 `rt-spill-plan.md`。

---

## 9. 测试

### 9.1 数据 golden

手写 core IR，分别对：

```text
cfg / live-info / weights / ra-problem / allocation / spill-map / spill-plan / final IR
```

做 `equal?`。所有输出都是 s-exp，不需要 pretty printer。

### 9.2 单 pass 用例

活跃性：

- 直线：`use/def/use`，活集单调；
- 菱形：两个分支的 join；
- 循环：回边让循环变量跨块存活；
- call：`call-live` 包含调用后还要用的值，不包含 call 的 dst；
- 参数：entry 的 `load` 让参数 vreg 有 def；`live-in(entry)` 为空。

干涉：

- `defs × live-after` 连边；
- 同一指令两个 def 连边；
- `live-before` 不连边（`mov` 可以同色）；
- forced 节点不在图里；
- fixed 同色冲突报 diagnostic。

分配：

- `k=2` 的三角形 ⇒ 恰好一个 spill；
- victim 选择按 `(cost, -degree, id)` 确定；
- 所有节点有颜色或在 spilled；
- 没有可 spill 节点 ⇒ simplify 直接返回 diagnostic。

物化：

- `dst` / `dst-mem` / `value` / `mem-value` / `addr` 五种角色；
- 三个 spilled 操作数的 `binop` 用满 `x5/x6/x7`；
- `call` / `ret` / `store` 的 spilled 值直接是槽；
- final IR 无 `(v id)`。

### 9.3 性质测试

- `live-in(entry) = ∅`；
- 每个块的 `live-in = use ∪ (live-out − def)`；
- 图上每条边两端活区间确实重叠（用派生 live-before/after 检查）；
- 着色后没有相邻同色；
- 每个 spilled vreg 的每个 access 都有对应 load/store（或直接槽语义）；
- 同一输入连续跑两次结果 `equal?`；
- 改变输入列表的构造顺序不影响输出（因为 id 和排序固定）。

---

## 10. 迁移顺序

| 阶段 | 内容 | 验收 |
|---|---|---|
| B1 | `core/ir.rkt`：dense id、op-schema、verify | 手写 IR + schema 校验 |
| B2 | `core/cfg.rkt`：block id、succ/pred/rpo/depth/positions | 手写 CFG golden |
| B3 | `core/liveness.rkt`：bitset、块 use/def、worklist、call-live | 直线/分支/循环/call golden |
| B4 | `core/interference.rkt`：反向 fold、事件、cost、canonical adj | `ra-problem` golden |
| B5 | `core/allocate.rkt`：simplify/select、forced、diagnostic | `allocation` golden |
| B6 | `core/spill.rkt`：spill-map | slot id/type golden |
| B7 | `core/materialize.rkt`：角色重写、scratch | final IR golden |
| B8 | `core/frame.rkt` / `emit.rkt` | 手写 IR 跑 QEMU |

B1–B9 不依赖 rt 前端。先用手写 core IR 把后端稳定下来，再接 `lower`。

后续（已完成部分用 ✔ 标出）：

- ✔ `spill-plan`：寄存器段 + const remat + 槽复用 + 权重；
- ✔ `asm`：fixed precolor + asm clique + spills scratch；
- ✔ `tailcall` / 分段栈 overflow-underflow；
- ⏳ `ranges` 派生视图（诊断/更细槽复用）；
- ⏳ `scheme`：同一 ABI/后端思路，不同 frontend。

---

## 11. 不变量

| ID | 不变量 |
|---|---|
| LV1 | vreg id 稠密；block id 按布局稠密；pos 扁平 |
| LV2 | `live-in(entry) = ∅`；每个 vreg 至少一个 def |
| LV3 | 活集内部是 bitset；跨 pass 输出是 `(bits n (w ...))` |
| LV4 | `live-info` 只含块级 in/out、call-live、barrier-sites、dead-pure、nvregs；`cfg` 是独立 leaf |
| LV5 | `live-before/after` 是反向 fold 派生，不是阶段数据 |
| LV6 | `call-live = live-after − defs`；本 ABI 直接 forced-spill |
| LV7 | `live-before/after` 的每次 fold 都以 `live-in[b]` 断言收尾 |
| RA1 | 干涉边只来自 `defs × (live-after ∪ defs)` |
| RA2 | `ra-problem` 是 s-exp；分配器不认识 core IR |
| RA3 | `forced` 不进图、不参与着色；`fixed` 进图但不 simplify |
| RA4 | 邻接表升序、对称、无自环；`cost` 非负 |
| RA5 | simplify 只删除 `degree < k` 或选中的 victim；victim 确定序 |
| RA6 | select 失败只可能是固定冲突/候选不一致/实现错误 |
| RA7 | 每个 vreg 要么有颜色，要么在 spilled；forced ⊆ spilled |
| RA8 | 所有 id、候选序、spill、scratch、排序全确定；不依赖 hash |
| M1 | spill 槽由 `spill-map` 分配；materialize 不建槽 |
| M2 | materialize 只做局部重写；不产生新 vreg、不重算活集 |
| M3 | 插入的 load/store 继承原指令 src |
| M4 | v1 scratch 只用 `x5/x6/x7`，按 schema 顺序选 |
| M5 | final IR 无 vreg；slot 有 id，offset 由 frame 填 |
| M6 | `mem-value` 位置的 spilled vreg 直接变槽，不占 scratch |
| M7 | `spill-plan` 的 segment 不跨 call/tailcall/asm barrier；同位置不共用 preg；不占用 busy 寄存器 |
| M8 | `ra-problem.moves` 唯一表示是 `((v1 v2 weight) ...)`；`interference` 显式消费 `weights` |

---

## 12. 已定与后续

已定（当前实现采用）：

1. bitset word = **32 位**，输出 canonical `(bits n (w ...))`；
2. `live-info` **不缓存**逐位置活集；interference/materialize/spill-plan 做
   反向 fold；
3. 候选寄存器**统一 16 个**；asm fixed 是预着色例外；暂不做 per-node
   candidates / select 重试；
4. const remat、槽复用、parameter home、加权 move hint 已实现；
5. frame compaction 暂不做；spill-map 已显式化槽身份，后续压缩只需改 offset。

后续可能增加：

- `ranges` 纯派生视图（诊断、更细槽复用）；
- per-safepoint live map / 精确 GC（scheme consumer）；
- frame compaction / 更激进指令选择；
- 浮点/向量寄存器类扩展（需修订 ABI 与寄存器表）。


---

## 13. 实现落点

| 文档阶段 | 代码 |
|---|---|
| B1 core IR + schema + verify | `core/{ir,schema,types,verify}.rkt` |
| B2 CFG | `core/cfg.rkt` |
| B3 liveness | `core/{bitset,liveness}.rkt` |
| B4 interference + cost | `core/interference.rkt` |
| B5 allocation | `core/allocate.rkt` |
| B6 spill-map | `core/spill.rkt` |
| B7 materialize | `core/materialize.rkt` |
| B8 frame + emit | `core/{frame,asm,emit}.rkt` |
| B9 minimal image + boot | `core/{image,boot,riscv-api}.rkt` |

手写 core IR 的端到端测试：

```text
compiler-rebuild/tests/core/backend-test.rkt
```

覆盖：bitset、循环 CFG/自然循环深度、块级活集、`mov` 同色、`call-live`
强制 spill、三角形 k=2 溢出、无 victim diagnostic、spill-map、三种 scratch
物化、call 参数直接槽、final IR 无 vreg。

`tests/core/frame-emit-test.rkt` 覆盖：统一 raw/param 帧布局、spill 槽偏移、大偏移 store、
block label 限定、`brz` 双目标、返回序列、call 头/参数/返回值展开、slot/imm
store、global get/set、整模块 `run-module-backend`。

此外：

- `tests/core/dce-test.rkt`：dead-pure DCE 迭代；
- `tests/core/spill-plan-test.rkt`：barrier sites、weights、槽复用、spill-plan 段、
  planned materialize；
- `tests/core/tailcall-test.rkt`：tailcall 快路径/重叠 fallback；
- `tests/core/asm-test.rkt`：inline asm 全链路；
- `tests/core/image-qemu-test.rkt`：QEMU `OK`/`AOK`/200 层递归跨段返回。


---

## 14. frame 与 emit 实现约定

### 14.1 frame-layout

```scheme
(frame-layout
  (size 48)
  (align 8)
  (header 24)
  (params ((index offset kind width align) ...))
  (slots ((slot-id offset) ...)))
```

- rt 无 GC：帧内是统一 raw 槽区，没有 `ptr/raw/value` 分区。
- header 固定 24B：`[0]` return address、`[8]` no-scan/reserved marker（rt 写 0）、
  `[16]` parent seg offset。
- 参数槽先按签名顺序排，其余槽再按 fun slots 顺序排；
  `params` 的 `kind ∈ {raw, sret}`。
- 所有槽（包括 `val`/`ptr`/`sret`/spill）按 `slot-size/slot-align` 顺序排入
  raw 槽区；`val` 是 opaque 8 字节 word。
- `align` 至少 8、按最大自然对齐；size 对齐到 align（不再强制 16B）。
- 不生成 `layout`/`code-desc`；`SFP[1]` 写 0 作为 no-scan 标记。
- `frame-map`：`(frame-map ((fun-label frame-layout) ...))`。

### 14.2 asm

```scheme
(asm ((label name) (insn mnemonic operand ...) ...))
```

- 操作数：preg symbol / integer / `(sym label)`。
- block label 和 call ret label 在 emit 时用 fun label 限定：`(f entry)`、`(f ret0)`。
- 每个 fun 先发 `(label f)`，再发 `(label (f entry))`，所以 call 可以跳到 code label。
- `brz/brnz` 发射“条件分支 + 到另一目标的显式 jump”，不依赖 block 布局。
- `li` / `la` / `j` 保留为伪指令。

### 14.3 call / tailcall / return 展开

call：

```text
x30 = x27 + self-size
x31 = callee-size
if x30 + x31 > slim -> slow-label
sd ret-label, 0(x30)
sd 0, 8(x30)          ; SFP[1] no-scan marker
x31 = x27 - x23
sd x31, 16(x30)

for arg, callee-param:
  x29 = value(arg)    ; preg / slot-load / li / la
  store x29, param-off(x30)

x27 = x30
j callee

slow-label:
  ; x26=seg-ap 分配 >=4096B 新段；写 64B segment header + underflow record
  ; 新段第一帧 SFP[0]=underflow_entry, SFP[1]=0, SFP[2]=0；复制参数后切换 seg/slim/sfp
  j callee

(label ret-label)
dst <- x10            ; scalar return；dst 是槽时直接 store
```

- `self-size`/`callee-size`/`param-off` 来自对应 fun 的 frame-layout。
- 参数按 callee 槽宽度写；参数槽偏移恒 ≥ 24。
- tailcall：无参数槽非平凡重叠时在当前 `sfp` 原地复制参数、写 `SFP[1]`
  no-scan 标记（0）、跳目标；重叠时 fallback 为普通 call + return；
  慢路径分配新段并保留当前返回地址/父帧偏移到 underflow 记录。
- emit-module 统一发 `underflow_entry` 与 `stack-fault`；underflow 从段头
  恢复父段 `seg/slim/sfp` 并跳回。
- 返回序列固定四条：
  `ld x30,0(sfp); ld x31,16(sfp); add sfp,seg,x31; jalr x0,x30,0`。


---

## 15. B9：最小 image / boot / QEMU

当前只做最小 QEMU 闭环（手写 IR 或前端 lower 到 core IR 后再 image），不生成 scheme GC layout module。

### 15.1 RISC-V backend 接口（refs）

- 不复制 RISC-V 后端；直接从 `refs/racket-s-compiler/riscv/` 调用；
- 唯一导入点：`compiler-rebuild/core/riscv-api.rkt`；
- 它接回三类接口：
  - 编译：`compile` / `run-flow` / `core-flow` / `flow-value`；
  - 指令读写分析：`instruction-effect` / `instruction-read-registers` /
    `instruction-write-registers`；
  - 指令长度：`instruction-size` / `instructions-size` / `li-size` /
    `load-pcrel-size`；
- 本地包装：
  `riscv-compile` / `riscv-instruction-effect` / `riscv-instruction-reads` /
  `riscv-instruction-writes` / `riscv-instruction-size`。

### 15.2 编译流

`image.rkt` 不再手写编码，而是：

```text
our asm items + data items
  -> upstream program-items
       li / la-pcrel / jal / beq / bne / native
  -> blockify -> code
  -> data-items + layout-spec
  -> riscv-compile（core-flow）
       validate -> layout -> check -> bind-labels -> encode
  -> build
  -> flat image
```

形式选择仍在我们这里：

- `j` -> `jal x0 target`（短跳转）；
- 条件分支保持 B-type；
- `la` -> `la-pcrel`（近形式）；
- 长跳转 / 分支松弛 / 远 `la` 是后续工作。

### 15.3 image

```scheme
(image
  (base #x80200000)
  (entry #x80200000)
  (segments ((name kind start size bytes) ...))
  (symbols ((chain addr) ...))
  (bytes <flat>))
```

- text 固定从 `0x80200000` 开始；
- data 在 text 之后由 `layout` 求解，8 字节对齐；
- label 绑定、段尺寸和字节全部来自 `build`；
- rt 镜像不发射 `layout`/`code-desc`；可选 scheme boundary 数据由 adapter 提供；
- `reserve` 在 v1 转成 data 段 `(fill n 0)`；hole/bss 分区以后再做。

### 15.4 boot

`boot.rkt` 生成固定 asm：

```text
seg  (x23) = arena
sfp  (x27) = arena + 64          ; 留出 64B 假调用帧（SFP[0]=halt）
slim (x24) = arena-end           ; 初始段 4096B
seg-lim (x25) = heap-end
seg-ap  (x26) = heap             ; 分段栈溢出 arena bump 区（16KB）

初始段头：link=0, limit=4096, flags=bottom(1)
SFP[0] = halt; SFP[1] = 0; SFP[2] = 0
j main

halt:
  UART0 输出 "OK\n"
  a7 = 93; a0 = 0; ecall
```

`boot-data-items` 提供初始栈段 `arena`（reserve 4096）和分段栈溢出 arena `heap`（reserve 16384），不是语言 GC 堆。
`image-qemu-test.rkt` 覆盖：

- 手写 `main` 返回常量 -> QEMU 输出 `OK`；
- 手写 `main` 调用 `callee`、写 UART `'A'`、返回 -> QEMU 输出 `AOK`；
- 200 层递归跨 4096B 段溢出并经 underflow 返回 -> QEMU 输出 `OK`；
- typed AST → lower → core IR → image -> QEMU。
