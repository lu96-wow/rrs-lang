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
- 可分配寄存器：`s0/s1/a1–a7`；`t0–t6`/`a0` 是 backend scratch，`s7–s11` 是固定角色；分区表在 `common/registers.rkt`；
- 跨 call / asm clobber 的已分配槽：`i-spill` 前、`i-reload` 后；
- liveness/interval 来自 `machine/`，分配单位是单个 live interval；
- 同一个槽只选一个 home 寄存器；未着色的 interval 留在帧槽（局部 spill），
  不需要整个 live range 落回内存；
- home interval 与 memory interval 的边界插入 `i-spill` / `i-reload`；
  跨块时在源块末尾 spill、目标块开头 reload，混合前驱会先让 home 前驱 spill；
- asm 的 fixed/clobber 不再整函数禁用 home；只在 live 槽命中 clobber 时 spill/reload；
- 参数：backend prologue 从帧槽装入 entry 处仍生效的 home。

结果写入：

```racket
bir-code.regs        : hash slot -> preg
bir-code.instr-homes : hash (eq?) instr -> hash slot -> preg | #f
```

`instr-homes` 表示“该指令处 home 是否生效”；`#f` 表示该 interval 走帧槽。
backend 的 `slot-load` / `slot-store` 按当前指令查 home；`i-spill` / `i-reload`
强制访问帧槽。asm 的 bind 如果在该指令处仍有 home，vasm 会把 vreg 固定到
同一寄存器，从而省略边界 move；memory interval 不 coalesce。

## 当前边界

- `value` 槽、聚合、取址槽不参与 RA；
- 没有 callee-saved 寄存器，跨 call 由 caller spill；
- 同一槽只保留一个 home 寄存器；不同 interval 不会使用不同寄存器；
- asm region 之间不共享 vreg；跨块值走 BIR 槽；
- backend 仍通过 `bir-code-instrs` 兼容展平发射，尚未直接消费 blocks。

阶段 6（`14 §6`）：加入 `lower-scheme`，并让两边共用同一份槽/帧定稿规则。
