# rebuild/scheme/compiler

scheme 语言前端（已从 `history/compiler/lang/scheme/` 迁入并拆分）。

已实现：

- `boundary/manifest.rkt`：L2 `scheme-boundary-manifest` 可打印契约、转换类型、
  `state-param`/flags 校验，以及对 L1 rt code exports 的 ABI 兼容诊断；
- `boundary/helpers.rkt`：scheme 侧 built-in runtime helper ABI manifest
  （objects/numbers/hash/symbol 共 116 项，与 L2 manifest 同形状）；lowering 通过
  `emit-runtime-helper-call!` 消费，`object-alloc` 的 `may-gc?`/`state-param=1`
  只在此声明；
- `reader.rkt` + `reader/*`：独立 scheme reader/loader（quote/quasiquote、
  `scheme-default-syntax.scm` 默认语法模块、文件依赖加载）；
- 前端 prepare 段：`datum.rkt`、`forms.rkt`、`names.rkt`、`errors.rkt`、
  `provides.rkt`、`declare.rkt`、`parse.rkt`、`prim-wrappers.rkt`、`closure.rkt`、
  `imports.rkt`、`frontend.rkt`（`prepare-scheme-module`）；
  - `objects.rkt` 作为 `../state/compiler/layout.rkt` 的前端门面；
  - `imports.rkt` 的 scheme -> rt 跨世界投影消费 L2 manifest entries，而不是旧
    rt `boundary-decl`。

- `frontend.rkt`：`prepare-scheme-module` / `analyze-scheme-module` /
  `compile-scheme-module` 已实现；
- `program.rkt`：多模块 scheme 程序分析（provider-first 排序、type-code 分配、
  value/type import 投影、core/global/init 合并、`__scheme-start` 合成）；
- `driver.rkt`：scheme 程序 + 默认 rt runtime `.rt` 双 world 编译；
  scheme/rt 各自生成 world-artifact，scheme world 显式 import rt exports，
  helper manifest 对照 rt exports 校验，L3 `image-plan`/`compose-image` 组合，
  `#:expected` QEMU 期望值支持；支持同源混写 rt 模块与 `#:rt-manifests`
  外部 L2 manifest；`api.rkt` 为公开门面；
- `mixed-reader.rkt`：按顶层 module 语言标签在 rt/scheme 独立 reader 间分派，
  合并两者 default syntax 模块；
- `meta.rkt`：scheme core metadata（code-desc/live-map/frame-layout 标签派生）；
- `lower.rkt` + `lower/*`：表达式/函数/闭包/常量/对象/数字/hash/symbol/prim/
  boundary lowering 已迁入，可产出 core IR；`lower/control.rkt` 只保留控制原语
  参数个数/诊断校验并转发到 `../state/compiler/control-lower.rkt`；
  `lower/state.rkt` 为 lowering kit facade（实现位于
  `../state/compiler/lowering-state.rkt`）；
- `backend/profile.rkt`：scheme backend profile（ops schema/barrier、16B 帧布局、
  pipeline/metadata/artifact hooks）；profile verify/liveness/frame/emit 可用；
- `backend/emit/`：已迁入 `call.rkt`（仅 scheme 直接 call/tailcall/ret；
  **无 call-ptr/tailcall-ptr**，raw 函数指针调用是 rt 专属语义）、
  `boundary.rkt`（facade；实现位于 `../state/compiler/boundary-state.rkt`，
  使用 L2 显式 state-param（per-process ctx 句柄）+ per-process
  `world-context.wc-boundary-state` 恢复路径，
  不引用 rt-stack 局部符号）、
  `scheme.rkt`（仅 alloc/trap/runtime-helpers；state-get 与
  resume-point/resume-jump 最小 leaf 发射位于
  `../state/compiler/snapshot-lower.rkt`，snapshot/control 策略在
  `../state/runtime/*.rt`）、
  `scheme-app.rkt`（app/app-list/tailcall-app/tailcall-app-list）、
  `handlers.rkt`、`scheme-data.rkt`（frame-layout/live-map/code-desc/code-map/
  case-desc/app-args/global-roots rodata）、`layout-compat.rkt`；
- `boundary/manifest.rkt` 已接入 `imports.rkt` 与 `lower/boundary.rkt`：
  manifest `symbol/args/ret/state-param/flags` 进入 parser binding 与
  `boundary-call` core instruction（显式 state-param 操作数）。

说明：

- module init/`__scheme-start` 编排已迁往 `../state/compiler/roots-lower.rkt`；
  `lower.rkt` 仅保留 constant/global-init lowering 回调与 symbol intern table
  vector-init 调用注入，输出 core 与原实现一致。
- `lower/function.rkt` 的 `finish-core-fun!` 由
  `../state/compiler/lowering-state.rkt` 统一提供。

依赖：`rt/compiler/**`、`scheme/state/compiler/**`。
