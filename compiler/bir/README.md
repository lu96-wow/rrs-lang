# bir/ — 两个 profile 的收敛点

归 `08 §5`、**R13**。BIR 之后不再有 `scheme`/`rt` 之分（**E1**）。

现在：BIR 结构体在 `common/bir.rkt`（显式 `bir-block`）；`lower-rt.rkt` 消费
flow-core 并产出 BIR blocks（含槽/帧定稿）；`bir-cfg.rkt` 做结构校验、可达性与
不可达块；`api.rkt` 暴露 `lower-module` 与 BIR CFG API。
阶段 6（`14 §6`）：加入 `lower-scheme`，并让两边共用同一份槽/帧定稿规则。
