# rebuild/scheme/state

scheme 复杂语言状态管理的独立入口。

- 设计：`../../design/scheme-state.md`
- 编译器侧：`compiler/`（布局/元数据/控制与快照 lowering/边界状态/root 与 init 编排）
- runtime 侧：`runtime/`（rt 源文件 `.rt`：control/snapshot/gc/roots/init/boundary）
- 专项测试：`tests/`；局部入口：
  `cd rebuild && racket tests/run.rkt --for scheme/state/compiler/layout.rkt`

## 组成

- compiler：`layout/layout-table/layout-runtime/meta/lowering-state/
  runtime-helpers/control-lower/snapshot-lower/gc-meta/gc-abi/boundary-state/
  roots-lower/world-init/api`；
- runtime：`state-abi/context/init/alloc/segment/roots/boundary/control/snapshot/
  gc/world_init`；
- control/continuation lowering、boundary emitter 与最小 snapshot leaf op 位于本目录，
  不反向依赖 `scheme/compiler/`（`scheme/tests/architecture/layer-test.rkt` 检查）；
- runtime 策略由 rt 源模块实现，经 rt 编译与 QEMU runtime/GC/stress/
  continuation 测试，并由 helper ABI manifest 对照实际 exports 校验。

## 所有权

- continuation/prompt/winder/mark/compose-targets 状态与转移校验；
- snapshot arena/free-list/owner/live-mark/sweep 与 capture/resume/abort 状态；
- scheme GC 根/栈/快照扫描编排、global roots/module init 状态；
- per-call boundary-state、world-context/runtime-state 中 scheme 状态字段；
- 状态布局常量、flags、GC 扫描窗口与元数据生成。

## 非本目录内容

- 普通表达式 lowering；
- 一般对象/数字/hash 库操作；
- rt 低层 raw runtime 与共享 backend。

snapshot 后端通过 `compiler/snapshot-lower.rkt` 与 `runtime/snapshot.rt` 隔离，
替换后端不改变上层 prompt/winder/mark/continuation 语义。
