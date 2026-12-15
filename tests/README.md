# tests/

当前测试以 rt 完整语法实例为主，独立于 `compiler/` 内的开发测试，分为控制流与数据两组。

```text
tests/
  syntax/
    README.md
    control/
      01-control.rt / .expected
      02-let-scope.rt / .expected
      03-cond.rt / .expected
      04-asm.rt / .expected
      05-macros.rt / .expected
      06-modules/
        app.rt / app.expected
        lib.rt                # provider（辅助文件）
        mid.rt                # provider（辅助文件）
    data/
      01-reader.rt / .expected
      02-types-decls.rt / .expected
      03-primitives.rt / .expected
      04-aggregates.rt / .expected
      05-nested-aggregates.rt / .expected
      06-arrays.rt / .expected
      07-pointers.rt / .expected
```

约定：

- 每个实例是一个完整 rt 入口模块，`main` 是第一个函数声明；
- 实例通过 UART0 输出固定标记，返回后由 boot stub 输出 `OK\n`；
- `.expected` 是完整串口输出（含 `OK\n`）；
- 模块 provider 文件不是独立测试入口。

单独运行：

```sh
racket compiler/main.rkt tests/syntax/data/01-reader.rt -o /tmp/case.bin
timeout -k 1 2 qemu-system-riscv64 \
  -machine virt -nographic -bios none -kernel /tmp/case.bin > /tmp/case.out
diff -u tests/syntax/data/01-reader.expected /tmp/case.out
```
