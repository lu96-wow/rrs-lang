# MIR：机器中间表示与 Chez 式分配（实现记录）

> **更新（实现已改）**：§4.4–4.5 描述的“spill 循环 + 贪心着色”已被
> `notes/regalloc-redesign.md` 取代：分配改成 explain/select（单图、spill 即离图），
> spill 的 load/store 移到分配之后的 `materialize`，insert-barrier-saves 仍在 RA 前。
> 本文其余部分（MIR 数据、select、ABI、emit、不变量）仍然有效。

> **状态：已实现，MIR 是唯一 backend；旧 slot-allocation / instr-homes 路径已删除。**
>
> 已实现：`compiler/mir/` 的 MIR 数据、verify、BIR->MIR select、MIR liveness、
> barrier save/restore、spill 改写、图着色、finalize、ABI 展开、MIR emit、
> MIR sections 与 `--mir` driver 路径。
> 测试：`compiler/tests/mir-test.rkt`、`compiler/tests/mir-image-test.rkt`。
> 未完成：旧设计文档中的历史图仍需逐步清理；scheme 专有 ABI 指令尚未进入 MIR。
>
> 本文设计 BIR 之后、native 之前的一层 MIR，用来替换当前的
> `slot-allocation {regs, instr-homes}` + `i-spill`/`i-reload` +
> `asm-allocation {colors, plans}` 模型。
>
> 目标不是“再加一个 IR”，而是把 **指令选择、活跃性、寄存器分配、spill 改写、
> 最终位置表示** 重新收回到同一层 IR 上。

---

## 0. 结论

当前 rt v1 能工作，但分配模型是：

```text
BIR 槽
  -> 指令选择之前做 slot RA
  -> 每个槽选一个 home
  -> regs + instr-homes 旁路表
  -> 事后往 BIR 插 i-spill / i-reload
  -> backend 按 instr-homes 发射
```

Chez 是：

```text
低层 IR 的变量/临时
  -> 指令选择产生 spillable / unspillable / precolored
  -> 全局 RA
  -> spill 直接改写成寄存器/帧引用
  -> 放不下 unspillable 就 spill 更多并重试
  -> 最终 IR 自己表达位置
```

我们的 `rebuild-instr-homes`、lower 同步、参数 prologue 特判，都是在补
“最终位置不是 IR 的一部分”这个结构缺口。

**MIR 的核心决定：**

1. BIR 之后引入一层带虚拟寄存器的 MIR；
2. 指令选择先于 RA，MIR 里显式区分 spillable vreg / unspillable vreg /
   precolored vreg；
3. spill 不是 `i-spill/i-reload` 旁路指令，而是 MIR 上的显式 load/store 改写；
4. RA 结束后，MIR 的每个操作数直接是 `preg` / `frame` / `imm` / `label`；
5. backend 只消费最终 MIR，不再读 `instr-homes`；
6. asm region 也降成 MIR，不再有独立的 asm colors / spill plan / lower 边界表。

---

## 1. MIR 在流水线中的位置

```text
syntax / core-expr
  -> BIR                          语言收敛点（R13，不变）
  -> verify
  -> select                        BIR -> MIR0
       - BIR candidate slots -> value vregs
       - BIR 非候选槽 -> frame operand + 显式 load/store
       - 标量/地址/load/store/branch 展开成 native 形状的 MIR
       - call / tailcall 暂保留为 MIR macro
       - 产生 unspillable temp vregs
       - i-asm -> 逐 raw 指令的 mir-asm + bind vregs + 边界 move
  -> mir-verify
  -> liveness                      MIR CFG liveness
  -> insert-barrier-saves           call / safepoint 前后 save/restore
  -> expand-abi                     call / tailcall -> 显式 frame setup + call-jump
  -> allocate                      spill 选择 + 图着色 + spill 改写循环
  -> finalize                      vreg -> preg/frame；分配 fresh spill 槽
  -> emit                          MIR -> native datum
  -> measure / layout / encode
```

BIR 仍然是 `rt` / `scheme` 的唯一共同目标（R13）。MIR 不是语言层，
不出现语言语义；它只出现机器操作、虚拟寄存器、帧槽、label、ABI 序列。

名字说明：当前的 `core/machine.rkt` 只是分配结果容器（`slot-allocation` /
`machine-code`），`liveness/machine-view.rkt` 只是分析视图；它们都不是可重写的
IR。本文的 MIR 才是 BIR 之后真正被指令选择、RA、spill 和发射共同消费的 IR。

MIR 的 block 与 BIR block 一一对应；跳转/返回既可以作为 block 的 `term`，
也可以作为直线区内的 call 返回点控制指令。`safepoint` / barrier 标记不切块。

---

## 2. 数据表示

### 2.1 模块 / 函数 / 块

```racket
(struct mir-module (path globals codes) #:transparent)

(struct mir-code
  (label        ; label chain
   sym          ; code symbol
   params       ; (listof mir-param)
   ret          ; type | #f
   layout       ; 最终 frame-layout（含 fresh spill 槽）
   entry        ; entry block label
   blocks       ; (listof mir-block)
   src)         ; 函数来源
  #:transparent)

(struct mir-block
  (label
   instrs       ; (listof mir-instr)
   term         ; mir-jump | mir-brz | mir-brnz | mir-ret | mir-tailcall | #f
   src)
  #:transparent)
```

MIR 的 block 与 BIR 一一对应；`select` 不改变控制流，只改变指令形状。
`safepoint` 是无 native 字节的 MIR 标记，不切块。

### 2.2 操作数

```racket
;; operand
(struct m-vreg  (v)     #:transparent)   ; 虚拟寄存器
(struct m-preg  (p)     #:transparent)   ; 物理寄存器（precolored 出现点）
(struct m-frame (slot)  #:transparent)   ; 帧槽（BIR 槽或 fresh spill 槽）
(struct m-imm   (n)     #:transparent)
(struct m-label (id)    #:transparent)
(struct m-sym   (s)     #:transparent)   ; code / global / layout symbol
(struct m-type  (t)     #:transparent)   ; load/store 宽度与符号性
```

`m-frame` 只表示“这个地址是 s11+slot.off”；不是寄存器 home。
普通 MIR 指令不直接操作 `m-frame` 的值，只有 `mir-load` / `mir-store` /
`mir-lea-frame` 可以使用它。

### 2.3 虚拟寄存器

```racket
(struct mir-vreg
  (id          ; fixnum，函数内唯一、确定性
   kind        ; 'value | 'asm | 'fixed | 'temp
   class       ; 'gpr（未来 'fpr / 'vr）
   type        ; type | #f；spill/save 的宽度
   backup      ; m-frame | (fresh-backup id) | #f
   fixed       ; preg | #f
   spillable?  ; boolean
   key)        ; 确定性字符串
  #:transparent)
```

| kind | 来源 | backup | fixed | spillable? |
|---|---|---|---|---|
| `value` | BIR candidate slot | 该 slot 的帧槽 | `#f` | `#t` |
| `asm` | asm bind / temp | bind 源槽，或 fresh | `#f`（bind 默认） | `#t` |
| `fixed` | `(fixed-reg v p)` | `#f` | `p` | `#f` |
| `temp` | select 内部短生命期 | `#f` | `#f` | `#f` |

- `value`：一个 BIR candidate slot 恰好一个 vreg，生命周期为整个函数。
- `temp`：指令选择创建的 unspillable；只在一条 MIR 指令或一个小序列内活。
- `fixed`：precolored unspillable；asm 的 `fixed-reg`。
- `asm`：asm 的 bind/temp；跨 region 不复用身份。
- **一个 vreg 只有一个位置**：寄存器或帧槽；不做当前“一个槽一个 home +
  部分区间 memory”的局部切换。

### 2.4 位置

```racket
(struct mir-location
  (kind        ; 'reg | 'frame
   value)      ; preg | slot
  #:transparent)
```

RA 收敛后，每个非 spilled vreg 得到 `mir-location`；spilled vreg 没有位置
（所有 uses/defs 已被改写为 frame 访问）。最终 MIR 中不出现 `m-vreg`。

### 2.5 MIR 指令

MIR 指令是 native 形状的三地址/二地址指令；每条都带：

- `src`：source loc；
- `origin`：产生它的 BIR 指令 / asm raw 指令 / `#f`（编译器生成）。

```racket
(struct mir-instr (op args src origin) #:transparent)

(struct mir-param (slot name type) #:transparent)
```

`op` 至少包含：

| op | 语义 |
|---|---|
| `mir-label` | label，占 0 字节 |
| `mir-li dst imm` | 立即数 / 地址常量 |
| `mir-mov dst src` | 标量搬运 |
| `mir-binop op dst a b` | add/sub/... |
| `mir-cmp cc dst a b` | 比较结果 0/1 |
| `mir-norm dst src width signed` | 窄整数规范化 |
| `mir-lea dst base off` | 地址计算 |
| `mir-lea-frame dst slot` | `s11 + slot.off` |
| `mir-load type dst base off` | 内存 load；base 可 reg / frame |
| `mir-store type base off src` | 内存 store |
| `mir-copy-bytes dst-addr src-addr size` | 聚合复制 |
| `mir-zero-bytes dst-addr size` | 聚合清零 |
| `mir-jump label` | 块内跳 |
| `mir-brz a label` / `mir-brnz a label` | 条件跳 |
| `mir-branch-indirect target` | call / tailcall 的跳转点；带 clobber 元数据 |
| `mir-ret value?` | 返回 |
| `mir-asm binds instrs effects` | raw asm；操作数已映射为 vreg/preg |
| `mir-save vreg backup` | barrier 前把 vreg 写入 backup |
| `mir-restore vreg backup` | barrier 后从 backup 恢复 vreg |
| `mir-safepoint` | 无 native 字节；barrier 标记 |

`mir-asm` 的 `binds` 只保留分配后需要的映射；`fixed-reg` 不再作为伪指令，
而是 precolored vreg。

asm vreg（含 fixed）的生命期限制在当前 `mir-asm` 内；跨 region 只经过
bind 源槽的显式 move/load/store，不允许 asm vreg 活到 region 之外。
这样 barrier save/restore 不会遇到没有 backup 的 fixed vreg。

---

## 3. 指令选择：BIR -> MIR0

### 3.1 BIR 槽 -> MIR

沿用当前 `candidate-slots` 的判定：

- raw 区；
- 非 `i-addrof` 取地址；
- 非 hidden `sret`；
- `int / ptr / lambda-ptr / bool`。

候选槽 -> `value` vreg；其它槽 -> 只在 MIR 中以 `m-frame` 出现。

BIR 帧布局不变：每个槽仍有自己的帧槽。候选槽的帧槽是 vreg 的
`backup`，用于 spill / call barrier / safepoint；不再有 `instr-homes`。

> 这不是 Chez 的“只有 spill 变量才占帧槽”。保留 BIR 静态帧槽是为了
> capture/resume / layout 的稳定性；MIR 只新增 asm temp / fresh spill 槽。

### 3.2 主要展开规则

`select` 把每条 BIR 指令展开成 MIR。所有内存访问显式化；需要中间值的
位置创建 `temp`（unspillable）vreg。

| BIR | MIR |
|---|---|
| `i-const dst op` | `mir-li dst op`；dst 非候选则 `mir-li tmp; mir-store dst` |
| `i-mov dst src` | `mir-mov dst src` |
| `i-binop op dst a b` | `mir-binop op dst a b` |
| `i-cmp cc dst a b` | `mir-cmp cc dst a b` |
| `i-norm dst src t` | `mir-norm dst src width signed` |
| `i-load type dst addr off` | 地址计算 temp + `mir-load` |
| `i-store type addr off src` | 地址计算 temp + `mir-store` |
| `i-addrof dst slot` | `mir-lea-frame dst slot` |
| `i-addr dst base off` | `mir-lea dst base off` |
| `i-copy-at dst src size` | 取两个地址 + `mir-copy-bytes` |
| `i-zero dst t` | `mir-lea-frame tmp dst; mir-zero-bytes` |
| `i-global-get/set` | `mir-li`/`mir-lea` + `mir-load/store` |
| `i-jump/brz/brnz/ret` | 对应 MIR 跳转/返回；比较/移动显式展开 |
| `i-call` | 建帧 + 参数复制 + `mir-branch-indirect` + 返回 label + 结果搬移 |
| `i-tailcall` | 原地重建/普通调用两条路径，均在 MIR 中显式展开 |
| `i-asm` | 见 §5 |

`i-call` 的 frame setup、返回地址、layout 指针、参数复制、`s11` 推进全部是
MIR 指令，使用的临时值都是 `temp`。因此 call 序列不再依赖 backend 隐藏
scratch；RA 会把这些 temp 当作 unspillable 处理。

### 3.3 参数 prologue

`select` 在函数入口为每个 candidate 参数生成：

```text
mir-load param-vreg, (frame param-slot)
```

这样：

- 参数 vreg 在 MIR 中有显式定义；
- 如果参数最终在寄存器，这条就是 prologue load；
- 如果参数最终 spilled，spill 改写会把它变成 load temp + store frame，
  多余但正确，后续可优化；
- backend 不再需要“找第一条非 spill 指令的 instr-homes”。

value 区初始化也在 `select` 中生成，使用 temp。

### 3.4 一个例子

BIR：

```text
(i-binop add dst a b)
```

MIR0：

```text
(mir-binop add dst-vreg a-vreg b-vreg)
```

如果 `a` 被 spill，spill 改写：

```text
(mir-load tmp-gpr, (backup a))
(mir-binop add dst-tmp a-tmp b-vreg)
(mir-store (backup dst), dst-tmp)   ; 如果 dst 也被 spill
```

如果 `a` 是 BIR 非候选槽，则 `select` 一开始就产生：

```text
(mir-load tmp-gpr, (frame a-slot))
(mir-binop add dst-vreg tmp-gpr b-vreg)
```

这里 `tmp-gpr` 是 `temp`，`spillable? = #f`；RA 必须给它一个寄存器。

---

## 4. 活跃性与 RA

### 4.1 MIR liveness

`liveness` 改为消费 MIR：

```text
mir-code -> block CFG -> use/def/clobber
         -> live-in / live-out
         -> live-before / live-after
         -> live ranges
```

- 不再有 `minstr` 的 `asm-start/sub/end` 特殊事件；asm 已是普通 MIR 指令。
- `mir-save` 是 vreg 的 use + frame write。
- `mir-restore` 是 frame read + vreg 的 def。
- `mir-branch-indirect` 有 `a0` def 和 clobber 元数据。
- `mir-safepoint` 有 clobber/barrier 元数据。

### 4.2 spill 对象

只有 `spillable? = #t` 的 vreg 可以 spill：

- `value`；
- `asm` bind / temp。

`temp` 和 `fixed` 永不 spill。若 unspillable 无法着色：

1. 从它的 spillable 邻居中选 victim；
2. 加入 spill set；
3. 重新生成 MIR1 并重跑 liveness / RA。

这就是 Chez 的 `spilled unspillable -> spill more -> retry` 循环。

### 4.3 barrier save/restore

call / asm / safepoint 是 barrier。设 barrier 的 `live-after` 为 L，
barrier 定义的 vreg 集合为 D。

对每个 `v ∈ (L - D)` 且 v 仍在寄存器中：

```text
mir-save v, backup
<barrier>
mir-restore v, backup
```

规则：

- `value` 的 backup = BIR 帧槽；
- `asm` vreg 的 backup = bind 源槽或 fresh spill 槽；
- `temp` 本来就不跨 barrier；若出现跨 barrier，视为设计错误（verify 报错）；
- spilled vreg 不需要 save/restore：它本来就在帧槽；
- safepoint 使用同样的规则，保证所有活值在 GC 时都在帧槽。

barrier save/restore 在 RA **之前**插入，因此：

- vreg 的生命期在 barrier 处被切开；
- RA 不需要在“分配后再补 clobber spill”；
- 最终 MIR 中的 save/restore 是普通 store/load；
- call/asm 后不会出现 stale home。

例子：`x` 在 call 前后都活，且 call 读 `x` 作为参数：

```text
mir-save x, (backup x)
... call 参数复制使用 x ...
mir-branch-indirect target
mir-restore x, (backup x)
... 后续使用 x ...
```

如果 `x` 最终被 spill，`mir-save/restore` 被删除，所有使用已经是 frame 访问。
如果 `x` 在寄存器，save/restore 变成：

```text
mir-store (backup x), preg-of-x
mir-branch-indirect target
mir-load preg-of-x, (backup x)
```

这比“分配后按 home 表判断 clobber”少一层旁路状态。

### 4.4 spill 改写

RA 循环：

```racket
(define (allocate mir0)
  (let loop ([spilled (hash)] [n 0])
    (define mir1 (rewrite-spills mir0 spilled))
    (define lv (mir-liveness mir1))
    (define colors (mir-color mir1 lv))
    (cond
      [(uncolored-unspillable colors)
       (define victim (choose-spill-victim ...))
       (loop (set-add spilled victim) (add1 n))]
      [else
       (define mir2 (finalize-locations mir1 colors))
       (values mir2 ...)])))
```

`rewrite-spills`：

- 对 spilled vreg 的每个 use：
  ```text
  mir-load tmp, backup
  原指令使用 tmp
  ```
- 对每个 def：
  ```text
  原指令定义 tmp
  mir-store backup, tmp
  ```
- `tmp` 是新 `temp` vreg；同一条指令的多个 use 可以复用同一个 tmp
  如果语义允许，否则各自 load。
- spilled vreg 的 `mir-save/restore` 直接删除。
- `mir-mov backup, tmp` 等可以进一步合并；第一版不要求。

`finalize-locations`：

- 非 spilled vreg -> `m-preg`；
- spilled vreg 不应再出现；
- `mir-save/restore` -> `mir-store/load`；
- `m-frame` 的 fresh slot 分配真实偏移；
- 最终 MIR 不含 `m-vreg`。

### 4.5 图着色

可以复用当前 `regalloc/color.rkt`，但节点从 `alloc-node` 换成
`mir-vreg`：

- `ranges` 来自 MIR liveness；
- `candidates` 来自寄存器类；
- `fixed` = `mir-vreg-fixed`；
- `forbidden` = asm barrier / 指令约束（如有）；
- `coalesce` = `mir-mov` / asm bind 的 move hint；
- `spill-cost` = 读写权重 + barrier 权重；
- `spillable?` = 上述规则。

第一版可以只做 greedy coloring + spill 循环，不做 aggressive coalescing。

---

## 5. asm region

`i-asm` 的校验仍然在 `asm-region/prepare`：直线、bind、fixed、effects、
数据流。

`select` 把 checked region 降成 MIR：

1. 每个 bind name -> `asm` vreg；
   - source 是 candidate slot：backup = source slot；
   - source 是 frame slot：backup = source slot；
   - temp：backup = fresh。
2. `fixed-reg` -> `fixed` precolored vreg。
3. 边界 move：
   - `in / inout`：`mir-load/mov bind-vreg, source`；
   - `out / inout`：`mir-mov/store source, bind-vreg`；
4. raw 指令 -> `mir-asm`，操作数从 vreg name 映射到对应 MIR vreg。
5. `mir-asm` 的 uses/defs/clobbers 来自 `ar-instr-reads/writes` 与 effects。

这样：

- 不再有 `asm-colors`；
- 不再有 `asm-spill-plan`；
- 不再有 lower 阶段的边界 `i-spill/i-reload`；
- 不再需要“lower 替换 i-asm 后同步 instr-homes”；
- asm bind 的 coalescing 变成普通 `mir-mov` 的 coalescing；
- asm temp spill 变成普通 MIR spill；
- `fixed-reg` 冲突由 precolored 节点和 unspillable 重试处理。

asm raw 指令在 `finalize` 后由 `asm-region/emit` 或 backend 用现有
`vasm-instr->native` 展开为 native datum。

---

## 6. 帧与 spill 槽

### 6.1 BIR 槽

BIR 帧布局仍在 lower 阶段完成，保持 capture/resume/layout 稳定。
候选槽的帧槽是 vreg 的 backup；非候选槽只以 `m-frame` 出现在 MIR。

### 6.2 fresh backup

`asm` temp / spilled 临时值需要 fresh 帧槽。使用符号引用：

```text
(fresh-backup vreg-id)
```

`finalize` 收集所有 fresh backup，按确定性顺序分配 raw 槽：

- 第一版：一个 backup 一个槽；
- 第二版：按 live range 复用不相交的槽；
- 分配后更新 `mir-code.layout`，再进入 `collect/measure`。

### 6.3 帧大小

最终 frame size = BIR 帧大小 + fresh spill 槽大小。
因为 measure 在 finalize 之后，layout 描述符可以直接使用最终 layout。
不允许在 measure 之后再改 layout。

---

## 7. source map

每条 MIR 指令有：

- `origin`：BIR 指令 / asm raw 指令 / `#f`；
- `src`：source loc。

backend 的 `code-offset-map` / `asm-listing` 改为消费 MIR：

- 同一 BIR 指令可能对应多条 MIR；
- code-map 仍可按 BIR 指令聚合（取首条 MIR 的地址，或记录范围）；
- `i-spill` / `i-reload` 不再存在，spill load/store 的 origin 使用所属
  BIR 指令，src 使用 `derived-source`；
- prologue / label / barrier save 等使用 synthetic/derived source。

---

## 8. 不变量

| ID | 不变量 |
|---|---|
| MIR1 | BIR 是唯一语言收敛点；MIR 不含语言语义 |
| MIR2 | 每个 vreg 只有一个位置：寄存器或帧槽 |
| MIR3 | `temp` / `fixed` 永不 spill；`value` / `asm` 可 spill |
| MIR4 | 最终 MIR 不出现 `m-vreg`；操作数只有 preg / frame / imm / label / sym / type |
| MIR5 | spill 只通过显式 load/store 改写，不使用 `i-spill`/`i-reload` |
| MIR6 | call / asm / safepoint 前后的 live vreg 必须 save/restore 或本来就在帧槽 |
| MIR7 | safepoint 时所有活值在帧槽；寄存器不承载 GC 根 |
| MIR8 | fresh spill 槽在 measure 之前确定；之后 layout 不变 |
| MIR9 | BIR candidate slot 的 backup 恒为该 slot 的原帧槽 |
| MIR10 | asm 的 `fixed-reg` 是 precolored unspillable；冲突只能通过 spill 其它 vreg 解决 |
| MIR11 | 所有 MIR 指令都有 origin；编译器生成指令为 `#f` + synthetic/derived source |
| MIR12 | 确定性：vreg id、spill victim、着色顺序、fresh 槽分配都可复现 |

---

## 9. 实施阶段

### 阶段 0：数据与校验

- 新增 `compiler/mir/`：`mir.rkt`、`api.rkt`、`verify.rkt`；
- 只定义数据类型、printer、verify；
- 不改变现有 pipeline。

### 阶段 1：select（非 asm）

- 实现 BIR -> MIR0；
- 覆盖所有 rt 指令；
- i-asm 暂时保留旧路径或直接报未实现；
- 对每个 BIR 指令做 select golden test；
- 用 `mir-verify` 检查操作数/定义/标签。

### 阶段 2：MIR liveness + RA + spill

- 实现 MIR liveness；
- 实现 barrier save/restore；
- 实现 spill 循环与 finalize；
- 在测试中选择几条 BIR-only 路径切换到 MIR，与旧 backend 比较 native；
- 通过后切换 BIR-only 全路径。

### 阶段 3：asm

- `asm-region` 只保留 prepare/validate；
- `select` 把 checked region 降成 MIR；
- 删除 `asm-region/allocate.rkt`、`spill-plan.rkt`、`lower.rkt` 的分配逻辑；
- 通过 `asm-unified-test` / QEMU 样例后切换。

### 阶段 4：删除旧模型

- 删除 `regalloc/slot.rkt` 的 slot home/local/clobber spill；
- 删除 `core/machine.rkt` 的 `slot-allocation`/`instr-homes`；
- 删除 `i-spill`/`i-reload`（BIR 与 verify/linearize/backend）；
- 删除 `rebuild-instr-homes`；
- 更新 `machine-module` 为 `mir-module` 或 `mir-code` 持有者；
- 更新测试与 `design/stable/13`、`15`、`notes/regalloc-spill-home.md`。

### 阶段 5：优化

- move coalescing；
- fresh spill 槽按 live range 复用；
- call/asm barrier 的 save/restore 合并；
- 进一步减少 select 产生的 temp；
- 视需要引入 callee-saved / call-live 预分帧。

---

## 10. 测试

新增：

- `mir-select-test`：BIR -> MIR 逐指令；
- `mir-liveness-test`：迁移现有 `liveness-test`；
- `mir-regalloc-test`：
  - value/asm/temp/fixed 四类；
  - spill 后无 vreg；
  - unspillable 永不 spill；
  - call/asm/safepoint barrier save/restore；
  - asm fixed 冲突；
  - fresh spill 槽确定性；
- `mir-verify-test`；
- `source-map`：MIR origin -> code-position；
- QEMU：`examples/rt/*.rt` 输出与当前一致。

保留：

- BIR verify 测试；
- asm validate 测试；
- program / runtime-base 端到端。

---

## 11. 当前实现状态

| 文件 | 内容 |
|---|---|
| `compiler/mir/mir.rkt` | MIR 数据、operand、vreg、code/block/instr |
| `compiler/mir/verify.rkt` | 操作数/标签/vreg 不变量；支持 `#:final?` |
| `compiler/mir/select.rkt` | BIR -> MIR0；asm checked region -> `mir-asm` |
| `compiler/mir/liveness.rkt` | 基于 MIR 的 CFG liveness / live ranges |
| `compiler/mir/barrier.rkt` | call / asm / safepoint 的 save/restore |
| `compiler/mir/spill.rkt` | spill set -> 显式 load/store 改写 |
| `compiler/mir/allocate.rkt` | spill 循环、图着色、fresh 槽、finalize |
| `compiler/mir/abi.rkt` | call / tailcall -> 显式 frame setup、参数复制、call-jump |
| `compiler/mir/emit.rkt` | final MIR -> native datum + marks |
| `compiler/mir/sections.rkt` | MIR -> b-section / code-desc / boot data |
| `compiler/tests/mir-test.rkt` | select/liveness/barrier/spill/asm/finalize 测试 |

当前尚未完成：

- 删除旧的 `slot-allocation` / `instr-homes` / `i-spill` / `i-reload`；
- 旧 backend 单元测试迁移到 MIR；
- source-map 的 BIR-key 兼容层完全切到 MIR origin。

默认 MIR 与 legacy 均通过 QEMU 对照的样例：`runtime-base`、`count`、`array`、`asm*`、
`lambda-ptr`、`scope-order`、`tail`、`value-struct`、`width`、`app`、`uart-bind`。

---

## 12. 非目标 / 开放问题

本次 MIR 不做：

- scheme consumer；
- 向量/浮点寄存器类（但 `class` 字段预留）；
- callee-saved 寄存器；
- SSA / 全局值编号；
- 指令调度；
- 压缩指令；
- 栈帧缩小（BIR 槽仍占帧槽）。

开放问题：

1. BIR candidate slot 是否永远一个 vreg，还是按 live interval 拆成多个 vreg？
   - 本设计先选“一个槽一个 vreg”，与 Chez 的“一个变量一个位置”一致；
   - 如果后续需要更细粒度，可把 value vreg 拆成多个，但备份槽仍是原槽。
2. `mir-branch-indirect` 是否保留 `i-call` 的高层参数，还是完全展开？
   - 本设计选择完全展开，让 frame setup / 参数复制的 temp 进入 RA。
3. `mir-asm` 的 lazy load/store 优化是否保留？
   - 第一版不保留；spill 后每个 use/def 都是显式 load/store；
   - 后续可在 `mir-asm` 内部做局部 scratch 缓存，但不能重新引入 asm 专用分配器。
4. `mir-location` 是否需要保留为调试汇总？
   - backend 不消费；测试/PR 输出可以保留。
5. `frame-layout` 是否未来改为 RA 后决定全部槽？
   - 本设计暂不改；BIR 槽固定，仅 fresh spill 槽后置。
