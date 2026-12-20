# rebuild/scheme/state/compiler

scheme 状态管理的编译器侧实现（Racket 模块；无 `scheme/compiler` 反向依赖）。

文件：

- `layout.rkt` — 已实现：对象/状态对象/快照/边界状态/世界上下文/init-desc/
  runtime-state/GC 元数据布局常量的 Racket 侧单一来源；用声明的 scalar/block
  表同时派生 define、offset alist/lookup 与 `state-layout-constants`，共享
  world-context/init-desc 槽从 `rt/compiler/core/rt-abi.rkt` 派生；
- `layout-table.rkt` — 已实现：`define-layout-scalars` / `define-layout-block`
  声明表宏（生成 define/alist/lookup/registry）；
- `layout-runtime.rkt` — 已实现：从布局表确定性生成
  rt 侧 `scheme/runtime/value-abi.rt` 与 `state/runtime/state-abi.rt`；golden
  测试逐字校验生成文件未漂移；
- `meta.rkt` — 已实现：scheme core metadata 形状与 code-desc/live-map/point/label
  派生（`scheme/compiler/meta.rkt` 为 facade）；
- `lowering-state.rkt` — 已实现：lstate/slot/vreg/block/emit/control-global 标签与
  typed lowering helpers（`scheme/compiler/lower/state.rkt` 为 facade + 语言级 loc 帮助）；
- `gc-abi.rkt` — 已实现：scheme 内部 GC slow path `(scheme.gc gc-collect-boundary)`
  的显式 state-param/raw frame ABI 常量；
- `runtime-helpers.rkt` — 已实现：state runtime helper 的 L2 形状 manifest
  （control/snapshot 6 项）与 leaf boundary-call emitter；driver 对照 rt exports
  校验；
- `control-lower.rkt` — 已实现：prompt/abort/dynamic-wind/with-continuation-mark/
  continuation 原语状态机 lowering；prompt 查找、winder 深度、snapshot
  capture/restore/abort 通过 `runtime-helpers.rkt` 调用 rt helper；
- `snapshot-lower.rkt` — 已实现：仅保留 `state-get` / `resume-point` /
  `resume-jump` 三个登记 leaf machine op emitter；
- `gc-meta.rkt` — 已实现：profile-aware slot liveness、live-map/code-desc、
  value/ptr 槽过滤；
- `boundary-state.rkt` — 已实现：per-call boundary-state call emitter（槽位于 scheme
  caller frame；L2 显式 state-param 传 per-process ctx；入口同步发布
  `ctx.wc-scheme-*` 稳定镜像，返回从该镜像恢复，活动槽地址仍存
  `world-context.wc-boundary-state` 并由 GC 搬栈更新）；
- `world-init.rkt` — 已实现：scheme world boot stub、dual-world `__init` asm、
  init-desc、world-context 与 boot-owned memory sections；
- `api.rkt` — 已实现：对 scheme/compiler 的公开门面；
- `roots-lower.rkt` — 已实现：control global cells、symbol intern table 常量、
  `scheme-global-roots` 元数据，以及 module `#%module-init` / `__scheme-start`
  编排（compiler 通过回调注入 constant/global-init lowering 与 intern-table
  vector-init 调用）。runtime 侧策略拆分已完成（`../runtime/README.md`）。

规则：

- 只生成可打印描述/元数据/core IR/rt 调用，不生成复杂状态机 inline asm；
- 布局常量是唯一来源；`value-abi.rt` / `state-abi.rt` 由 `layout-runtime.rkt`
  生成并通过 golden 测试与 rt 宏展开一致性校验；
- 状态与应用语义以 `../../../design/scheme-state.md` 为准。
