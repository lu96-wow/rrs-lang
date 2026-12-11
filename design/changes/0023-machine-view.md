# 0023 · machine 视图：SlotIndex / CFG liveness / live interval

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：新增 `compiler/machine/`；`compiler/bir/slot-regs.rkt` 改用 machine liveness / intervals
- **关联**：`08`、`13`、`T5`

## 0. 一句话

在 BIR 之上加一层确定性的 machine 视图：块/指令得到扁平位置，CFG 上计算 liveness，
每个槽得到 live interval；BIR 槽分配不再直接按 block 现场重算图，而是使用 interval 干涉。

## 1. 决定

1. **SlotIndex = 扁平指令位置**
   - block 顺序使用 `bir-code-blocks` 的确定顺序；
   - 每个 `bir-block-instrs` 指令和 term 占一个位置；
   - `i-asm` 在 machine 层是一个位置；内部由 `asm-region` 处理。
2. **CFG liveness 保留函数级**
   - block use/def + successors 定点；
   - 得到 `live-in` / `live-out` 与每条指令的 `live-before` / `live-after`。
3. **分配单位是 live interval**
   - 连续活跃位置合并成 `(start . end)`；
   - 多段区间用于循环/回边；相邻线性位置只有在 CFG 有边时才合并；
   - 干涉图由 interval 重叠构造。
4. **slot-regs 使用 machine 层**
   - call/asm clobber spill 使用 machine live-in/out；
   - 图着色使用 interval 干涉图；
   - 候选槽、home 选择、spill/reload 仍归 BIR 槽分配。

## 2. 影响的不变量

- `08`/`13` 的“BIR 后是槽级”不变；machine 层不改变 BIR。
- `E2` 确定性：位置顺序只来自 block 顺序 × 源码顺序。
- `13 §3` 的固定寄存器/asm 约束不变；asm region 仍是局部作用域。

## 3. 测试

新增 `compiler/tests/machine-test.rkt`：

- 位置连续，block start/end 与首末指令一致；
- 循环函数产生多段/跨块 live interval；
- CFG 存在后继边；
- interval 干涉可驱动 slot-regs 着色。

`compiler/tests/run.rkt` 全通过；asm/alloc 示例 QEMU 输出不变。

## 4. 非目标

- 源位置到最终 byte offset 的映射；
- 机器指令级（asm 内部）跨 region live interval；
- 向量；
- spill 策略从“整 live range 不分配”升级为区间拆分。
