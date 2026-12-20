# rebuild/scheme

scheme 语言层：构建在 rt 之上，并以 rt 作为 runtime 实现语言。
契约见 `../design/scheme-layer.md`，复杂状态见 `../design/scheme-state.md`。

```text
scheme/
  compiler/   独立 scheme reader + mixed-reader、declare/parse/closure/lower/boundary
  runtime/    一般 scheme runtime 库（rt 源文件 .rt）
  state/      复杂语言状态管理（独立实现/测试/设计入口）
  tests/      非状态专项测试
```

硬约束：

- 只依赖 `rebuild/rt/**`，rt 不得反向依赖 scheme；
- 复杂状态只在 `scheme/state/` 实现；表达式 lowering/对象库不承载状态机；
- runtime 状态 helper 用 rt 源文件实现，经 rt 前端/后端编译。
