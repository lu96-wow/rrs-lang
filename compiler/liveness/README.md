# liveness/ — 活跃性分析

| 文件 | 内容 |
|---|---|
| `machine-view.rkt` | minstr / mevent / mblock / mfunc / mliveness / live-interval |
| `linearize.rkt` | BIR + 额外 machine events -> machine view；use/def/clobber |
| `cfg.rkt` | CFG 定点 liveness、逐指令 live 集、live interval |

`liveness` 只产出 live 集/interval/干涉关系，不选颜色、不做 spill。
block use 必须是 upward-exposed use；interval 只跨布局相邻且 CFG 有边的块合并。

统一分配时，`linearize-code #:extra-events` 接收 asm-region/events 产出的
`asm-start` / `asm-sub` / `asm-end` machine events。asm vreg 因此进入同一个
函数级 CFG liveness。liveness 不依赖 asm 语法模型。
