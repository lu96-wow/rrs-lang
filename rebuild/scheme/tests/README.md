# rebuild/scheme/tests

scheme 非状态专项测试（已建立 runner；L2 manifest、reader、前端 prepare 段
首片已测；其余从 `history/compiler/tests/scheme/` 中非状态部分迁入）。

运行：`cd rebuild && racket tests/run.rkt scheme-frontend`（或 `language-core` / `backend` / `qemu-basic`；完整矩阵见 `../../design/testing.md`）。旧的目录级 runner：`cd rebuild/scheme && racket tests/run.rkt`。

已覆盖：

- 分层依赖：rt 不依赖 scheme、`scheme/state/compiler` 不依赖 `scheme/compiler`
  （`architecture/layer-test.rkt`）；
- L2 manifest 形状/round-trip/ABI 诊断（`boundary/`）；
- built-in runtime helper manifest：116 项结构校验/round-trip、lowering 引用与
  manifest 双向一致（`boundary/helper-manifest-test.rkt`）；
- scheme reader：默认语法注入、datum 归一化、shorthand、文件依赖（`reader/`）；
- frontend prepare：reader + 宏展开 -> declare -> parse（`frontend/`）；
- lowering：literal/if/let/lambda/closure/static-call/built-in boundary-call，
  L2 manifest boundary-call 投影与显式 state-param（`lower/`）；
- scheme backend profile：op schema/校验、16B frame layout、slot liveness/
  live-map/code-desc、完整 scheme emit/backend flow（closure/app/alloc/boundary/
  continuation/prompt/abort/wind/mark control）与 scheme rodata 元数据（`backend/`）；
- scheme driver / 混合语言 L2 manifest / 多模块 / QEMU 端到端：
  `driver/driver-test.rkt`、`driver/cross-world-test.rkt` 与 `qemu/`
  下 backend/constant/object/record/symbol/number-hash/continuation/tco/
  function-value/module-init/multi-module 测试（双 world image-plan 组合 + QEMU）；

待迁入：

- reader/宏/前端/多模块/模块 init 全量；
- syntax/frontend golden；
- 对象/record/number/hash/symbol/function-value/TCO/backend；
- 跨语言 frontend 测试。

状态/runtime `.rt` 专项测试在 `../state/tests/`，不要混在一起。
