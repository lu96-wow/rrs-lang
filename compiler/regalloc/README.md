# regalloc/ — 图着色与分配

| 文件 | 内容 |
|---|---|
| `color.rkt` | degree-order / greedy-color |
| `slot.rkt` | 统一分配图：slot range + asm vreg；每槽唯一 home、local/clobber spill |
| `region-alloc.rkt` | 兼容路径：asm region 局部着色 |

分配单位是 live interval 段。BIR 槽和 asm vreg 进入同一个 machine 分配图：
slot range 只允许 slot-home 寄存器；asm vreg 优先用 asm-region 寄存器，其次用
当前点空闲的 slot home。`fixed-reg` 是预着色节点，`out/inout` 是 coalescing
候选。一个槽仍只有一个 home；未着色的 slot interval 在帧槽，通过
`i-spill` / `i-reload` 在边界切换。未着色的 asm vreg 也进入 frame spill：
victim 由 spill cost/degree 迭代选择；bind 复用源槽，temp 的 spill 槽按
live range 复用。`instr-homes` 记录每个指令处 home
是否生效，`asm-colors` 记录每个 `i-asm` 内 vreg 的最终 `preg | slot`。
寄存器分区来自 `common/registers.rkt`。
