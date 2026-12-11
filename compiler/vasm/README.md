# vasm/ — asm 的独立分析层

归 `0011 §5.6`。`asm` 是静态直线块：没有 label/branch/call。

| 文件 | 内容 |
|---|---|
| `model.rkt` | `vreg` / `vbind` / `vinstr` / `vblock`；`vblock.fixed` 显式保存 vreg → preg |
| `validate.rkt` | 禁止控制流、effects 与实际指令比对、vreg 定值、out/inout 写出、fixed-reg 唯一/GPR 约束；`fixed-reg` 不进入真实指令表 |
| `analysis.rkt` | 块内后向 liveness；干涉图直接用 `common/graph.rkt` 的 `graph`；`merge-liveness` 合并函数级状态 |
| `regalloc.rkt` | 函数级图着色（`common/graph.rkt`）；`fixed-reg` 硬约束；暂不 spill |
| `elaborate.rkt` | `i-asm` raw block → 校验 → 函数级分配 → native 指令；用 `asm-entry` 显式携带 raw/vblock 状态 |

寄存器读写的事实来源在 `backend/effects.rkt`：

```racket
(vasm-instr-effects '(add t a b))
;; => reads (a b), writes (t), required-effects ()

(vasm-instr-effects '(amoadd.d.aqrl a b a))
;; => reads (b a), writes (a), required-effects (:memory-read :memory-write)
```

它把 vasm 表面指令映射到 native 形式，再调用
`riscv-compiler/tools/instruction-effects`；第三个返回值由 `validate.rkt`
与 `(effects ...)` 声明比对。内存/CSR/trap 标签由 `backend/effects.rkt`
按助记符和 CSR 读写集分类。vasm 层本身不直接依赖 `riscv-compiler`。

`effects` 标签：

```text
:memory-read | :memory-write | :memory | :trap
:csr-read    | :csr-write    | :csr
```

`:memory` 覆盖读+写，`:csr` 覆盖读+写。AMO 要求 `:memory`，LR 要求 `:memory-read`，
SC 要求 `:memory-write`；`fence`/`fence.i` 要求 `:memory`；`ecall`/`ebreak` 要求
`:trap`；CSR 指令要求 `:csr` 或对应方向。

当前 vreg 身份是函数级的：同一个 vreg 名出现在多个 asm 块里，使用同一个物理寄存器；
干涉图、物理 clobber、`fixed-reg` 约束在函数级合并。asm 自动分配集合避开了
`bir/slot-regs.rkt` 使用的 BIR home 寄存器；asm bind 指向有 home 的槽时，
vasm 把 vreg 固定到该 home。vasm 自身仍不 spill，寄存器不足直接报错。

`fixed-reg` 是编译期约束，不是真实指令：`vblock.instrs` 只含可发射指令，
`vblock.fixed` 保存 `vreg -> preg`，`analysis` 直接读取它，不再扫伪指令。
当前只接受 GPR；`x0`/`ra`/`sp` 不能钉住。压缩/普通分支、跳转、调用、返回和
特权返回都在 `validate.rkt` 的禁止表里。

asm 指令操作数只允许 vreg。物理寄存器只能出现在 `fixed-reg` 第二个参数；
vreg 名也不得与物理寄存器同名。否则 `validate` 报错。这样 vasm 的 vreg 身份、
效果分析和最终发射使用同一套寄存器身份，不会出现“指令里写 `t1`，效果分析却看到
`x6`”的不一致。`x0`/`zero` 作为常量零例外。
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
