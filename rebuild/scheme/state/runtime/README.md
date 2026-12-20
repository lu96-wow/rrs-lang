# rebuild/scheme/state/runtime

scheme 状态管理的 runtime 侧实现（rt 源文件 `.rt`，由 rt 前端/后端编译）。
首轮迁入已在 rebuild 路径下通过 rt 编译 + QEMU runtime/GC 用例。

已实现（从 history/runtime/scheme 迁入并适配新 rt 分层）：

- `state-abi.rt` — 由 `../compiler/layout.rkt` 生成的 rt ABI 模块
  （`scheme.state.abi`，144 个零参宏：world-context/init-desc/boundary-state/
  runtime-state/segment/snapshot/GC metadata/control 对象布局），不要手改；
  生成器/ golden 测试锁定其与 `scheme/runtime/value-abi.rt`（67 个宏）及
  `rt/compiler/core/rt-abi.rkt` 的关系；
- `context.rt` — `save-rt-context` 固定角色寄存器 → world-context（raw helper）；
- `init.rt` — scheme 初始化：`scheme-init-from-desc` 为真实 boot 权威实现
  （A/B 双 stack block + semispace + snapshot arena + context/runtime-state），
  `scheme-init` 为 standalone runtime 测试使用的显式指针单 stack 入口；
  both zero `world-context.wc-boundary-state`；
- `alloc.rt` — `scheme-alloc` / `bump-alloc` raw 分配辅助；
- `segment.rt` — `segment-alloc` / `segment-init` / `segment-copy-prefix`；
- `gc.rt` — semispace GC、对象/栈/全局根/冻结 segment/有界 snapshot 扫描与边界回收；
- `world_init.rt` — `rt-world-init`，以及委托给 `scheme-init-from-desc` 的
  `scheme-world-init`（init-desc 入口）。

运行时模块清单统一由 `scheme/compiler/runtime-sources.rkt` 维护，真实 scheme
driver 与 `scheme/state/tests` 共用同一列表（`runtime-module-manifest-test.rkt`
防止 .rt 文件漏登记）。当前 `context.rt` / `alloc.rt` / `segment.rt` 已编入真实
rt world 并作为 raw runtime helper 导出/测试；compiler-generated boundary /
snapshot / allocation 路径仍直接发射 leaf 操作或使用 `objects.rt`，这些 helper
的 hot-path 接入属于后续迁移。

仍待拆分/迁移：

- `control.rt` — prompt/winder/mark/continuation/escape/composable 状态转移 helper
  （当前控制策略仍主要在 `../compiler/control-lower.rkt`）；
- `snapshot.rt` — snapshot capture/resume/abort leaf helper（当前仍在
  `../compiler/snapshot-lower.rkt` 以 leaf asm 发射）；
- `roots.rt` — global roots/module init/`__scheme-start` 状态登记；
- `boundary.rt` — per-call boundary-state 状态保存/恢复 helper（当前在
  `../compiler/boundary-state.rkt`）。

规则：

- 用 rt 源语言实现，不靠编译器生成大段状态 asm；
- 遵守 leaf/may-gc? 与 home-slot GC-safe 协议；
- 与 `../compiler/layout.rkt` 保持一致（`state-abi.rt` 由它生成，字段偏移使用 ABI 宏）；
- 下一阶段 Chez stack reify 只替换 snapshot 后端实现，不污染 control/roots/boundary 契约。
