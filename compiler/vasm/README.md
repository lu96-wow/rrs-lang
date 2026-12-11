# vasm/ — asm 的接入层

`asm` 是静态直线块：没有 label/branch/call。

当前 pipeline 已经把每个 `i-asm` 交给 `compiler/asm-region/` 做局部校验和分配：

```text
i-asm
  -> i-asm->region
  -> asm-region validate
  -> region-local liveness
  -> region-local graph coloring
  -> rewrite vreg -> preg
  -> native 指令（每条继承 raw 指令的 src）
```

关键语义：

- 一个 `(asm ...)` = 一个 region；
- vreg 只在当前 region 内存在；
- `fixed-reg` 只约束当前 region，默认 live 到 region 末尾；
- 不同 region 不共享 vreg/temp/fixed；
- 跨 region 的值必须走 rt 槽 / `let`；
- 指令操作数只能写 vreg，物理寄存器只出现在 `fixed` 声明里；
- `x0`/`zero` 作为常量零例外；
- 没有 spill：region 内着不上色就报错；
- asm 块内逐条 raw 指令的 `src` 保留到 native listing（`0026`）。

## 文件

| 文件 | 内容 |
|---|---|
| `elaborate.rkt` | 唯一入口：对每个 `i-asm` 调 `asm-region`，并接回 BIR |
| `api.rkt` | 层门面 |

旧函数级 `model` / `validate` / `analysis` / `regalloc` 已删除；函数级 vreg 路径不再存在。

## coalesce

`out`/`inout` 绑定到有 home 的 BIR 槽时，`elaborate.rkt` 会在该 region 内生成：

```scheme
(fixed-reg vreg home)
```

这样边界 load/store 可以省略。`fixed-reg` 只对当前 region 生效。

## effects / 物理寄存器

`asm-region` 仍通过 backend 注入：

```racket
#:effects vasm-instr-effects
#:physical-register? vasm-physical-register?
#:normalize-preg normalize-physical-register
```

effects 标签：

```text
:memory-read | :memory-write | :memory | :trap
:csr-read    | :csr-write    | :csr
```

`:memory` 覆盖读+写，`:csr` 覆盖读+写。AMO 要求 `:memory`，LR 要求 `:memory-read`，
SC 要求 `:memory-write`；`fence`/`fence.i` 要求 `:memory`；`ecall`/`ebreak` 要求
`:trap`；CSR 指令要求 `:csr` 或对应方向。

## 测试

```sh
racket compiler/asm-region/tests.rkt
racket compiler/tests/run.rkt
```
