# rebuild/rt/compiler

共享编译器实现基础（干净 rt 首片已落地；scheme 代码在 `rebuild/scheme/` 通过
profile 扩展点使用共享 engine）。

实际子目录：

- `common/`：sexp/syntax/scope/module-path/module-spec/module-graph/topo/diagnostic/
  error/compiler-site/phase/protocol-path；
- `macro/`：宏前端（model/binding/interface/graph/expand-program/phase-store/
  syntax-rules/syntax-case/quasiquote）；
- `flow/`：stage 依赖/产出/数据切片/诊断短路；
- `core/`：中性 backend engine（`profile.rkt` 扩展点 + IR/schema/verify/dce/cfg/
  liveness/weights/interference/allocate/spill/spill-plan/materialize/frame/emit/
  relax/image/linker）、L1 符号连接层（`link-contract.rkt`/`world.rkt`、raw
  exports/imports/ABI）、L3 image-plan 组合（`image-plan.rkt`），以及 rt-only
  boot/init-desc/rt-abi；
- `backend/`：rt world profile（rt ops/frame ABI/emit handlers/helpers/metadata）
  与 `backend/api.rkt` 便捷门面；
- `driver/`：rt-only CLI/driver。

扩展点约束：

- engine 不出现 `scheme`/boundary/live-map 分支；
- 每个 profile 是显式不可变值，按 op-spec 描述 schema/barrier/point/verify/emit；
- 所有阶段数据可打印、顺序确定、诊断是数据。

约束：

- 不依赖 `scheme/**`；
- scheme 专属元数据/状态逻辑不写进 core，只保留通用机制与显式扩展切面；
- 阶段数据可打印、顺序确定、诊断是数据。
