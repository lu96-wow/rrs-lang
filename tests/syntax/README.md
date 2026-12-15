# rt 语法 QEMU 实例

按 `design/rt-syntax.md` 组织的完整 rt 程序，分为 `control/` 与 `data/` 两组。
每个实例是完整入口模块（`main` 是第一个函数声明），通过 UART0 输出固定标记；
返回后 boot stub 输出 `OK\n`。对应 `.expected` 是完整串口输出。

## control/

| 实例 | 覆盖语法 |
|---|---|
| `01-control.rt` | `if` / `when` / `unless` / `while` / `begin` / `return`、block `define-var`、嵌套控制 |
| `02-let-scope.rt` | 顺序 `let`、遮蔽、block letrec scope、initializer 执行位置 |
| `03-cond.rt` | 默认语法模块 `cond` 全 clause 形状、test-only 单次求值、`=>`、递归 clause、`when` / `unless` |
| `04-asm.rt` | inline `asm` 的 `in` / `out` / `inout` / `temp`、`fixed-reg`、memory effects、raw 指令 |
| `05-macros.rt` | `define-syntax` / `syntax-rules` 字面量/省略号/自定义省略号、`syntax-case` / `with-syntax` / `syntax`、`begin-for-syntax` phase 值/函数/letrec、卫生性、phase `quasiquote` |
| `06-modules/app.rt` | 多文件相对 require、`rename-in` / `prefix-in` / `only-in` / `all-from-out` / `rename-out` / `except-out`、跨模块类型/值/函数 |

`06-modules/lib.rt`、`06-modules/mid.rt` 是辅助 provider，不是独立测试入口。

## data/

| 实例 | 覆盖语法 |
|---|---|
| `01-reader.rt` | 注释、括号族、转义标识符、整数/布尔/字符/字符串/bytes literal、reader 规范化 |
| `02-types-decls.rt` | 值/类型 namespace、内建类型、struct/layout-struct、`define-var` / `define-fun` / `define` / `lambda` / `lambda-ptr`、模块 letrec 前向引用 |
| `03-primitives.rt` | 整数宽度/符号算术、除余、位运算、移位、比较、布尔、`truncate` / `zext` / `sext` / `bitcast`、`char <-> b32` |
| `04-aggregates.rt` | 基础 `make` / `make-zero` / `array-of` / vector literal、字段读写、整体赋值/传参/返回/sret、layout 查询 |
| `05-nested-aggregates.rt` | 嵌套 struct、struct 内 array/vector、array/vector of struct、array of array、嵌套 make-zero、嵌套字段 place 链、嵌套聚合传参/返回/sret |
| `06-arrays.rt` | 动态 b64 index、array/vector 整体赋值/传参/返回/sret、窄元素/布尔元素、array of struct、nested array、layout 查询 |
| `07-pointers.rt` | variable/field/index/deref place、`get-addr`、typed pointer 参数/返回、嵌套聚合字段指针、`deref raw T`、动态 offset `load` / `store`、`ptr-add` / `ptr-sub` / `ptr-diff` / `ptr-null` / `ptr-null?`、pointer <-> b64 bitcast |

## 单独运行

```sh
racket compiler/main.rkt tests/syntax/data/01-reader.rt -o /tmp/case.bin
timeout -k 1 2 qemu-system-riscv64 \
  -machine virt -nographic -bios none -kernel /tmp/case.bin > /tmp/case.out
diff -u tests/syntax/data/01-reader.expected /tmp/case.out
```

## 尚未纳入 v1 实例的语法点

这些点等实例套件确认后再补/或先驱动实现：

- `layout-addr` / `layout-end` / `layout-size` / `layout-align`（当前 lower 为 0 占位）
- `val` 相关原语 `make-foreign` / `foreign?` / `foreign-ptr` / `value-tag` / `unsafe-borrow`
- `object-as-layout` / `layout-as-object` 的运行时验证
- inline asm 绑定模块 global / imported / `layout-bind` 变量
- 协议：`prefix-out`、`all-defined-out`、`except-in`、`replace`、`for-phase` / `for-syntax` 跨模块宏/phase 导入、`layout-bind` / `bind-rt-entry`
- 负例（应是 compile diagnostic / syntax error 的语法）
