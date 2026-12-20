# rebuild/scheme/state/runtime

scheme 状态管理的 runtime 侧实现（rt 源文件 `.rt`，由 rt 前端/后端编译）。
首轮迁入已在 rebuild 路径下通过 rt 编译 + QEMU runtime/GC 用例。

已实现（从 history/runtime/scheme 迁入并适配新 rt 分层）：

- `state-abi.rt` — 状态/对象类型常量、字段偏移/size/flags（126 个零参宏），与
  `../compiler/layout.rkt` 由 layout golden 锁定；
- `context.rt` — `save-rt-context` 固定角色寄存器 → world-context；
- `init.rt` — `scheme-init` 初始化 scheme segment/semispace/context/state；
- `alloc.rt` — `scheme-alloc` / `bump-alloc` raw 分配辅助；
- `segment.rt` — `segment-alloc` / `segment-init` / `segment-copy-prefix`；
- `gc.rt` — semispace GC、对象/栈/全局根/冻结 segment/有界 snapshot 扫描与边界回收；
- `world_init.rt` — `rt-world-init` / `scheme-world-init`（init-desc 初始化）。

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
- 与 `../compiler/layout.rkt` 保持一致；
- 下一阶段 Chez stack reify 只替换 snapshot 后端实现，不污染 control/roots/boundary 契约。
