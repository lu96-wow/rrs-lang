# regalloc/ — 图着色与分配

| 文件 | 内容 |
|---|---|
| `color.rkt` | degree-order / greedy-color |
| `slot.rkt` | range 干涉、每槽唯一 home、local/clobber spill |
| `region-alloc.rkt` | asm region 局部着色 |

分配单位是单个 live interval。一个槽仍只有一个 home；未着色的 interval
在帧槽，通过 `i-spill` / `i-reload` 在边界切换。`instr-homes` 记录每个指令处
home 是否生效。寄存器分区来自 `common/registers.rkt`。
