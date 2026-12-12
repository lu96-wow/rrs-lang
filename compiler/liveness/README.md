# liveness/ — 活跃性分析

| 文件 | 内容 |
|---|---|
| `machine-view.rkt` | minstr / mblock / mfunc / mliveness / live-interval |
| `linearize.rkt` | BIR -> machine view；use/def/clobber；可选展开 asm 内部指令 |
| `cfg.rkt` | CFG 定点 liveness、逐指令 live 集、live interval |
| `region-liveness.rkt` | asm region 直线 liveness、干涉图、forbidden |

`liveness` 只产出 live 集/interval/干涉关系，不选颜色、不做 spill。
block use 必须是 upward-exposed use；interval 只跨布局相邻且 CFG 有边的块合并。

统一分配时，`linearize-code #:asm-checked` 会把每个 `i-asm` 展开成
`asm` 主事件 + 若干 `asm-sub` 事件 + 末尾 `asm-end` 事件。asm vreg 因此进入
同一个函数级 CFG liveness；`region-liveness` 仍提供 fixed/forbidden/end-live
约束。
