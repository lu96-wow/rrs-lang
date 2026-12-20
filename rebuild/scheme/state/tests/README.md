# rebuild/scheme/state/tests

scheme 状态专项测试（已建立 runner 与 `layout-golden-test.rkt` 首片；其余从
`history/compiler/tests/scheme/` 中状态相关测试拆分）。

运行：`cd rebuild && racket tests/run.rkt --for scheme/state/compiler/layout.rkt`（或 `language-core` / `qemu-runtime`；见 `../../../design/testing.md`）。旧的目录级 runner：`cd rebuild/scheme && racket state/tests/run.rkt`。

已实现：

- `layout-golden-test.rkt` — 声明式 layout 表的完整性/唯一性/对齐/范围检查，
  `rt-abi.rkt` 共享 world-context/init-desc 槽派生与不重叠检查，生成文件
  `value-abi.rt`（67 宏）/ `state-abi.rt`（144 宏）与生成器逐字一致检查，
  `state-layout-constants` 登记完整性，以及 rt 编译器宏展开常量检查；
- `runtime-abi-manifest-test.rkt` — 编译迁移后的 runtime `.rt` 模块为 rt
  world-artifact，并用 scheme runtime helper manifest 校验实际 L1 code exports；
- `runtime-rt-qemu-test.rkt` / `runtime-rt-stress-qemu-test.rkt` — 独立 runtime
  `.rt` 模块经 rt pipeline 编译后在 QEMU 运行：init/alloc/segment/context/GC、
  active/frozen segment、underflow、50 次 semispace 翻转与精确 root 扫描。

计划分组（尚未迁入）：

- `control-qemu-test.rkt` — prompt/abort/composable/call/cc/call/ec/marks/winders；
- `snapshot-qemu-test.rkt` — capture/resume/abort、GC 回收/free-list/live snapshot、耗尽；
- `gc-qemu-test.rkt` — 状态对象精确扫描、根表、活动栈 A/B 搬移、snapshot 扫描；
- `boundary-state-qemu-test.rkt` — per-call boundary state/leaf/may-gc?/GC 回写；
- `stress-qemu-test.rkt` — 状态 + GC + 多模块压力。

规则：

- 测试必须独立于 `history/`（只以 rebuild 路径运行）；
- 每个测试断言可打印/可观测结果或 QEMU 输出，不只依赖随机压力；
- 状态布局/语义改动必须同时更新本目录测试与 `../../design/scheme-state.md`。
