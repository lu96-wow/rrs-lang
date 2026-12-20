# rebuild/scheme/tests

scheme 非状态专项测试；按架构区域分类运行，完整映射见 `../../design/testing.md`。

运行：`cd rebuild && racket tests/run.rkt scheme-frontend`（或 `scheme-syntax` /
`language-core` / `backend` / `qemu-basic` / `qemu-continuation` / `qemu-syntax`；
旧的目录级 runner：`cd rebuild/scheme && racket tests/run.rkt`）。

现有覆盖：

- `frontend/`、`reader/`：scheme reader、默认语法、datum 归一化、宏/prepare；
- `syntax/`：按语法组组织的 scheme 表面语法一致性套件（reader/核心形式/
  prelude/宏阶段/record/module/quasiquote/边界 L2 manifest）；快测试与负例矩阵见
  `syntax/README.md`，QEMU 用例位于 `qemu-syntax` 组；
- `boundary/`、`lower/`、`architecture/`：L2/helper manifest、lowering、
  分层依赖约束；
- `backend/`、`driver/`：scheme profile/emit/code-desc、双 world L3 组合、
  混合语言 manifest 与 boundary-state 搬移；
- `qemu/`：基础语法/值对象/常量/TCO/函数值/模块初始化（`qemu-basic`）与
  延续/控制状态/快照（`qemu-continuation`）端到端用例。

状态/runtime `.rt` 专项测试在 `../state/tests/`；测试分类与修改路径路由由
`rebuild/tests/test-plan.rkt` 统一维护。
