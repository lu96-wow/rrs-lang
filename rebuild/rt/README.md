# rebuild/rt

rt 层：底层支持与编译器实现基础。契约见 `../design/rt-layer.md`。

```text
rt/
  compiler/   共享编译器实现基础（common/共享宏前端/flow/core/backend/driver）
  frontend/   独立 rt reader + rt 语言前端（declare/parse/check/optimize/storage/lower）
  runtime/    rt 源文件（.rt）低层 runtime 原语
  tests/      rt 层测试
```

规则：

- 不依赖 `rebuild/scheme/**`；
- 不含 scheme tagged value/GC 根/控制语义；
- 只提供 raw 机制与语言无关/rt 语言编译实现。
