# asm-region/ — 内嵌 asm 的局部作用域

一个 `(asm ...)` = 一个 region。vreg/fixed 只在 region 内存在，跨 region 的值
必须走 rt 槽。

| 文件 | 内容 |
|---|---|
| `region-model.rkt` | ar-bind / ar-fixed / ar-region / ar-instr / ar-checked-region |
| `validate.rkt` | bind、fixed、effects、物理寄存器边界、直线控制流 |
| `elaborate.rkt` | validate -> region liveness -> region allocate |
| `lower.rkt` | i-asm -> region -> native；coalesce；同步 instr-homes |

liveness 在 `liveness/region-liveness.rkt`，分配在 `regalloc/region-alloc.rkt`。
`out`/`inout` 只有在当前 `i-asm` 处 home 仍生效时才 coalesce 成 `fixed-reg`；
memory interval 保留边界 load/store。region 没有 spill，着不上色即报错。
