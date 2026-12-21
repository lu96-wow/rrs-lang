# rebuild/rt/compiler

共享编译器实现基础与 rt world backend。scheme 层通过 profile 扩展点使用同一
engine，不向 core 注入语言专用分支。

## 目录

- `common/`：sexp/syntax/scope/module-path/module-spec/module-graph/topo/diagnostic/
  error/compiler-site/phase/protocol-path；
- `macro/`：共享宏前端（scope/hygiene/phase、module-graph、expand-program/
  module-expand、宿主 Racket phase 解释器/transformer、syntax-rules/syntax-case/
  quasiquote、宏协议投影）；详见 `macro/README.md` 与 `design/frontend-layer.md`；
- `flow/`：stage 依赖/产出/数据切片/诊断短路；
- `core/`：中性 backend engine（`profile.rkt` 扩展点 + IR/schema/verify/dce/cfg/
  liveness/weights/interference/allocate/spill/spill-plan/materialize/frame/emit/
  relax/image/linker）、L1 符号连接（`link-contract.rkt`/`world.rkt`）、L3
  image-plan 组合（`image-plan.rkt`）、rt-only boot/init-desc/rt-abi；
- `backend/`：rt world profile（ops/frame ABI/emit handlers/helpers/metadata）与
  `backend/api.rkt` 便捷门面；
- `driver/`：rt-only CLI/driver。

## 设计约束

- `macro/` 只处理 macro/phase 空间与模块图，不读写语言 value/type/label 语义；
- phase 1 代码由宿主 Racket 解释执行，不进入目标代码；
- engine 不出现 `scheme`/boundary/live-map 分支；
- 每个 profile 是显式不可变值，按 op-spec 描述 schema/barrier/point/verify/emit；
- 所有阶段数据可打印、顺序确定、诊断是数据；
- 不依赖 `scheme/**`；scheme 专属元数据/状态逻辑通过显式扩展切面接入；
- 权限边界：`rt/**` 只提供 raw 机制与通用编译能力。
