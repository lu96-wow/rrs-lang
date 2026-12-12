# asm-region/ — 内嵌 asm 的局部作用域

一个 `(asm ...)` = 一个 region。vreg/fixed 身份只在 region 内存在，跨 region 的
值必须走 rt 槽。

| 文件 | 内容 |
|---|---|
| `region-model.rkt` | ar-bind / ar-fixed / ar-region / ar-instr / ar-checked-region / asm-vreg |
| `validate.rkt` | bind、fixed、effects、物理寄存器边界、直线控制流 |
| `prepare.rkt` | validate -> checked（不做 liveness、不分配颜色） |

`mir/select` 消费 checked region，把每条 raw 指令降成 MIR `asm` op，
把 bind/fixed 转成 MIR vreg；分配与 spill 都在 MIR 完成。
