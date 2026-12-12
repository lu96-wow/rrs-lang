# asm-region/ — 内嵌 asm 的局部作用域

一个 `(asm ...)` = 一个 region。vreg/fixed 身份只在 region 内存在，跨 region 的
值必须走 rt 槽。但分配作用域可以统一到所在 BIR 基本块/函数分配图。

| 文件 | 内容 |
|---|---|
| `region-model.rkt` | ar-bind / ar-fixed / ar-region / ar-instr / ar-checked-region / asm-vreg |
| `validate.rkt` | bind、fixed、effects、物理寄存器边界、直线控制流 |
| `prepare.rkt` | validate -> checked（不做 liveness、不分配颜色） |
| `events.rkt` | checked region -> `asm-start` / `asm-sub` / `asm-end` machine events |
| `lower.rkt` | materialize（消费 asm-colors/asm-plans）；`lower-asm-regions` 是 prepare+finish 兼容门面 |

统一路径由 `driver/compile-image` 使用：`prepare.rkt` 只做校验和 checked 数据，
`events.rkt` 把 asm 约束翻译成 machine events，`liveness` 统一分析，
`regalloc` 统一着色并生成 `asm-colors` / `asm-plans`，
`lower.rkt` 最后只做 vreg -> preg、plan -> native、边界 i-spill/i-reload。
未着色的 bind 用源槽作为 spill home；temp 在 frame raw 区新增 8 字节槽，
并按 live range 复用。spill plan 由 regalloc 生成，在每个 raw 指令处从当前
空闲的 slot-home/asm-region/extra scratch 中取 scratch（x31/t6 保留给地址计算），
用 lazy load/dirty store 只在首次读、换出和 live range 结束时搬运。源槽若仍有 register home，
asm 前后插入 `i-spill` / `i-reload`。
