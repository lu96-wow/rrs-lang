# rebuild/tests

统一测试入口与分类清单：

- `test-plan.rkt` — 原子测试组、别名、修改路径 -> 局部组路由（唯一分类源）；
- `run.rkt` — 按组运行测试（默认 `fast`，不含 QEMU）。

```text
racket tests/run.rkt --list
racket tests/run.rkt --for scheme/state/compiler/layout.rkt
racket tests/run.rkt language-core
racket tests/run.rkt syntax
racket tests/run.rkt qemu-continuation
racket tests/run.rkt qemu-syntax
racket tests/run.rkt --all
```

完整分类与“修改区域 → 局部范围”矩阵见 `../design/testing.md`。
