# bir/ — 两个 profile 的收敛点

归 `08 §5`、**R13**。BIR 之后不再有 `scheme`/`rt` 之分（**E1**）。

现在：BIR 结构体在 `common/bir.rkt`；`lower-rt.rkt` 是 rt 的 core-expr → BIR
（含槽/帧定稿），`api.rkt` 暴露 `lower-module`。
阶段 6（`14 §6`）：加入 `lower-scheme`，并让两边共用同一份槽/帧定稿规则。
