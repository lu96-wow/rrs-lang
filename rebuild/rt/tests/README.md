# rebuild/rt/tests

rt 层测试分类见 `../../design/testing.md`；日常入口 `cd rebuild && racket tests/run.rkt rt`。（planned；从 `history/compiler/tests/{common,core,driver,flow,frontend,macro,graph,rt}/`
迁入/整理）。

覆盖：

- 宏前端/共享 common/flow/backend；
- rt reader/frontend/多模块/optimizer/lower/聚合/sret/asm/constant；
- world-artifact/linker/section/relax/image；
- rt runtime 原语与 QEMU smoke。

测试默认路径从 `rebuild/` 根解析，避免依赖 history。
