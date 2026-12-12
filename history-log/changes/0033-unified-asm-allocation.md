# 0033 · asm vreg 与 BIR 槽的统一分配

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：新增 `asm-region/prepare.rkt`；`liveness/linearize.rkt` 展开 asm；
  `regalloc/slot.rkt` 统一分配；`asm-region/lower.rkt` 新增 finish 路径；
  `core/bir.rkt` 增加 `asm-colors`；新增 `tests/asm-unified-test.rkt`
- **关联**：`0021`、`0029`、`07 §5`、`13 §1/§3`

## 0. 一句话

asm vreg 不再由独立 region 分配器单独着色；它作为块内短生命期节点，与 BIR 槽
进入同一个 machine live interval / 图着色问题。vreg 身份仍属于当前 asm
表达式，但分配作用域扩展到所在 BIR 基本块/函数。

## 1. 决定

1. **vreg 身份作用域与分配作用域分离**
   - vreg 名字仍只在当前 `(asm ...)` 内可见；
   - 不同 asm 表达式的同名 vreg 是不同身份；
   - 但它们都进入同一个函数级分配图，live range 天然被直线约束限制在块内。
2. **asm 先 prepare，后统一分配**
   - `asm-region/prepare.rkt` 做 validate + region liveness，产出
     `checked` / `liveness` / `by-id` / `order`；
   - `regalloc/slot.rkt` 接收 `asm-preparation`，把 asm 内部指令展开成
     machine 事件；
   - `asm-region/lower.rkt` 的 `finish-asm-regions` 只消费 `bir-code.asm-colors`
     做 vreg -> preg 和 native 化。
3. **machine 事件**
   - `i-asm` 主事件保留 BIR 边界 slot uses/defs；
   - `asm-start` 事件定义 `in/inout` 和 `fixed` vreg，把它们的生命期限制在 region，
     避免向前传播到整个基本块；
   - 每条 raw asm 指令是一个 `asm-sub` 事件，描述 vreg uses/defs；
   - 末尾 `asm-end` 事件把 `out/inout` 和 `fixed` vreg 强制活到 region 末尾。
4. **统一图**
   - slot range 节点只允许 slot-home 寄存器；
   - asm vreg 节点优先用 asm-region 寄存器，其次用当前点空闲的 slot home；
   - `fixed-reg` 是预着色节点；
   - 物理 clobber 是 per-vertex forbidden；
   - `out/inout` 绑定是 coalescing 候选：着色后优先让 slot home 与 vreg 同色，
     从而省略边界 load/store。
5. **兼容路径保留**
   - 没有 `asm-colors` 时，`lower-asm-regions` 仍走旧的 region 局部
     liveness/allocate 路径，供现有测试和单独调用使用。

## 2. 局部架构

```text
i-asm
  -> asm-region/validate       checked-region（只校验）
  -> asm-region/events         asm-start / asm-sub / asm-end
  -> liveness/linearize+cfg    machine liveness + intervals
  -> regalloc/node             slot range + asm vreg 节点/干涉
  -> regalloc/asm-nodes        fixed/coalesce/cost/spill slot/asm-colors
  -> regalloc/slot             统一 victim/coloring + slot home
  -> regalloc/spill-plan       asm-plans（load/store/instr + scratch）
  -> asm-region/lower          materialize native + 边界 i-spill/i-reload
```

边界规则：

- `asm-region/prepare` 不再计算 region liveness，也不依赖 liveness；
- `liveness` 不依赖 asm 语法模型，只消费通用 `mevent`；
- `lower` 不再重跑 liveness/着色，只消费 `asm-colors` / `asm-plans`；
- `region-liveness` / `region-alloc` / `asm-region/elaborate` 已删除；
  旧的 region 局部分配不再进入主 API 或 lower。

## 3. 影响的不变量

- BIR 槽仍然是函数级分配；没有退化成按基本块分配。
- asm region 仍然不能跨基本块；validation 的直线控制流限制不变。
- 物理寄存器仍只能通过 `fixed-reg` 进入分配；指令操作数只认 vreg。
- 未着色的 asm vreg 进入 frame spill：bind 使用源槽，temp 按 live range 复用
  新增的 8 字节槽；spill plan 做 lazy load/dirty store。
- bind 的源槽如果在 asm 点仍有 register home，spill 路径在 asm 前后插入
  `i-spill` / `i-reload`，保证帧槽与 home 一致。
- `s7-s11` 固定角色、emitter scratch 的边界不变。

## 4. 测试

新增 `tests/asm-unified-test.rkt`：

- `linearize-code #:asm-checked` 产生 `asm-sub` 事件；
- 用 `fixed-reg` 占满 asm-region 寄存器后，普通 temp 能从 slot-home 寄存器取色；
- `bir-code.asm-colors` 中显式 fixed 颜色保持不变；
- 21 个同时 live 的 temp 触发 frame spill；
- 连续使用的 spilled vreg 只产生一次 load/store；
- 两个不相交 asm 的 spilled temp 复用同一个 spill 槽。

已有测试：

- `rt-asm-ext-test` 的 live 槽会直接避开 asm fixed，不再需要 asm 前后
  spill/reload；
- `local-spill-test`、`regalloc-test`、`machine-test`、`srcloc-test` 通过；
- `asm-coalesce`、`asm`、`asm-global` 在 QEMU 上输出不变。

## 5. 非目标

- 引入 asm 内部 CFG；asm 仍是直线块。
- 向量 V 的寄存器类。
- 把 emitter 的 scratch 序列完全改成可分配 vreg。

## 6. frame spill

统一分配中加入 asm vreg frame spill：

1. **spill 槽复用**
   - bind 的 spill home 复用源槽；
   - temp 的 8 字节 raw spill 槽按 live range 复用，不重叠的 temp 共享槽。
2. **victim 选择**
   - asm vreg 的 spill cost = 2×reads + 2×writes + 边界绑定 + coalescing 保护；
   - 着色失败时，从 uncolored 自身和已着色邻居中选 cost 最低的 victim，
     移出图后重试（Chez 式迭代 spill）。
3. **lazy load/store**
   - spilled vreg 首次读时 load 到 scratch，写后标 dirty；
   - 连续使用时保持 scratch，只在 live range 结束、换出、region 末尾 store；
   - 不再每条 raw 指令都 load/store。
4. **动态 scratch**
   - scratch 从当前指令处空闲的 slot-home/asm-region 寄存器以及
     `asm-spill-scratch-registers` 中选；x31/t6 不进入 held scratch。
   - 被 colored live value、fixed vreg、物理 clobber 占用的寄存器不可用；
   - eviction 优先换出下一次使用最远的 spilled vreg；
   - x31/t6 留给 `slot-store` 的大偏移地址 scratch，不作为 spill 值 scratch。

bind 源槽若在 asm 点仍有 home，asm 前后插入 `i-spill` / `i-reload`。
