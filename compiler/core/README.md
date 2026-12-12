# core/ — 核心语法（BIR）

BIR 是 rt 与未来 scheme 的唯一共同目标（R13）。

| 文件 | 内容 |
|---|---|
| `bir.rkt` | BIR 结构体、`i-src`；不含寄存器分配字段 |
| `frame.rkt` | slot、frame-layout、builder |
| `bir-cfg.rkt` | BIR block/目标/fallthrough/可达性 |
| `verify.rkt` | BIR 类型/宽度校验 |

BIR 只描述代码形状。寄存器分配、spill、最终位置都在 MIR 层完成，
不在 core 中保存旁路分配状态。
