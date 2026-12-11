# bir/ — 两个 profile 的收敛点

归 `08 §5`、**R13**。BIR 之后不再有 `scheme`/`rt` 之分（**E1**）。

| 文件 | 内容 |
|---|---|
| `common/bir.rkt` | BIR 结构体：显式 `bir-block`、`i-spill` / `i-reload`、`bir-code.regs` |
| `lower-rt.rkt` | rt：flow-core → BIR blocks（不可达块先裁剪，不再回到 core-expr）；参数/局部/临时槽、全局 init、尾调用 |
| `bir-cfg.rkt` | block/目标/fallthrough 校验、successors、可达性/不可达 |
| `verify.rkt` | BIR 类型/宽度校验：slot/global/call/asm 的宽度与类型一致性 |
| `slot-regs.rkt` | **全函数槽寄存器分配**：使用 `machine/` 的 CFG liveness/live interval、图着色（`common/graph.rkt`）、call/asm clobber spill/reload |
| `api.rkt` | `lower-module` / `lower-program` / BIR CFG / `assign-slot-registers` |

## 槽寄存器分配

`slot-regs.rkt` 不是“asm 专用优化”，而是普通的全函数 BIR RA：

- 候选：所有 raw 标量/ptr/lambda-ptr/bool、非取址槽，包括局部、临时、参数；
- 排除：`value` 槽、聚合、被 `get-addr` 取址的槽；
  home 保存该类型的 64 位 canonical 值；内存路径由 backend 类型感知 load/store 扩展/截断；
- 可分配寄存器：`s0/s1/a1–a7/t4/t5`；
- 跨 call / asm clobber 的已分配槽：`i-spill` 前、`i-reload` 后；
- liveness/interval 来自 `machine/`，分配单位是 slot 的 live interval；
- asm 的 fixed/clobber 不再整函数禁用 home；只在 live 槽命中 clobber 时 spill/reload；
- 参数：backend prologue 从帧槽装入 home；
- 着色失败：整个 live range 留在帧槽（spill 到内存）。

结果写入：

```racket
bir-code.regs : hash slot -> preg
```

backend 的 `slot-load` / `slot-store` 优先使用 home；`i-spill` / `i-reload`
强制访问帧槽。asm 的 bind 如果指向有 home 的槽，vasm 会把 vreg 固定到同一
寄存器，从而省略边界 move。

## 当前边界

- `value` 槽、聚合、取址槽不参与 RA；
- 没有 callee-saved 寄存器，跨 call 由 caller spill；
- 着色失败是整个 live range 不分配，不做“部分区间”spill；
- asm region 之间不共享 vreg；跨块值走 BIR 槽；
- backend 仍通过 `bir-code-instrs` 兼容展平发射，尚未直接消费 blocks。

阶段 6（`14 §6`）：加入 `lower-scheme`，并让两边共用同一份槽/帧定稿规则。
