# rt 后端：barrier 活跃性、权重与 spill-plan

> 状态：已实现。代码在 `compiler/core/`：
> `dce.rkt`、`liveness.rkt`（barrier-sites/dead-pure）、`weights.rkt`、
> `spill.rkt`（槽复用/参数 home/remat）、`spill-plan.rkt`、`materialize.rkt`
> （planned 物化）、`tailcall`/`emit.rkt`（栈检查/overflow/underflow）、
> `pipeline.rkt`。
> 测试在 `compiler/tests/core/spill-plan-test.rkt`、
> `dce-test.rkt`、`tailcall-test.rkt` 与 `image-qemu-test.rkt`。
>
> 参考 `refs/chez/s/cpnanopass.ss` 的 `np-allocate-registers` /
> `np-weight-references!` / `record-call-live!` 的计算思路；数据仍全部使用
> 可打印 s-exp + bitset，pass 保持纯函数，不引入 Chez 的 mutable 全局状态。

---

## 1. 从 Chez 取的计算思路

| Chez | rt 后端对应 |
|---|---|
| 全实体 bitset 活集、逐指令 live 信息 | 块级 live-in/out bitset + 反向 fold 派生 before/after |
| call/newframe 单独计算 live-call | `barrier-sites` 逐位置记录 `(pos kind live)`；`call-live` 仍为 call 站点并集 |
| `np-weight-references!` 的 `4^min(depth,5)` 引用权重 | `weights.ref` |
| `record-call-live!` 的 save-weight（2 × call weight） | `weights.save` |
| `$add-move!` 的加权 move set | `weights.moves`（weight 降序） |
| spill slot 按冲突/move 关系选择 home | `spill-slots` 支持 size/align 类别复用 + move-related home 优先 |
| local-save（`ref-weight >= save-weight` 时局部保留寄存器副本） | `spill-plan` 的 block-local、barrier-local 寄存器段 |

不搬的部分：

- newframe / 动态 fp-offset：rt ABI 是 caller 静态建 callee 帧；
- poison-cset（>1000 变量规模优化）：等有超大函数再评估；
- unspillable 重试：rt 目前没有 instruction selection 新造 vreg，asm fixed 用
  precolored + diagnostic 处理；
- GC/closure live-pointer mask：属于 scheme 核心，不进入 rt 后端。

---

## 2. 数据契约

### 2.1 `live-info` 扩展

```scheme
(live-info
  (nvregs n)
  (live-in  (bits ...))
  (live-out (bits ...))
  (call-live (v ...))                         ; call barrier 并集，供 forced-spill 分配器使用
  (barrier-sites ((pos kind (v ...)) ...))    ; kind = call | tailcall | asm
  (dead-pure (pos ...)))                      ; 唯一 vreg 结果不 live 的纯指令
```

```text
barrier-live(pos, kind) = live-after(pos) − defs(pos)
```

- 只有 `call` 站点进入 `call-live` → allocator 的 forced spill；
- `tailcall` 没有后继（不返回），不进入 `call-live`；`tailcall` 与 `asm` 都作为
  barrier-sites 记录，`spill-plan` 的寄存器段不得跨过它们；
- `dead-pure` 记录 `const/mov/binop/cmp/norm/lea` 中唯一结果不活跃的位置，
  供 DCE 删除；
- `verify-live-info` 用反向 fold 复核 barrier-sites / call-live / dead-pure。

### 2.2 `weights`

```scheme
(weights
  (ref   ((v weight) ...))
  (save  ((v weight) ...))
  (moves ((v1 v2 weight) ...)))
```

- `ref`: 每个 use/def 加 `4^min(block-depth, 5)`；
- `save`: v 出现在 call barrier-live 时加 `2 × block-weight(call)`；
- `moves`: 收集 `mov v1,v2`，每条 weight 2，按权重降序、id 升序输出。

### 2.3 `spill-plan`

```scheme
(spill-plan
  (segments
    ((v ((start end preg load? store?) ...)) ...))
  (stats ((segments n) (cached-vregs m))))
```

段语义（v1 为 block-local、barrier-local）：

- `[start,end]` 是同一 block 内不跨 call/asm 的连续位置区间；
- 该区间内 v 用候选寄存器 `preg` 代替逐次 home 槽访问；
- `preg ∈ allocation-registers`，在区间每个位置都不是 busy：
  - 不是 before/after 活值的颜色；
  - 不是指令 reads/writes 的颜色；
  - 不是指令字面 preg/fixed；
  - 不与同位置其他段共用；
- 区间内至少两次访问才建段；
- `load?`：第一次访问是读 → 在段首插一次 load；
- `store?`：段内有 def 且 v 在最后一次访问后仍 live → 在段尾 store；
  若段尾是 terminator，store 插在 terminator 之前；
- 若没有空闲候选寄存器，则不建段，materialize 退回 `x5/x6/x7` 逐次
  load/store；
- remat 的 const vreg 不建段。

### 2.4 dead-pure DCE（`core/dce.rkt`）

Chez 的 `live-info-useless` 思路：

- `liveness` 对纯指令（`const/mov/binop/cmp/norm/lea`）检查唯一 vreg 结果是否在
  `live-after` 中；不在则把该位置记入 `live-info.dead-pure`；
- `remove-dead-pure` 按位置删除这些指令，保留 terminator；
- `eliminate-dead-pure` 迭代到不动点，清掉 `v0 -> v1 -> v2` 这类纯死链；
- `load/store/call/copy/asm/global-*` 与所有控制指令永不删除；
- pipeline 在最终 liveness/weights/interference 之前调用 `eliminate-dead-pure`；
  单独调用 `liveness` 会得到 `dead-pure`，`materialize-fun` 要求显式
  `spill-plan`（`materialize-fallback-fun` 仅供测试/诊断）。

### 2.5 `spill-map` 槽复用

- `spill-map` 分开 `slots`（新建槽定义）、`homes`（vreg→slot-id）与
  `remat`；新建槽追加到 fun slots 末尾；
- 同 `(size align)` 类别的 spilled vreg 可复用槽（signed/unsigned 不同也可，
  实际访问宽度来自指令/vreg 类型）；
- 若提供了 move hints（pipeline 传入 `ra-problem-moves`），优先尝试
  move-related 变量已分配的兼容槽，否则再按 created 槽 first-fit。

---

## 3. 流水线

```text
core IR
  -> eliminate-dead-pure ; dead-pure 指令迭代删除（先于最终分析）
  -> build-cfg
  -> liveness            ; block live-in/out + barrier-sites + call-live + dead-pure
  -> weights             ; ref / save / weighted moves
  -> interference        ; defs × (live-after ∪ defs), call-live forced
  -> allocate            ; simplify/select + weighted move hint
  -> spill-slots         ; home slots (size-class reuse + move preference + remat)
  -> build-spill-plan    ; barrier-local / linear-block register segments
  -> materialize-fun     ; planned segments + fallback per-use scratch
  -> frame-module -> emit-module
```

`run-backend` 的 `backend-result` 新增 `weights`、`spill-plan` 两个字段；
其他阶段位置和形状保持兼容。

---

## 3.1 后续已实现的扩展

### 跨线性 block 的 spill-plan

- `linear-block-groups` 把连续布局的 block 串成线性链，条件是：
  - 当前 block 以 `jump` 跳到布局下一个 block；
  - 下一个 block 只有一个前驱；
- 链内按连续位置区间切 barrier，segment 可以跨这种唯一执行边；
- 其他边（`brz` 分支、多前驱 merge）禁止跨，`verify-spill-plan` 会检查
  `segment crosses a non-linear block boundary`；
- planned materialize 在所有 block 间保持同一个 cache 向量（布局顺序与线性链
  一致）；
- segment 分配按“可用 preg 数最少优先（MRV），再看原优先级”贪心选择，
  减少受限 segment 被灵活性大的 segment 抢走唯一寄存器的情况。

### 参数槽 home 复用

- 标量参数在入口只被一次 `load` 从参数槽读入，且该参数槽在函数内没有其他
  slot 操作数引用（没有 store/lea/地址逃逸）时，spilled vreg 直接把原参数槽
  作为 home；
- 不新增重复 spill 槽；`append-spill-slots` 会过滤已存在的 slot id。

### 加权 move hint 进入 allocator

- `ra-problem` 只有一份显式加权 move 字段：
  ```scheme
  (moves ((v1 v2 weight) ...))
  ```
  不再保留未加权的旧 `moves` 形式，也不存在缺省 weight=1 的隐式回退；
- `interference fun live weights` 必须传入显式 `weights` 数据，move hints
  直接取自 `weights.moves`；
- `allocate` 按权重降序选择 move-related register hint；
- 手工构造 `make-ra-problem` 时 `moves` 也是必需的显式三槽列表。

### 栈检查 / overflow / underflow / tailcall

- `emit-call` 在写帧前检查 `sfp + self-size + callee-size <= slim`；
  失败跳 per-call slow path；
- slow path 从分段栈 arena `seg-ap/seg-lim` 分配 `max(4096, align(64+callee-size, 16))` 字节新段
  （boot 中 arena 为初始段、heap 为溢出段），写 64B 段头：
  `link/limit/flags/ur.ret-addr/ur.parent-sfp`，第一帧
  `SFP[0]=underflow_entry, SFP[2]=0`，复制参数后切换 `seg/slim/sfp`；
- `boot.rkt` 初始化初始段头（limit=4096, flags.bottom=1）并把 `slim` 指向
  `arena-end`；
- `emit-module` 输出共享 `underflow_entry` / `stack-fault`：
  underflow 从段头恢复父段 `seg/slim/sfp` 并跳到 `ur.ret-addr`；
- core IR 新增 terminator `(tailcall src code rand...)`；
- lower 在 return/tail 位置把直接/`lambda-ptr` 标量调用降成 `tailcall`；
- `emit-tailcall` 快路径原地重建：保留 `SFP[0]/SFP[2]`，写 `SFP[1]` 为
  no-scan 标记（0），参数复制到当前 `sfp` 的目标参数槽，检查
  `sfp + callee-size <= slim`；跨段慢路径分配新段，`ur` 取当前帧
  `SFP[0]/SFP[2]`；
- 若源参数槽与目标参数槽发生非平凡重叠（例如交换槽；同位置同宽允许），
  fallback 为普通 `call` + `return`，语义仍是尾调用但使用新帧；
- `image-qemu-test` 增加 200 层递归测试，实际跨越一次 4096B 段 overflow 并
  经 underflow 返回，QEMU 输出 `OK`。

## 4. 不变量

| ID | 不变量 |
|---|---|
| SP1 | `barrier-live(pos) = live-after(pos) − defs(pos)`，`call-live` 等于所有 call site 的并集 |
| SP2 | `weights.ref/save/moves` 只依赖 core IR + live-info，输出排序确定 |
| SP3 | spill 槽复用的两个 vreg 同 size/align 且在完整干涉图中不相邻 |
| SP4 | 同一 vreg 的段按 start 升序且不重叠 |
| SP5 | 段不跨 call/asm barrier |
| SP6 | 同位置的段使用不同 preg，且 preg 在该位置不是 busy/fixed |
| SP7 | `load?` 段首条指令读 v；`store?` 段尾 v 仍 live |
| SP8 | planned materialize 之后 final IR 无 vreg，且语义等价于逐次 load/store |
| SP9 | `dead-pure` 只包含纯操作且唯一 vreg 结果在 live-after 中不活跃；DCE 不动 terminator/有副作用指令 |
| SP10 | 跨 block 段只跨越 `jump` 到布局下一 block 且该 block 单前驱的唯一边 |
| SP11 | 参数 home 复用要求参数槽唯一出现在入口 load 且无其他 slot 操作数引用 |
| SP12 | `ra-problem.moves` 唯一表示为 `((v1 v2 weight) ...)`；`interference` 必须显式传入 `weights`，无隐式缺省权重 |
| SP13 | 调用/尾调用写帧前必须满足 `sfp(+self)+callee-size <= slim`，失败走 overflow slow path |
| SP14 | 新段第一帧 `SFP[0]=underflow_entry, SFP[2]=0`；段头写 `link/limit/flags/ur.ret/ur.parent` |
| SP15 | 尾调用快路径保持 `SFP[0]/SFP[2]`，参数槽非平凡重叠时 fallback 普通 call+return |

---

## 5. 设计：更完整的 segment 分配（评估后暂缓）

> 状态：设计储备，**当前不实现**；当前实现仍是 §3.1 的“单整段 + MRV 贪心”。
>
> 评估结论：完整方案（拆段 + 回溯/分支定界）的复杂度明显高于当前项目
> 样例能获得的收益，暂不引入。保留本文作为以后出现大函数/真实漏缓存证据
> 时的设计参考；若实施，先做 5.7 的阶段 A，且先用统计确认确有“整段无可用
> 寄存器但子段可缓存”或“贪心非最优”的实际 case。
>
> 当前样例上的依据：
> - `tests/syntax` 的 spilled vreg 大多为 0–7 个；`01-reader` 的 3 个 spilled
>   vreg 每个 barrier region 只有一次访问（结构上不能建段）；
> - `07-pointers` 的 7 个 spilled vreg 已缓存 6 个，唯一未缓存的 v=9 访问分布
>   在 call barrier 位置及跨非线性 block 的位置，拆段/回溯也不能改善；
> - `08-values-misc` 的 3 个 spilled vreg 全部已有段；
> - 每 region 候选很少、可用候选寄存器有 16 个，MRV 贪心尚未在真实用例中
>   出现可证明的次优；拆段还会增加候选数、load/store 边界与 verifier 状态，
>   维护成本高而当前收益接近 0。
>
> 因此现在只保留小改动空间（例如动态刷新 MRV 计数）才值得考虑；完整回溯 /
> 区间拆段等出现实测收益后再做。

### 5.1 项目实际需要什么

先区分三个容易混在一起的问题：

1. **全局分配器是否要换算法**：不需要。`allocate.rkt` 已经用 Chaitin
   simplify/select + optimistic coloring 处理一般干涉图、forced call-live、
   fixed asm；换成线性扫描会破坏现有 fixed/forced/asm 契约，收益也不明确。
2. **`spill-plan` 是否只是“区间图贪心着色”**：不只是。每个候选段有：
   - 可选的收益（可以放弃，退回逐次 load/store）；
   - 因已着色 vreg / literal / fixed preg 而变化的**可用寄存器集合**
     （list constraints）；
   - 同一 vreg 的段不能重叠（可以拆成多个不重叠段）；
   - barrier、非线性 block 边界约束。
   这等价于“带逐段可用色列表的加权可选区间着色”（weighted list coloring
   on interval graphs）。所有段共享同一候选集且必须全选时，按端点扫描的区间
   着色是贪心的；但加入列表约束、可选子集和拆分后，简单贪心不再保证最优，
   一般情形属于 list coloring / precoloring extension 的困难变体，不存在
   “再写一个区间贪心就完整”的捷径。
3. **当前项目规模与真实瓶颈**：
   - `tests/syntax` 样例函数约 < 300 个位置，spilled vreg 通常 0–7 个；
   - 像 `01-reader` 那样跨多个 call 存活的值，每个 barrier region 内往往只有
     一次访问，本来就无法形成缓存段（不是分配失败）；
   - 当前真正会漏掉的情况有两类：
     a. 一个 region 内多个候选段的可用色互相挤占，MRV 贪心一次定色后不回溯；
     b. 一个 vreg 的完整 `[first,last]` 跨度内没有单一空闲寄存器，但其中局部
        子区间有空闲寄存器；当前不拆段，直接整段放弃。

因此本项目需要的是：**在 `spill-plan` 内做 region 局部的、有确定预算的
“可拆段候选 + 回溯/分支定界着色”**，而不是重写全局分配器，也不是引入
外部 ILP/PBQP 求解器。

### 5.2 参考资料与取舍

- `refs/chez/s/cpnanopass.ss` 的 `np-allocate-registers`：
  - 图着色 + spillable conflict set；
  - `local-save` 在调用附近的局部寄存器缓存；
  - 权重 `4^min(depth,5)` 与 call-save 权重。
  本项目已借用权重与 local-save 思路；本设计继续把段收益局部化，不再引入
  Chez 的 mutable 全局状态与大函数 poison-cset 复杂度。
- LLVM `Greedy` / `LinearScan` 文档（`refs/abi-docs/web/llvm-CodeGenerator.txt`）：
  - 生产分配器的关键不是单一贪心，而是 live range splitting + spill cost
    优先级 + 有界的局部重写；
  - PBQP 等全局求解器成本过高，不适合当前纯 s-exp、可打印、确定性契约。
- `refs/mezzano/compiler/backend/register-allocation.lisp`：
  - 区间带 `live-range-conflicts`，溢出时选最长区间；
  - 说明“逐区间记录可用/冲突集合”是常见做法，但它不是本次的全局分配器方案。
- 区间调度结论：
  - 无列表约束、固定 k 台机器的加权区间调度可化为 min-cost flow；
  - 一旦每个区间有不同可用机器集合（本项目的 busy/fixed 造成），就变成
    带资格约束的调度/list coloring，不能直接套普通区间贪心或简单流网络；
  - 由于 region 实际上很小，**有预算的分支定界**比引入通用求解器更符合项目。

### 5.3 数据契约

对外 `spill-plan` 形状保持兼容：

```scheme
(spill-plan
  (segments ((v ((start end preg load? store?) ...)) ...))
  (stats ((segments n) (cached-vregs m)
          (regions r) (components c)
          (search-nodes sn) (truncated tc))))
```

- `segments` 不变：materialize 已经支持同一 vreg 多个不重叠段；
- `stats` 只做可观测性扩展；`search-nodes`/`truncated` 用确定性的节点计数，
  不依赖 wall-clock；
- 内部候选是临时数据，不进入跨 pass 契约；若输出调试可投影为可打印列表。

内部 `free-mask`：每个 position 一个 16-bit 整数位掩码（第 i 位对应
`allocation-registers` 第 i 个寄存器），表示该位置所有候选寄存器中“不 busy”
的集合。它只用于本 pass 的快速区间交集，不改变 `busy-v` 的判定定义：

```text
busy(pos) = literal/fixed pregs
          ∪ colors(live-before ∪ live-after)
          ∪ colors(reads(pos) ∪ writes(pos))
```

### 5.4 候选生成：允许按 access 拆段

保留现有 `linear-block-groups` + barrier region 切分；对每个 region：

1. 对每个可缓存（spilled 且非 remat）vreg，收集 region 内所有访问位置
   `ps = (p0 p1 ... p{k-1})`（访问 = 该位置指令读或写该 vreg）；
2. 对每个起始访问下标 `i`，从 `j=i` 向后扩展终点：
   - 维护 `allowed-mask = ∩ free-mask[pos]`（`pos` 从 `ps[i]` 连续扫到
     `ps[j]`，包含中间无访问的间隙位置）；
   - 若 `allowed-mask = 0`，立即停止扩展（交集只会继续缩小）；
   - 对 `j > i` 生成候选段 `[ps[i], ps[j]]`（至少两个访问位置）：
     ```text
     load?  = ps[i] 位置指令读该 vreg
     store? = [ps[i],ps[j]] 内有写该 vreg 且 vreg 在 ps[j] 的 live-after 中
     ```
   - 段必须是同一 region 内（不跨 barrier、不跨非线性 block 边界）；
3. 候选收益 `profit` 按该段覆盖的访问位置计算，而不是整函数 ref 权重：
   ```text
   access-value(pos) = block-weight(pos) * 该位置 vreg 操作数出现次数
   profit = Σ_{ps[i]..ps[j]} access-value(pos)
            - (load?  ? block-weight(ps[i]) : 0)
            - (store? ? block-weight(ps[j]) : 0)
   ```
   只保留 `profit > 0` 的候选；若 `profit = 0`，占用寄存器没有收益，直接
   退回 fallback。
4. 同一 vreg 的不重叠候选可以在最终方案中同时选中；重叠候选互斥（即使给
   不同 preg 也不能同时选，因为一个 vreg 同一位置只能有一个缓存值）。

复杂度：每个 region 每个 vreg 是 `O(k^2)` 个候选（`k` 为该 region 内访问
次数），但扩展时一旦 `allowed-mask = 0` 就剪枝；典型样例 `k` 很小。实现时
可先不设候选硬上限；若后续大函数出现候选爆炸，再加确定性的候选预算/窗口，
并把截断计入 `stats`，而不是让搜索时间失控。

### 5.5 求解：贪心种子 + 连通分量 + 有界分支定界

1. **先按 region 分组**：不同 region 的位置不相交，寄存器互不冲突，完全独立。
2. **再做区间连通分量分解**：在同一 region 内，两候选若区间重叠
   （`not (or (< last1 first2) (< last2 first1))`）就属于同一 conflict 分量。
   不同分量的区间不相交，可各自求解后合并；同 vreg 的不重叠段也可跨分量
   同时保留。
3. **贪心种子**：保留现有 MRV 思路作为初始可行解（同时保证预算耗尽时有解）：
   - 按 `(allowed-count asc, profit desc, span asc, v asc, first asc, last asc)`
     排序；
   - 依次尝试按 `allocation-registers` 顺序找第一个在该段所有位置都未被
     reserved 的 preg；检查同 vreg 已选段不重叠；
   - 得到初始 `best`。
4. **分支定界搜索**每个分量：
   - 状态：剩余候选集合、已选段、每位置 `reserved-mask`、每 vreg 已选区间、
     当前总 `profit`；
   - 上界：`current-profit + Σ(剩余候选 profit)`；若严格小于 `best`（或按
     下面的 tie-break 不可能更好）则剪枝；
   - 选择下一个候选：先做强制跳过——若某候选与已选同 vreg 段重叠，或在当前
     `reserved` 下可用色为空，则它只能走 skip；否则按动态 MRV 选择当前可用
     preg 数最少的候选，平局按 `profit desc, span asc, v asc, first asc, last asc`；
   - 分支顺序：
     a. 对每个当前可用 preg（按 `allocation-registers` 固定顺序）：选中该候选，
        在 `[first,last]` 每个位置置位 `reserved-mask`，递归；
     b. skip 该候选，递归；
   - 目标比较采用确定性的全序：
     `(总 profit 更大；其次段数更少；其次按 ((v first last preg) ...) 字典序更小)`；
   - 节点预算：每个 region（或分量）最多 `N` 个搜索节点（实现时定为显式常量，
     例如 4096，并写进文档/测试），到达预算立即停止该分量的搜索，保留当前
     `best`，累计 `search-nodes` 和 `truncated`；
   - 搜索全程只用列表/向量/位掩码，不依赖 hash 迭代顺序或时间，结果确定。

这样：
- 小分量在预算内得到最优解；
- 大分量最坏仍有预算上界，且始终返回有效贪心/更优解；
- 不会因为寄存器标签多（16 个）而做无意义的全排列：MRV 先处理受限段，
  skip 分支与上界剪枝省略低收益组合。

### 5.6 materialize 与 verify 的影响

- `materialize-fun` 不需要新指令或新段格式：现有 `plan-start-end-maps` 已按
  start/end 激活/关闭 cache，支持同一 vreg 多个不重叠段；只需保证拆段生成
  的 `load?`/`store?` 正确。
- `verify-spill-plan` 加强以下检查：
  - 段首/段尾位置确实是该 vreg 的访问位置；
  - `load?` 当且仅当段首访问读该 vreg；
  - 段内有 def 且 vreg 在段尾 live-after 中时 `store?` 必须为真；
    `store?` 为真时这两个条件都必须成立；
  - 同 vreg 段不重叠；同位置不共用 preg；不跨 barrier/非线性边界；
  - 现有 `load?/store?`、busy 检查保留。
- `materialize-fallback-fun` 仍是语义基准；测试可比较 planned 与 fallback
  在拆分边界上的 slot traffic 和 final IR 合法性。

### 5.7 测试与落地顺序

建议分两步实现，保持测试始终可跑：

1. **阶段 A：候选拆段 + 收益模型**
   - 保持当前贪心分配器，先生成带 `profit` 的子段候选；
   - 加“整段无单一空闲寄存器、但子段可缓存”的用例，确认会拆成多个段；
   - 加 `verify-spill-plan` 的加强检查，确认现有测试仍通过。
2. **阶段 B：region/分量 + 有界回溯**
   - 加入贪心种子、分支定界、预算和 stats；
   - 加“MRV 贪心非最优、回溯可改进”的手写 IR 用例；
   - 加同输入重复运行 `equal?`、统计确定性、截断时仍通过 verify 的用例；
   - 跑完整测试与 QEMU smoke。

非目标：

- 不替换全局 `allocate.rkt`；
- 不引入外部求解器、不依赖时间预算；
- 不改变 `spill-plan` 的段数据形状；
- 不把 `spill-plan` 的搜索变成跨函数/跨 region 的全局优化。
