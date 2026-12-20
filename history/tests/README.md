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

# 跳过自动 raco make 预编译缓存
racket tests/run.rkt --no-compile language-core
```

`run.rkt` 无参数时按当前 git 变更自动路由到**修改相关的最小测试组**，默认不跑
大部分测试；需要全量时显式使用 group / `fast` / `--all`，QEMU 组用
`--with-qemu` 附加。

`run.rkt` 运行前会对所选测试及其共享依赖执行增量 `raco make`，把 `.zo`
缓存写进 gitignored 的 `compiled/`；同一工作区后续测试进程只加载字节码，
避免每个隔离的 Racket 测试进程重复展开整套编译器源码。

完整分类与“修改区域 → 局部范围”矩阵见 `../design/testing.md`。
