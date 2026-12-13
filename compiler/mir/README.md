# mir/ — BIR 之后的机器中间表示

设计见 `design/notes/mir.md`；**分配与 spill 的实现**见
`design/notes/regalloc-redesign.md`。MIR 是默认且唯一的 backend；旧
slot-allocation 路径已删除。

| 文件 | 内容 |
|---|---|
| `mir.rkt` | MIR 数据：module/code/block/instr、operand、vreg、location；`mir-code-instrs` / `collect-mir-vregs` |
| `verify.rkt` | 操作数/vreg/label 不变量；`#:final?` 拒绝残留 vreg/fresh |
| `select.rkt` | BIR -> MIR；标量/地址/load/store/branch 已是 native 形状，call/tailcall 为 macro |
| `liveness.rkt` | MIR CFG liveness、live-before/after、逐块 vreg 区间、循环深度 |
| `barrier.rkt` | call / safepoint 前后的 save/restore |
| `allocate.rkt` | 代价模型 + 干涉图 + explain/select（单图、spill 即离图）；最后做帧压缩 |
| `materialize.rkt` | 分配之后：逐段常驻（spill-everywhere）+ 逐次 load/store、常量 remat、fresh 槽按 owner 区间复用 |
| `abi.rkt` | call / tailcall -> 显式 frame setup、参数复制、call-jump |
| `emit.rkt` | final MIR -> native datum + marks |
| `sections.rkt` | MIR -> b-section / code-desc / boot data |

流水线（`driver/compile-image.rkt`）：

```text
select -> verify -> insert-barrier-saves -> expand-abi -> allocate -> emit
```

`allocate` 只做一次：它在固定的活跃性结果上跑 explain/select，spill 的
load/store 由 `materialize` 在分配之后插入。**没有 spill 循环**，`spill.rkt`
已被 `materialize.rkt` 取代。

测试：

- `compiler/tests/mir-test.rkt`（select / liveness / barrier / ABI / asm / finalize）
- `compiler/tests/mir-regalloc-test.rkt`（explain/select、remat、def 复用、确定性）
- `compiler/tests/mir-image-test.rkt`（端到端镜像）
