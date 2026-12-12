# core/ — 核心语法（BIR）

BIR 是 rt 与未来 scheme 的唯一共同目标（R13）。

| 文件 | 内容 |
|---|---|
| `bir.rkt` | BIR 结构体、`i-src`、`regs` / `instr-homes` / `asm-colors` 查询 |
| `frame.rkt` | slot、frame-layout、builder |
| `bir-cfg.rkt` | BIR block/目标/fallthrough/可达性 |
| `verify.rkt` | BIR 类型/宽度校验 |

`bir-code.regs` 是槽的唯一 home；`instr-homes` 是逐指令注解，
`#f` 表示该指令处槽走帧槽；`asm-colors` 是统一分配写给每个 `i-asm` 的
vreg -> preg 表。`core` 只定义字段与查询，不决定颜色。
