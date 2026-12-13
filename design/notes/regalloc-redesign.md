# MIR / 寄存器分配：重构设计

> 状态：S1+S2 已实现；S3 待做。取代 `notes/mir.md §4.4–4.5` 里“spill 循环 + 贪心着色”的描述。
> 参考实现：`refs/chez/s/cpnanopass.ss`（`np-allocate-registers` 10902–11015、
> `assign-registers!` 10547、`np-weight-references!` 8296、`record-call-live!` 9297）。

## 0. 为什么要重做

旧流程（`notes/mir.md` 的实现）是**对代码做不动点**：

```text
loop:
  rewrite-spills(原始 MIR, spilled)      ← 在这里生成新 vreg
  liveness → 干涉图 → 贪心着色
  还有未着色的 → 换一批 spilled → 重来
```

三个后果（都有实测）：

1. **spill 会放大压力**。`rewrite-spills` 给每个 spilled use/def 造 `temp`
   （无 backup、不可 spill）。spill 掉 1 个值，换回 1~3 个**在同一压力点、
   不可 spill** 的节点 ⇒ “17 个存活 + 1 个 temp = 18 > 17” ⇒ 必然还要再 spill。
   实测跨 call 高压函数的 spilled 恒为 `N − 16`，轮数为 3。
2. **每次 spill 都要重建 liveness/ranges/干涉图**。轮数 = 溢出决策数，
   200 个跨 call 活跃值 = 182 轮 / 190s。
3. **贪心 + 批量溢出没有 explain/select 的保证**：删掉“这一轮着色失败的节点”
   不等于“剩下的可着色”，于是还要再一轮。

Chez 的顺序正相反：**图只建一次，spill 只是“节点离开图”，load/store 在分配
之后按指令级 live 集合现场选寄存器**。本设计采用同一结构。

## 1. 目标流程

```text
BIR（槽级，语言收敛点 R13）
  │ select            BIR → MIR0：vreg + 位置无关，附带 provenance/hint
  ▼
MIR0 ─ verify ─ insert-barrier-saves ─ expand-abi
  │ analyze           CFG liveness：live-before/after + 逐块区间 + 循环深度
  ▼
分析结果（只读，一次）
  │ allocate          explain/select，单图，spill = 节点离图
  ▼
assignment { vreg → preg } + spilled(集合)
  │ materialize       spilled 的 use/def → load/store，scratch 从该指令处的
  │                   live 集合里选；save/restore → store/load；常量 remat
  ▼
final MIR（只有 preg/frame/imm/label/sym） ─ emit
```

关键差别：**分配只跑一次；materialize 在分配之后，且不产生任何 vreg。**

## 2. IR 契约

### 2.1 `mir-vreg` 携带什么

| 字段 | 含义 | 谁用 |
|---|---|---|
| `id` | 函数内唯一 fixnum | 确定性 |
| `kind` | `value` / `asm` / `fixed` / `scratch` | 分配类 |
| `class` | `gpr`（预留 fpr/vr） | 候选寄存器集 |
| `type` | spill/save 宽度与符号性 | materialize、emit |
| `backup` | `m-frame` / `m-fresh` / `#f` | spill 落点 |
| `fixed` | precolored preg | explain/select |
| `spillable?` | 可否 spill | explain/select |
| `bind-key` | **来源绑定身份**（BIR slot 的 key）；scratch/fixed 为 `#f` | 诊断、区间归属 |
| `temp?` | 编译器生成（BIR 临时槽或 scratch） | spill 优先级、remat |
| `key` | 确定性字符串（排序/着色/测试） | 全流程 |

`kind` 的语义（这是旧实现最含糊的地方）：

| kind | 来源 | backup | fixed | spillable? |
|---|---|---|---|---|
| `value` | BIR candidate slot（用户变量或临时变量） | 该槽的帧槽 | `#f` | ✔ |
| `asm` | asm bind / asm temp | bind 源槽或 `m-fresh` | `#f` | ✔ |
| `fixed` | `(fixed-reg v p)` | `#f` | `p` | ✘ |
| `scratch` | select / materialize 内的短命值 | `#f` | `#f` | ✘ |

### 2.2 分析结果（只读输入，不再重算）

| 结果 | 内容 | 消费者 |
|---|---|---|
| `live-before/after[pos]` | 每条指令的活跃集（含 preg） | 干涉图、**materialize 选 scratch** |
| `ranges[v]` | 逐块区间（只合并布局相邻 + 有 CFG 边） | 诊断、将来的 splitting |
| `block-depth[b]` | 自然循环嵌套深度 | 代价模型 |
| `save-count[v]` | 该 vreg 被 barrier save 的次数 | 代价模型（跨 call 成本） |

### 2.3 不进入图的“提示”

- **move hint**：`mov d, s` 本身就是提示，不由 IR 字段承载。
- **常量**：`li v, imm` 且 v 在函数内只有一个 def ⇒ v 可 remat。
  这些都由 allocator/materialize 直接扫指令得到，不引入旁路表。

## 3. 分配算法（explain/select）

```text
deg[v] = 剩余邻居数 + 已着色(fixed)邻居数
k      = |可用寄存器|

while 还有节点:
  有 deg < k 的节点        → 压栈并删除（不占颜色）
  否则有可 spill 的节点     → 选 cost 最小、deg 最大者，加入 spilled 并删除
  否则                     → 剩下的 unspillable 不可着色：报错

select：倒序弹栈，取第一个未被邻居/forbidden/reserved 占用的候选色
```

性质：**一次图、线性更新度数、无重建**。spilled 节点就是没进栈的节点；
select 阶段每个栈节点都必然着色成功（删除时 deg < k）。

代价（`allocate.rkt`）：

```text
cost(v) = Σ_{uses,defs} 4^min(block-depth,5)  −  2 × save-count(v)
```

- `4^depth` 对应 Chez `np-weight-references!`（有 PGO 时可换成 profile 权重）；
- `−2×save-count` 对应 Chez `record-call-live!` 的 `save-weight`：
  跨 call 活着的值“再省一次就得存一次”，因此更该被 spill；
- 循环内的引用权重高，避免把热变量挑成 victim。

## 4. spill 物化（分配之后）

对每个 spilled vreg 的 use/def，在**同一条指令**前后插入 load/store，
目标寄存器从“该位置空闲的分配寄存器”里选：

```text
busy(pos, instr) = { colors[w] | w ∈ live-before[pos] ∪ live-after[pos] }
                 ∪ { instr 里已经出现的 preg }
scratch         = mir-allocatable-registers 里第一个不在 busy 的
```

- 优先用**分配寄存器**而不是 `x29/x30/x31`：后者是 emitter 自己的 scratch，
  用它们会和 `emit` 的立即数展开/聚合返回冲突；
- 空闲寄存器不存在 ⇒ 该指令本身需要超过寄存器数的值 ⇒ 内部错误（可诊断，
  不是“再 spill 一轮”）；
- `save v` / `restore v`：v 已着色 → `store`/`load`；v 被 spill → 删除
  （值本来就在 backup 槽）；
- 常量 remat：spilled 且 def 是唯一 `li` ⇒ use 处 `li scratch, imm`，
  def 那条 `li` 直接删除；
- 同一指令的多个 spilled 操作数各自要一个不同 scratch（最多 3 个：
  `load/store` 的 base/off/src）。

## 5. 不变量

| ID | 不变量 |
|---|---|
| RA1 | 分配只读分析结果；不修改 MIR，不重算 liveness |
| RA2 | 每个 vreg 要么得到 preg，要么在 spilled 集合；spilled 不进颜色表 |
| RA3 | `scratch` / `fixed` 永不进 spilled；它们不可着色时整次编译失败并给出指令/标签 |
| RA4 | materialize 不产生新 vreg；插入的 load/store 只用 preg |
| RA5 | 插入的 scratch 在该指令处不活跃、且不与指令已有 preg 重合 |
| RA6 | value vreg 的 backup 恒为 BIR 帧槽，因此 spill 不新增帧槽 |
| RA7 | 确定性：节点顺序、spill 选择、scratch 选择、fresh 槽分配全序化 |
| RA8 | 帧压缩后 `frame-size` 覆盖所有被引用的槽；param 槽偏移不变（caller 用立即数偏移写参） |
| RA9 | 帧压缩只改 `slot-off` 与 layout 数字字段，不改指令里的槽身份 ⇒ `m-frame` 引用自动跟随 |
| RA10 | 指令里的“某 code 的帧大小”是符号 `m-code-size`，emit 时按最终 layout 解析（RA 之后帧会变小） |
| RA11 | two fresh ids 共享槽 ⇔ owner 区间不相交 |
| RA12 | 段内寄存器的 preg 在该段每个位置都不忙；段不跨 call/barrier；段外不假设寄存器内容 |
| RA13 | 参数（入口处活着、函数内无 def 的 vreg）必须两两干涉：入口事件把它们连成团 |

## 5.1 帧布局（S5）

分配之后大部分 BIR 槽都不再被引用（实测 `runtime-base main`：51 个槽只剩 3 个），
所以 `allocate` 的最后一步是 **帧压缩**：

```text
materialize（spill 物化 + fresh 槽，fresh 槽按 owner 区间复用）
  -> prologue（value 区初始化 + 参数装回）
  -> compact-frame（保留“被引用的槽 ∪ param 槽”，其余从 layout 删除并重排）
```

- `param` 槽 pin 在原偏移：`abi.rkt` 用 `(imm target-off)` 写实参，偏移在 ABI
  展开时就固化了；
- 其余槽只改 `slot-off`，槽对象身份不变，所以 `m-frame` 引用自动跟随；
- 因为压缩发生在 ABI 展开之后，指令里的“帧大小”必须是符号：`(m-code-size code-sym)`，
  由 emit 按最终 layout 解析（否则 caller 仍按旧大小推进 `sfp`，栈一点不省）；
- `tailcall` 的 `target-size <= size` 判定继续用展开时的旧值：压小之后该判定只会
  更保守（放弃可原地重建的机会），不影响正确性。

## 5.2 spill-everywhere（S5c）

被 spill 的 vreg 不再只在每次 use/def 访存。`materialize` 会为它切段：

```text
对 v 的访问位置按升序扫：
  若当前段寄存器在“到下一个访问为止”的每个位置都空闲、且中间没有 call/barrier
    -> 延长当前段
  否则 flush（访问数 >= 2 才保留），在当前位置重新找空闲寄存器开新段
段首是读 -> load 一次；段内直接用寄存器；段尾若段内写过且后面还会读 -> store 一次
保存/恢复点（save/restore）：段覆盖时分别变成 store/load，否则沿用逐次物化
```

- 常量不参与（`li` 唯一 def ⇒ remat 更便宜）；
- 段只能占用 `allocation-registers`；逐次物化的 scratch 走 `spill-scratch` +
  该位置空闲的分配寄存器，并且会被段保留的寄存器挡住（`reserved`）；
- 压力下降的地方会自动开新段，压力高的地方退回逐次 load/store——所以它在
  “同一个值在热块里用很多次”的典型场景下把 visit 次数从 N 次访存降到 2 次。

## 5.3 规模（S5d）

原计划是“干涉图数组化（CSR）”，实测后**没有做**，因为真正的热点不是图：

| 阶段（N=400 同时活跃值） | 改造前 | 改造后 |
|---|---|---|
| `mir-liveness` | 1.2 s | **0.07 s** |
| `mir-live-ranges` | 1.2 s | **0.22 s** |
| 其余（事件/图/着色/物化） | 5.8 s | 1.1 s |
| 合计 | **600 s**（旧 spill 循环）/ 8.2 s | **1.0 s** |

两处改动：

1. **身份哈希**：vreg / alloc-node 是“一个对象一个身份”，图、活集、颜色、访问表
   全部改成 `eq?` 哈希；去重用 `dedupe-eq` 而不是 `remove-duplicates`（后者对透明
   struct 要遍历全部字段）。
2. **去掉冗余活集拷贝**：`before = (after − defs) ∪ uses` 改成“拷贝一次再原地改”；
   ranges 直接遍历 before/after，不再先构造 live-at 集合。

剩下的 Θ(位置 × 活值) 是“逐指令活集”本身的成本；若将来函数规模继续变大，正确的
下一步是把活集换成 bitset（每个 vreg 一位），而不是把图换成 CSR。

## 6. 迁移阶段

| 阶段 | 内容 | 状态 |
|---|---|---|
| S1 | `mir-vreg` 带 `bind-key`/`temp?`；`kind` 语义收紧（`temp` → `scratch`） | ✔ |
| S2 | 单图 explain/select + 循环深度/跨 call 权重；删掉 spill 循环 | ✔ |
| S3 | `materialize`（分配后物化、scratch 按 live 集合选、常量 remat） | ✔ |
| S4 | move hint 偏色（`mov` 对优先同色）、`i-const` 折叠成 `m-imm` | 待做 |
| S5a | fresh 槽按 owner 区间复用（区间图 first-fit） | ✔ |
| S5b | RA 之后压缩帧（丢弃未被引用的槽）+ 帧大小符号化（`m-code-size`） | ✔ |
| S5c | 逐段常驻（spill-everywhere / splitting） | ✔ |
| S5d | 规模：身份哈希 + 去掉冗余活集拷贝（原计划的 CSR 被实测取代，见 §5.2） | ✔ |

验收：`compiler/tests/mir-test.rkt`、新增 `mir-regalloc-test.rkt`、
`racket compiler/tests/run.rkt -j 4` 全绿；`examples/rt/*` 镜像不变或更好。
