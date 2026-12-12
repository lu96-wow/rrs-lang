# regalloc/ — 通用图着色

| 文件 | 内容 |
|---|---|
| `color.rkt` | degree-order / greedy-color |
| `node.rkt` | 通用 alloc-node：ranges / candidates / fixed / forbidden / coalesce / spill cost |

`regalloc` 不认识 BIR、asm 或 MIR；MIR 分配在 `mir/allocate.rkt` 中把
`mir-vreg` 转成 `alloc-node`，再复用这里的干涉图与着色。
寄存器分区来自 `common/registers.rkt`。
