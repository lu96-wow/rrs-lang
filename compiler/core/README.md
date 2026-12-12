# core/ — 核心语法（BIR）

BIR 是 rt 与未来 scheme 的唯一共同目标（R13）。

| 文件 | 内容 |
|---|---|
| `bir.rkt` | BIR 结构体、`i-src`；**不含寄存器分配字段** |
| `machine.rkt` | `slot-allocation` / `machine-code` / `machine-module` / slot home 查询 |
| `frame.rkt` | slot、frame-layout、builder |
| `bir-cfg.rkt` | BIR block/目标/fallthrough/可达性 |
| `verify.rkt` | BIR 类型/宽度校验 |

BIR 只描述代码形状；寄存器分配结果在 `machine.rkt`：
`slot-allocation.regs` 是槽的 home，`slot-allocation.instr-homes` 是逐指令注解，
缺失条目回退到 `regs`。asm 的 colors/plans 属于 `asm-region`，不进入 core。
`core` 只定义数据结构与查询，不决定颜色。
