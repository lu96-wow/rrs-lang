# rebuild/scheme/runtime

scheme 一般 runtime 库（planned；rt 源文件 `.rt`，从 `history/runtime/scheme/` 中
非状态部分迁入）。

计划内容：

- objects：pair/list/vector/string/bytes/symbol/box/record 等 raw helper；
- numbers：fixnum/bignum 归一化与精确整数运算；
- hash：equal?/eqv?/eq? 与 hash handle/storage 操作；
- 各模块保持 boundary manifest 的 leaf/may-gc? 与 GC-safe 协议。

不包含：

- continuation/prompt/winder/mark/snapshot 状态；
- GC 根/栈/快照扫描编排；
- module init/control globals/boundary-state（在 `../state/runtime/`）。
