# mir/ — BIR 之后的机器中间表示

设计见 `design/notes/mir.md`。MIR 是默认且唯一的 backend；旧 slot-allocation 路径已删除。

| 文件 | 内容 |
|---|---|
| `mir.rkt` | MIR 数据：module/code/block/instr、operand、vreg、location |
| `verify.rkt` | 操作数/vreg/label 不变量；`#:final?` 拒绝残留 vreg/fresh |
| `select.rkt` | BIR -> MIR；标量/地址/load/store/branch 已是 native 形状，call/tailcall 为 macro |
| `liveness.rkt` | MIR CFG liveness、live-before/after、vreg live ranges |
| `barrier.rkt` | call / safepoint 前后的 save/restore |
| `spill.rkt` | spill set -> 显式 load/store；asm spilled bind 映射到 temp |
| `allocate.rkt` | barrier 后的 spill 循环 + 图着色 + fresh 槽 + finalize |
| `abi.rkt` | call / tailcall -> 显式 frame setup、参数复制、call-jump |
| `emit.rkt` | final MIR -> native datum + marks |
| `sections.rkt` | MIR -> b-section / code-desc / boot data |

测试：

- `compiler/tests/mir-test.rkt`
- `compiler/tests/mir-image-test.rkt`
