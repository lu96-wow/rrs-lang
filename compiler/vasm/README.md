# vasm/ — asm 的独立分析层

归 `0011 §5.6`。`asm` 是静态直线块：没有 label/branch/call。

| 文件 | 内容 |
|---|---|
| `model.rkt` | `vreg` / `vbind` / `vinstr` / `vblock`；`vblock.fixed` 显式保存 vreg → preg |
| `validate.rkt` | 禁止控制流、vreg 定值、out/inout 写出、fixed-reg 唯一；`fixed-reg` 不进入真实指令表 |
| `analysis.rkt` | 块内后向 liveness；干涉图直接用 `common/graph.rkt` 的 `graph`；`merge-liveness` 合并函数级状态 |
| `regalloc.rkt` | 函数级图着色（`common/graph.rkt`）；`fixed-reg` 硬约束；暂不 spill |
| `elaborate.rkt` | `i-asm` raw block → 校验 → 函数级分配 → native 指令；用 `asm-entry` 显式携带 raw/vblock 状态 |

寄存器读写的事实来源在 `backend/effects.rkt`：

```racket
(vasm-instr-effects '(add t a b))
;; => reads (a b), writes (t)
```

它把 vasm 表面指令映射到 native 形式，再调用
`riscv-compiler/tools/instruction-effects`。vasm 层本身不直接依赖
`riscv-compiler`。

当前 vreg 身份是函数级的：同一个 vreg 名出现在多个 asm 块里，使用同一个物理寄存器；
干涉图、物理 clobber、`fixed-reg` 约束在函数级合并。asm 自动分配集合避开了
`bir/slot-regs.rkt` 使用的 BIR home 寄存器；asm bind 指向有 home 的槽时，
vasm 把 vreg 固定到该 home。vasm 自身仍不 spill，寄存器不足直接报错。

`fixed-reg` 是编译期约束，不是真实指令：`vblock.instrs` 只含可发射指令，
`vblock.fixed` 保存 `vreg -> preg`，`analysis` 直接读取它，不再扫伪指令。
干涉图以 `common/graph.rkt` 的 `graph` 形式保存在 `liveness` 中，
不再在 hash 与 graph 之间往返。

`temp` 可以在同一个 BIR 基本块内的多个 asm 块之间携带值：这类 temp 只分配到
`cross-asm-registers`（`s2`–`s6`），普通 vreg 不使用这些寄存器；该基本块内不能有
`call`/`tailcall`。跨 BIR 块的 temp 仍明确报错。

## elaborate 状态

`elaborate-code` 的状态按阶段显式分开：

```text
coalesce-asm-regs
  -> collect-asm-entries   asm-entry(block, raw, #f)
  -> check-temp-scope!     cross temp 名集合
  -> validate-entries      asm-entry(block, raw, vblock)
  -> merge-vregs / liveness / allocate
  -> elaborate-block       raw i-asm -> (preg mode slot type) + native 指令
```

`asm-entry` 是唯一的位置状态载体；不再用 `(block-label i-asm vblock)` 位置列表。
`elaborate-instr` 用 `entry-by-raw`（`hasheq`）按 raw `i-asm` 身份查 entry，
不再线性扫描。
