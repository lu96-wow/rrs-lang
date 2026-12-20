# 0029 · BIR 槽的局部 interval spill

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：`common/bir.rkt`、`bir/lower-rt.rkt`、`bir/slot-regs.rkt`、
  `backend/emit.rkt`、`vasm/elaborate.rkt`、`tests/local-spill-test.rkt`
- **关联**：`0023`、`0027`、`08 §5`、`13 §3`

## 0. 一句话

把槽分配单位从“slot 的 range 并集”改成单个 live interval：同一个槽仍只有一个
home 寄存器，但未着色的 interval 可以单独留在帧槽，并在 home/memory 边界插入
`i-spill` / `i-reload`。

## 1. 数据

`bir-code` 增加：

```racket
bir-code.instr-homes : hash (eq?) BIR instr/term -> hash slot -> preg | #f
```

- `regs : hash slot -> preg` 仍是槽的唯一 home；
- `instr-homes` 表示该指令处 home 是否生效；
- `#f` 表示这个 interval 走帧槽；
- 缺失的指令（例如 RA 插入的 `i-spill` / `i-reload`）回退到 `regs`；
- 以指令对象为 key（`eq?` hash），因为 machine 位置会在插入 spill/reload 后漂移。

## 2. 分配

`slot-regs` 现在：

1. 把每个槽的 `live-interval-ranges` 拆成 `reg-range(slot,start,end)`；
2. 用 range 作为干涉图顶点；同一槽的 range 互不干涉；
3. 对 range 贪心着色；
4. 每个槽只选一个 home：该槽已着色 range 中总长度最大的颜色；
5. 同一个槽的其它颜色 range 标记为 `memory`；
6. `instr-homes` 标记每条指令处 home 是否生效。

这样不会改变“一个槽一个 home”的后端契约，但避免了“一个区间着不上色就整段落回内存”。

## 3. 局部 spill/reload

`insert-local-spills` 在 interval 边界插入：

- 块内：`home -> memory` 在指令后 `i-spill`，`memory -> home` 在指令前 `i-reload`；
- 跨块边：`home -> memory` 在源块末尾 `i-spill`；
- 跨块边：`memory -> home` 在目标块开头 `i-reload`；
- 混合前驱：如果目标块首是 home，且至少一个前驱末尾是 memory，则所有末尾为
  home 的前驱也必须先 `i-spill`，保证 reload 读到当前帧值；
- 插入的 `i-spill` / `i-reload` 使用 derived source。

## 4. backend / vasm

- backend 增加 `current-instr-homes`；`slot-load/store` 查当前指令的 home，
  `i-spill` / `i-reload` 用全局 home 强制访问帧槽；
- 参数 prologue 只在 entry 处 home 仍生效时装入；
- vasm coalesce 只在 asm 指令处 home 仍生效时把 out/inout 固定到 home；
  memory interval 保留边界 load/store；
- vasm 会把 `i-asm` 替换成新对象，因此 `instr-homes` 同步复制到新 `i-asm`。

## 5. 测试

新增 `tests/local-spill-test.rkt`：

- 单块高压力：13 个值同时 live，后续部分 interval 可 home、部分 memory；
- 跨非相邻 CFG 边 `home -> memory`：源块末尾出现 `i-spill`；
- 跨非相邻 CFG 边 `memory -> home`：目标块开头出现 `i-reload`；
- 混合前驱：home 前驱末尾 spill，join 块开头 reload；
- `machine-test` 检查 vasm 替换后的新 `i-asm` 仍在 `instr-homes` 中。

`compiler/tests/run.rkt` 19/19 通过；QEMU 样例输出不变。

## 6. 非目标

- 同一个槽的不同 interval 不使用不同 home 寄存器；
- 不定义 spill 代价模型或 spill 迭代上限；
- 空 block 的跨块状态传播（当前 rt lower 的 block 都有 term，因此有位置）；
- asm region 内部拆 machine SlotIndex / 跨 region live interval。
