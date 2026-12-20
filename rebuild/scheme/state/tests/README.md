# rebuild/scheme/state/tests

scheme 状态/ABI 专项测试；分类、别名与局部路由见 `../../../design/testing.md`。

运行：`cd rebuild && racket tests/run.rkt --for scheme/state/compiler/layout.rkt`
（或 `language-core` / `qemu-runtime`；旧的目录级 runner：
`cd rebuild/scheme && racket state/tests/run.rkt`）。

当前测试：

- `layout-golden-test.rkt` — 声明式 layout 表的完整性/唯一性/对齐/范围检查，
  `rt-abi.rkt` 共享 world-context/init-desc 槽派生与不重叠检查，生成文件
  `value-abi.rt`（67 宏）/ `state-abi.rt`（144 宏）与生成器逐字一致检查，
  `state-layout-constants` 登记完整性，以及 rt 编译器宏展开常量检查；
- `runtime-module-manifest-test.rkt` — runtime `.rt` 源模块清单覆盖/存在性检查；
- `runtime-abi-manifest-test.rkt` — 编译后的 runtime `.rt` 模块为 rt
  world-artifact，并用 scheme runtime helper manifest 校验实际 L1 code exports；
- `runtime-rt-qemu-test.rkt` / `runtime-rt-stress-qemu-test.rkt` — 独立 runtime
  `.rt` 模块经 rt pipeline 编译后在 QEMU 运行：init/alloc/segment/context/GC、
  active/frozen segment、underflow、50 次 semispace 翻转与精确 root 扫描。

规则：

- 测试必须独立于 `history/`（只以 rebuild 路径运行）；
- 每个测试断言可打印/可观测结果或 QEMU 输出，不只依赖随机压力；
- 状态布局/语义改动必须同时更新本目录测试与 `../../design/scheme-state.md`。
