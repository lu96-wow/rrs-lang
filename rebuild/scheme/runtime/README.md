# rebuild/scheme/runtime

scheme 一般 runtime 库（rt 源文件 `.rt`，从 `history/runtime/scheme/` 非状态部分
迁入并适配 rebuild 分层/rt 语言）。

已迁入：

- `value-abi.rt` — 由 `state/compiler/layout.rkt` 生成的 rt ABI 模块
  （`scheme.value.abi`）：immediates/tag、type code、对象字段偏移/size（67 个零参宏）；
- `objects.rt` — pair/list/vector/string/bytes/symbol/record/box raw helper；
  对象字段偏移/immediate 全部使用生成的 `scheme.value.abi` 宏；
  `object-alloc` 使用显式 per-process `(b64 ctx)` state 参数（manifest state-param 1）；
  boundary-state 槽在 scheme caller frame 中随栈搬移，rt 通过 `ctx.wc-boundary-state`
  读取当前地址并在 GC 后重载；
- `numbers.rt` — fixnum/bignum 归一化、精确整数运算、安全 fx* helper（已修复旧
  runtime internal 调用中多余的 trailing 参数）；
- `hash.rt` — equal?/eqv?/eq?、hash handle/storage、增长/复制/删除/清空
  （`hash-mode` 已纳入 provide，供 helper manifest 校验）；
- `trap.rt` — `scheme-runtime-trap` UART fatal helper。

旧 `boundary-export` 声明已全部删除（rt 语言不再有该形式）；ABI 由
`scheme/compiler/boundary/helpers.rkt` 的 runtime helper manifest 描述，并在
`state/tests/runtime-abi-manifest-test.rkt` 中与实际 rt world-artifact exports 校验。

仍不包含：

- continuation/prompt/winder/mark/snapshot 状态；
- GC 根/栈/快照扫描编排；
- module init/control globals/boundary-state（在 `../state/runtime/`）。

不包含：

- continuation/prompt/winder/mark/snapshot 状态；
- GC 根/栈/快照扫描编排；
- module init/control globals/boundary-state（在 `../state/runtime/`）。
