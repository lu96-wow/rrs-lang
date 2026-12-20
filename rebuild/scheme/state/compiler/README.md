# rebuild/scheme/state/compiler

scheme 状态管理的编译器侧实现（Racket 模块；当前已实现 `layout.rkt`，其余 planned）。

文件：

- `layout.rkt` — 已实现：对象/状态对象/快照/边界状态/世界上下文/init-desc/
  runtime-state/GC 元数据布局常量与 flags；全部 literal 数值常量进入
  `state-layout-constants`，由 `state/tests/layout-golden-test.rkt` 锁定登记完整性
  与 runtime `state-abi.rt` 一致性；
- `gc-abi.rkt` — 已实现：scheme 内部 GC slow path `(scheme.gc gc-collect-boundary)`
  的显式 state-param/raw frame ABI 常量；
- `control-lower.rkt` — prompt/abort/dynamic-wind/with-continuation-mark/continuation
  原语 lowering；
- `snapshot-lower.rkt` — capture/resume/abort/composable dispatch 校验与调用生成；
- `roots-lower.rkt` — control globals、global roots、module init/`__scheme-start` 状态；
- `gc-meta.rkt` — 已实现：profile-aware slot liveness、live-map/code-desc、
  value/ptr 槽过滤；
- `boundary-state.rkt` — per-call boundary-state 布局与保存/恢复 lowering；
- `api.rkt` — 对 scheme/compiler 的公开接口。

规则：

- 只生成可打印描述/元数据/core IR/rt 调用，不生成复杂状态机 inline asm；
- 布局常量必须与 `../runtime/state-abi.rt` 通过 golden 测试一致；
- 状态与应用语义以 `../../../design/scheme-state.md` 为准。
