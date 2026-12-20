# rebuild/rt/tests

rt 层测试分类见 `../../design/testing.md`；日常入口
`cd rebuild && racket tests/run.rkt rt`（可细分为 `rt-common` / `rt-frontend` /
`rt-syntax` / `rt-backend`）。

覆盖：

- 宏前端/共享 common/flow/backend；
- rt reader/frontend/多模块/optimizer/lower/聚合/sret/asm/constant；
- `syntax/`：按语法章节组织的 rt 全语言语法正例（全管线编译 + QEMU 输出）
  与负例矩阵（`rt-syntax` / `qemu-syntax`）；归纳矩阵见 `syntax/README.md`；
- world-artifact/linker/section/relax/image；
- rt runtime 原语与 QEMU smoke。

测试默认路径从 `rebuild/` 根解析，避免依赖 history。
