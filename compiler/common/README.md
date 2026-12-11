# common/ — 跨阶段纯数据

归 `02`/`12`/`08 §5`。**不依赖任何其他层**（`14 §1 P4`）。

| 文件 | 内容 |
|---|---|
| `syntax.rkt` | syntax / srcloc / props（`01 §2`） |
| `scope.rkt` | 降序 scope set、`phase × space` 绑定表、最大子集 resolve（`01 §3`） |
| `module-symbol.rkt` | label-chain、type struct、module-symbol（`12 §3`） |
| `key.rkt` | 局部绑定 key、IntVar（`08 §3.1`） |
| `type.rkt` | 前端类型：内置类型、struct/array 构造、谓词、类型环境（`07 §2`） |
| `check-type.rkt` | 类型检查 core：`type->check-core`、core 谓词与相等（`0022`） |
| `frame.rkt` | 槽、帧布局、`layout` 字段（`03 §1`、`08 §4`）；`slot-map` 只放 keyed 槽，`slots` 放全部槽 |
| `bir.rkt` | BIR 结构体、显式 blocks、`i-spill`/`i-reload`、`bir-code.regs`（`08 §5`） |
| `module-form.rkt` | `(module path lang body …)` 的 datum 访问（`12 §2`） |
| `hash.rkt` | hash/set 小工具（union/minus/keep/set->hash）；CFG 与 liveness 共用 |
| `graph.rkt` | 通用无向图、可达性、度序、贪心着色；BIR/vasm 分配器共用 |
| `registers.rkt` | 物理寄存器分区：槽 home / asm-region / emitter scratch / 固定角色；测试检查不相交约束 |

阶段 2 已完成：`rt/model.rkt` 只剩 core-expr，`backend/` 只依赖 `common/` + `bir/`。
