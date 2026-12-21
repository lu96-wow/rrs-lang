# rebuild/scheme/compiler

scheme 语言前端、lowering、boundary 与 backend profile。

## 前端与 lowering

- `boundary/manifest.rkt`：L2 `scheme-boundary-manifest` 可打印契约、转换类型、
  `state-param`/flags 校验，以及对 L1 rt code exports 的 ABI 兼容诊断；
- `boundary/helpers.rkt`：built-in runtime helper manifest（objects/numbers/hash/
  symbol 共 105 项，与 L2 manifest 同形状）；lowering 通过
  `emit-runtime-helper-call!` 消费，`object-alloc` 的 `may-gc?`/`state-param=1`
  只在此声明；
- `reader.rkt` + `reader/*`：独立 scheme reader/loader（自带 lexer/datum/syntax/
  module/loader；quote/quasiquote、`scheme-default-syntax.scm` 默认语法模块、
  相对路径解析与文件依赖加载；不共享 rt reader 核心或语言策略）；
- `datum.rkt`、`forms.rkt`、`names.rkt`、`errors.rkt`、`provides.rkt`、
  `declare.rkt`、`parse.rkt`、`prim-wrappers.rkt`、`closure.rkt`、`imports.rkt`、
  `frontend.rkt`：prepare/analyze/compile 前端；
  - `objects.rkt` 作为 `../state/compiler/layout.rkt` 的前端门面；
  - `imports.rkt` 的 scheme -> rt 跨世界投影消费 L2 manifest entries；
- `mixed-reader.rkt`：跨语言选择器；只扫描顶层 span/module header 并按下发语言
  交给独立的 rt/scheme reader，按语言分区默认语法模块并去重，不解析 datum；
- `program.rkt`：多模块程序分析（基于共享 module-graph 的 provider-first 排序、
  type-code 分配、value/type import 投影、core/global/init 合并、
  `__scheme-start` 合成）；宏展开复用 `rt/compiler/macro`，phase 1 由宿主
  Racket 解释执行；
- `driver.rkt` / `api.rkt`：scheme program + 默认 rt runtime `.rt` 双 world 编译；
  scheme/rt 各自产出 world-artifact，scheme world 显式 import rt exports，helper
  manifest 对照 rt exports 校验，经 L3 `image-plan`/`compose-image` 组合；支持同源
  混写 rt 模块与 `#:rt-manifests` 外部 L2 manifest；
- `meta.rkt`：scheme core metadata（code-desc/live-map/frame-layout 标签派生）；
- `lower.rkt` + `lower/*`：表达式/函数/闭包/常量/对象/数字/hash/symbol/prim/
  boundary lowering；`lower/control.rkt` 只保留控制原语参数校验并转发到
  `../state/compiler/control-lower.rkt`，`lower/state.rkt` 为 lowering kit facade；
  `lower/fixnum-fast.rkt` 生成编译器 fixnum fast path（普通 core IR 的 tag guard、
  raw binop/cmp、61-bit payload 范围检查与 retag），非 fixnum/溢出/大整数结果仍
  回落到 `numbers.rt` helper 慢路径；
- `lower/boundary.rkt`：`emit-runtime-helper-call!` 根据 helper manifest 生成
  boundary-call；调用点只提供实参与目标 helper 名，不携带重复 ABI 声明。

## backend 与 emit

- `backend/profile.rkt`：scheme backend profile（ops schema/barrier、16B 帧布局、
  pipeline/metadata/artifact hooks）；
- `backend/emit/call.rkt`：仅 scheme 直接 `call`/`tailcall`/`ret`，无
  `call-ptr`/`tailcall-ptr`；
- `backend/emit/boundary.rkt`：facade；实现位于
  `../state/compiler/boundary-state.rkt`，使用 L2 显式 `state-param` 与 per-process
  `world-context.wc-boundary-state` 恢复路径；
- `backend/emit/scheme.rkt`：alloc/trap/runtime-helpers；`state-get` 与
  `resume-point`/`resume-jump` 位于 `../state/compiler/snapshot-lower.rkt`；
- `backend/emit/scheme-app.rkt`：`app`/`app-list`/`tailcall-app`/`tailcall-app-list`；
- `backend/emit/{handlers,scheme-data,layout-compat}.rkt`：emit handler、
  frame-layout/live-map/code-desc/code-map/rodata 元数据与布局 facade。

## 依赖

`rt/compiler/**`、`scheme/state/compiler/**`。
