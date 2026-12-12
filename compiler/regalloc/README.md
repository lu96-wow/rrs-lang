# regalloc/ — 通用图着色

| 文件 | 内容 |
|---|---|
| `color.rkt` | `degree-order` / `greedy-color`（基线）、`explain-color`（Chaitin explain/select） |
| `node.rkt` | 通用 `alloc-node`：ranges / candidates / fixed / forbidden / coalesce / spill cost；`node-interference`（重叠）与 `node-interference-live`（按 live 集合） |

`regalloc` 不认识 BIR、asm 或 MIR；MIR 分配在 `mir/allocate.rkt` 中把
`mir-vreg` 转成 `alloc-node`，再复用这里的干涉图与着色。
寄存器分区来自 `common/registers.rkt`。

MIR 用的是 `explain-color`（不是 `greedy-color`）：单图、增量度数、
spill 只是“节点离图”，因此不需要为 spill 重建图或重跑 liveness。
`greedy-color` 保留作基线/对照。
