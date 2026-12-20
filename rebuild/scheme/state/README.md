# rebuild/scheme/state

**scheme 复杂语言状态管理独立入口。**

- 设计：`../../design/scheme-state.md`
- 编译器侧实现：`compiler/`（状态布局/元数据/控制与快照 lowering/边界状态）
- runtime 侧实现：`runtime/`（rt 源文件 `.rt`：control/snapshot/gc/roots/init/boundary）
- 专项测试：`tests/`（局部入口：`cd rebuild && racket tests/run.rkt --for scheme/state/compiler/layout.rkt`；旧的目录级 runner 仍可用）

当前已实现：`compiler/{layout,meta,lowering-state,runtime-helpers,control-lower,
snapshot-lower,gc-meta,gc-abi,boundary-state,roots-lower,world-init,api}.rkt` 与
`runtime/{state-abi,context,init,alloc,segment,roots,boundary,control,snapshot,gc,
world_init}.rt`；control/continuation lowering、boundary emitter 与最小 snapshot
leaf op 均已从 `scheme/compiler/` 拆出且无反向依赖
（`scheme/tests/architecture/layer-test.rkt` 回归检查）；runtime 策略已迁入
`.rt` 并通过 rt 编译 + QEMU runtime/GC/stress/continuation + helper ABI manifest
校验。module init/`__scheme-start` 编排已迁入 `compiler/roots-lower.rkt`；语法与
boundary L2 manifest 一致性用例已迁移到 `../tests/syntax/` 与 `../../rt/tests/syntax/`。

本目录拥有：

- continuation/prompt/winder/mark/compose-targets 状态与转移校验；
- snapshot arena/free-list/owner/live-mark/sweep 与 capture/resume/abort 状态；
- scheme GC 根/栈/快照扫描编排、global roots/module init 状态；
- per-call boundary-state、world-context/runtime-state 中 scheme 状态字段；
- 状态布局常量、flags、GC 扫描窗口与元数据生成。

不拥有：

- 一般表达式 lowering；
- 普通对象/数字/hash 库操作；
- rt 低层 raw runtime/共享 backend。

后续 Chez 风格 stack reify/整栈 continuation 只需替换 `compiler/snapshot-lower.*` 与
`runtime/snapshot.*` 后端，不改变上层 prompt/winder/mark/continuation 语义。
