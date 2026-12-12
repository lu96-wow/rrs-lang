# asm-region/ — 内嵌 asm 的局部作用域

一个 `(asm ...)` = 一个 region。vreg/fixed 身份只在 region 内存在，跨 region 的
值必须走 rt 槽。但分配作用域可以统一到所在 BIR 基本块/函数分配图。

| 文件 | 内容 |
|---|---|
| `region-model.rkt` | ar-bind / ar-fixed / ar-region / ar-instr / ar-checked-region / asm-vreg |
| `validate.rkt` | bind、fixed、effects、物理寄存器边界、直线控制流 |
| `prepare.rkt` | validate -> checked + region liveness（不分配颜色） |
| `elaborate.rkt` | 兼容路径：validate -> region liveness -> region allocate |
| `lower.rkt` | 统一路径 finish（消费 asm-colors）；兼容路径 i-asm -> region -> native |

统一路径由 `driver/compile-image` 使用：`prepare.rkt` 先准备约束，
`regalloc/slot.rkt` 把 asm vreg 与 BIR 槽放进同一张图着色，
`lower.rkt` 只做 vreg -> preg 替换、frame spill plan 和 native 化。
未着色的 bind 用源槽作为 spill home；temp 在 frame raw 区新增 8 字节槽，
并按 live range 复用。spill plan 在每个 raw 指令处从当前空闲的
slot-home/asm-region/extra scratch 中取 scratch（x31/t6 保留给地址计算），用 lazy load/dirty store
只在首次读、换出和 live range 结束时搬运。源槽若仍有 register home，
asm 前后插入 `i-spill` / `i-reload`。
