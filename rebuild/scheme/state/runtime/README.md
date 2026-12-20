# rebuild/scheme/state/runtime

scheme 状态管理的 runtime 侧实现（rt 源文件 `.rt`，由 rt 前端/后端编译）。
已迁入 rebuild 路径并通过 rt 编译 + QEMU runtime/GC/stress/continuation 用例。

已实现（从 history/runtime/scheme 迁入并适配新 rt 分层）：

- `state-abi.rt` — 由 `../compiler/layout.rkt` 生成的 rt ABI 模块
  （`scheme.state.abi`，144 个零参宏：world-context/init-desc/boundary-state/
  runtime-state/segment/snapshot/GC metadata/control 对象布局），不要手改；
  生成器/ golden 测试锁定其与 `scheme/runtime/value-abi.rt`（67 个宏）及
  `rt/compiler/core/rt-abi.rkt` 的关系；
- `roots.rt` — global roots 表扫描 `roots-scan` 与值转发 `gc-relocate`（GC
  扫描共享 raw helper）；
- `boundary.rt` — `boundary-publish-stack` / `boundary-publish-heap`：栈搬移与
  semispace 翻转后同步 per-process ctx 与活动 boundary-state 字段；
- `control.rt` — prompt 链 tag/tag+off 查找与 winder 链深度（leaf raw helper）；
- `snapshot.rt` — `snapshot-capture`（free-list/arena 分配 + 切片复制）、
  `restore-continuation`、`abort-to-prompt`（栈/控制全局恢复与 resume 目标/值发布）；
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
防止 .rt 文件漏登记）。compiler lowering 通过
`../compiler/runtime-helpers.rkt` 的 manifest/emitter 调用 control/snapshot
helper，driver 与 `runtime-abi-manifest-test.rkt` 对照真实 rt exports 校验；
GC 内部扫描复用 roots/boundary helper。`scheme/state/compiler/snapshot-lower.rkt`
仅保留 `state-get` / `resume-point` / `resume-jump` 三个登记 leaf op。

仍保留的后续收敛项（不属于 runtime 文件拆分）：

- module init/`__scheme-start` 编排已在 `../compiler/roots-lower.rkt` 落地；
- scheme fast alloc 仍保留 inline bump 路径；context/alloc/segment raw helper
  的 hot-path 接入可在后续性能阶段继续收敛。

规则：

- 用 rt 源语言实现，不靠编译器生成大段状态 asm；
- 遵守 leaf/may-gc? 与 home-slot GC-safe 协议；
- 与 `../compiler/layout.rkt` 保持一致（`state-abi.rt` 由它生成，字段偏移使用 ABI 宏）；
- 下一阶段 Chez stack reify 只替换 snapshot 后端实现，不污染 control/roots/boundary 契约。
