# vasm/ — asm 的独立分析层

归 `0011 §5.6`。`asm` 是静态直线块：没有 label/branch/call。

| 文件 | 内容 |
|---|---|
| `model.rkt` | `vreg` / `vbind` / `vinstr` / `vblock` |
| `validate.rkt` | 禁止控制流、vreg 定值、out/inout 写出、fixed-reg 唯一 |
| `analysis.rkt` | 块内后向 liveness、干涉图、物理 clobber |
| `regalloc.rkt` | 图着色；`fixed-reg` 硬约束；暂不 spill |
| `elaborate.rkt` | `i-asm` raw block → 校验 → 分配 → native 指令 |

寄存器读写的事实来源在 `backend/effects.rkt`：

```racket
(vasm-instr-effects '(add t a b))
;; => reads (a b), writes (t)
```

它把 vasm 表面指令映射到 native 形式，再调用
`riscv-compiler/tools/instruction-effects`。vasm 层本身不直接依赖
`riscv-compiler`。
