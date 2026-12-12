# regalloc/ — 图着色与分配

| 文件 | 内容 |
|---|---|
| `color.rkt` | degree-order / greedy-color |
| `node.rkt` | 通用 alloc-node：ranges / candidates / fixed / forbidden / coalesce / spill cost |
| `slot.rkt` | BIR 槽节点、slot home、local/clobber spill、BIR-only `assign-slot-registers` |

`regalloc` 不认识 asm-region。asm vreg 由 `asm-region/asm-nodes.rkt` 转成同一个
`alloc-node`，统一分配编排在 `asm-region/allocate.rkt`。BIR-only 的
`assign-slot-registers` 直接产出 `machine-module`；通用分配原语按 per-code
`slot-allocation` 返回。
一个槽仍只有一个 home；未着色的 slot interval 在帧槽，通过 `i-spill` /
`i-reload` 在边界切换。`slot-allocation` 记录 regs 与逐指令 homes。
寄存器分区来自 `common/registers.rkt`。
