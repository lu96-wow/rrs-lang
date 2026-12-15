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
