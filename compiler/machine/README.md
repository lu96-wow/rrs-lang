# machine/ — BIR 之上的机器视图

这一层把 BIR 块/指令映射到确定性的扁平位置（SlotIndex），并在 CFG 上计算
liveness 和 live interval。

它不改变 BIR，也不直接发射代码。

## 数据

```racket
(minstr pos block datum kind uses defs clobbers src)
(mblock label start end instrs succs)
(mfunc code blocks positions)
(mliveness live-in live-out live-before live-after)
(live-interval slot ranges)
```

- `pos`：扁平指令位置，等价于 LLVM 的 SlotIndex；
- `kind`：`'bir` / `'term` / `'asm`；
- `positions`：`pos -> minstr`；
- `live-before[pos]` / `live-after[pos]`：该位置前后的 live slot 集合；
- `ranges`：该 slot 的 live 区间，`(cons start end)` inclusive，可有多段；只有布局上相邻、且 CFG 上有边的 block 才合并，否则按 block 边界切开。
- block use 是 upward-exposed：块内先 `def` 后 `use` 的槽不进入 `live-in`。

## 流程

```text
BIR code
  -> linearize-code      确定 block/指令顺序，分配 pos，计算 use/def/clobber
  -> machine-liveness    CFG 定点，得到 live-in/out 与逐指令 live 集
  -> live-intervals      按 pos 合并连续活跃段
  -> interference-from-intervals（通用工具；slot-regs 按单 range 建图）
```

`bir/slot-regs.rkt` 已经使用这一层：

- 用 `machine-liveness` 的 live-in/out 做 call/asm clobber spill；
- 用 `live-intervals` 把每个槽拆成独立 range，再按 range 建干涉图；
- 图着色和局部 interval spill/reload 在 `slot-regs` 里完成。

## 文件

| 文件 | 内容 |
|---|---|
| `model.rkt` | `minstr` / `mblock` / `mfunc` / `mliveness` / `live-interval` |
| `linearize.rkt` | BIR -> machine；use/def/clobber；CFG successors |
| `liveness.rkt` | CFG liveness、live interval、interval 干涉图 |
| `api.rkt` | 层门面 |

## 边界

- `i-asm` 在 machine 视图里是一个位置；asm 内部由 `asm-region` 处理。
- `machine` 只提供位置/liveness/interval，不负责编码。
- 最终 byte offset 由 backend 的 `code-offset-map` 提供：
  `(code, bir-instr) -> code-position(address, section-offset, image-offset, src)`。
- `code-positions` / `asm-listing` 提供 s-expression 形式的位置和 native 行列表。
- asm 表达式和块内 raw 指令都有 source：`i-asm.src` 用于 `code-position.src`，`asm-instr.src` 用于 native listing 的逐行来源。

## 测试

```sh
racket compiler/tests/machine-test.rkt
racket compiler/tests/run.rkt
```
