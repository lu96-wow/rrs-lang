# tests/

当前测试以 rt 完整语法实例为主，独立于 `compiler/` 内的开发测试，分为控制流、
数据与负例三组。

```text
tests/
  syntax/
    README.md
    control/
      01-control.rt / .expected
      02-let-scope.rt / .expected
      03-cond.rt / .expected
      04-asm.rt / .expected
      04-asm-vars.rt / .expected
      05-macros.rt / .expected
      06-modules/                # app.rt 入口 + provider
      07-protocol/               # app.rt 入口 + provider
    data/
      01-reader.rt / .expected
      02-types-decls.rt / .expected
      03-primitives.rt / .expected
      04-aggregates.rt / .expected
      05-nested-aggregates.rt / .expected
      06-arrays.rt / .expected
      07-pointers.rt / .expected
      08-values-misc.rt / .expected
    negative/
      *.rt / *.error             # 必须编译失败并匹配诊断子串
```

约定：

- 正例每个实例是完整 rt 入口模块，`main` 是第一个函数声明，输出串口标记 +
  boot `OK\n`；
- `.expected` 是完整串口输出（含 `OK\n`）；
- 负例 `.rt` 必须编译失败，`.error` 是期望诊断子串；
- 模块 provider 文件不是独立测试入口。

单独运行见 `tests/syntax/README.md`。
