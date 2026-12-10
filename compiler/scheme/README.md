# scheme/ — scheme profile 的 core-expr

归 `01 §9`、`02 §2.2`、`08 §6`。

现在：`parse.rkt`（syntax → core-expr，scope 消失）、`static.rkt`（静态展开与折叠）。
`parse` 用 `map-core-expr` 统一子节点重建，用 `core-facts` 一次遍历收集 captured/mutated/global；`static` 用 hash set 做 fixed-point 集合检查。
待建：`slot.rkt`（`02 §2.2` 的槽分类）、`lower.rkt`（→ BIR，与 `rt/` 共用 `bir/` 与 `backend/`）。
