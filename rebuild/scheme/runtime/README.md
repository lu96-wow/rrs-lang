# rebuild/scheme/runtime

scheme 一般 runtime 库（rt 源文件 `.rt`），由 rt 前端/后端编译进 rt world。

## 模块

- `value-abi.rt`：由 `state/compiler/layout.rkt` 生成的 rt ABI 模块
  （`scheme.value.abi`）：immediates/tag、type code、对象字段偏移/size（67 个零参宏）；
- `objects.rt`：pair/list/vector/string/bytes/symbol/record/box raw helper；
  对象字段偏移/immediate 全部使用生成的 `scheme.value.abi` 宏；
  `object-alloc` 使用显式 per-process `(b64 ctx)` state 参数（manifest
  `state-param` = 1）；boundary-state 槽在 scheme caller frame 中随栈搬移，rt 通过
  `ctx.wc-boundary-state` 读取当前地址并在 GC 后重载；
- `numbers.rt`：fixnum/bignum 归一化、精确整数运算、安全 `fx*` helper；
- `hash.rt`：`equal?`/`eqv?`/`eq?`、hash handle/storage、增长/复制/删除/清空；
- `trap.rt`：`scheme-runtime-trap` UART fatal helper。

## ABI 与边界

- rt 语言不提供 `boundary-export`；ABI 由
  `scheme/compiler/boundary/helpers.rkt` 的 runtime helper manifest 描述，并在
  `state/tests/runtime-abi-manifest-test.rkt` 中与实际 rt world-artifact exports 校验；
- 本目录不包含 continuation/prompt/winder/mark/snapshot 状态、GC 根/栈/快照
  扫描编排、module init/control globals/boundary-state；这些属于
  `../state/runtime/`。
