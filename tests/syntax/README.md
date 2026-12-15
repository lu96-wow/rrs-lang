# rt 语法 QEMU / 负例实例

按 `design/rt-syntax.md` 组织的完整 rt 程序，分为 `control/`、`data/` 与
`negative/` 三组。正例实例是完整入口模块（`main` 是第一个函数声明），通过
UART0 输出固定标记；返回后 boot stub 输出 `OK\n`。对应 `.expected` 是完整
串口输出。负例 `.rt` 必须编译失败，对应 `.error` 是期望诊断子串。

## control/

| 实例 | 覆盖语法 |
|---|---|
| `01-control.rt` | `if` / `when` / `unless` / `while` / `begin` / `return`、block `define-var`、嵌套控制 |
| `02-let-scope.rt` | 顺序 `let`、遮蔽、block letrec scope、initializer 执行位置 |
| `03-cond.rt` | 默认语法模块 `cond` 全 clause 形状、test-only 单次求值、`=>`、递归 clause、`when` / `unless` |
| `04-asm.rt` | inline `asm` 的 `in` / `out` / `inout` / `temp`、`fixed-reg`、memory effects、raw 指令 |
| `04-asm-vars.rt` | inline `asm` 绑定模块 global 与 `layout-bind` 变量 |
| `05-macros.rt` | `define-syntax` / `syntax-rules` 字面量/省略号/自定义省略号、`syntax-case` / `with-syntax` / `syntax`、`begin-for-syntax` phase 值/函数/letrec、卫生性、phase `quasiquote` |
| `06-modules/app.rt` | 多文件相对 require、`rename-in` / `prefix-in` / `only-in` / `all-from-out` / `rename-out` / `except-out`、跨模块类型/值/函数 |
| `07-protocol/app.rt` | `all-defined-out`、`prefix-out`、`except-in`、`prefix-in`、`value` selector、`for-phase runtime`、`for-syntax`/`for-phase syntax`、`replace`（require/define/provide）、`layout-bind` / `bind-rt-entry`、asm 绑 imported global |

`06-modules/{lib,mid}.rt` 与 `07-protocol/{base,prefix,maclib,phaselib,dup1,dup2}.rt`
是辅助 provider，不是独立测试入口。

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
| `08-values-misc.rt` | `val` / `make-foreign` / `foreign?` / `foreign-ptr` / `value-tag` / `unsafe-borrow`、`object-as-layout` / `layout-as-object`、literal conversion、`layout-addr` / `layout-end` / `layout-size` / `layout-align`、`layout-bind` / `bind-rt-entry` |

## negative/

| 实例 | 期望诊断 |
|---|---|
| `01-quote.rt` | reader 拒绝 quote/quasiquote |
| `02-duplicate-value.rt` | 未 `replace` 的重复定义 |
| `03-let-forward.rt` | 顺序 `let` 前向引用 |
| `04-if-test-s64.rt` | `if` test 不允许整数 literal 当 bool |
| `05-make-missing.rt` | `make` 缺字段 |
| `06-cond-else-last.rt` | `cond` `else` 必须最后 |
| `07-asm-effects.rt` | asm effects 未覆盖内存写 |
| `08-literal-range.rt` | 整数 literal 超出目标宽度 |
| `09-import-conflict.rt` | 未 `replace` 的 import 冲突 |
| `10-val-arith.rt` | `val` 禁止算术 |
| `11-val-aggregate.rt` | `val` 禁止作 struct 字段 / array/vector 元素 |
| `12-reserved-name.rt` | `#%` 保留名不可绑定 |

## 单独运行

```sh
racket compiler/main.rkt tests/syntax/data/01-reader.rt -o /tmp/case.bin
timeout -k 1 2 qemu-system-riscv64 \
  -machine virt -nographic -bios none -kernel /tmp/case.bin > /tmp/case.out
diff -u tests/syntax/data/01-reader.expected /tmp/case.out
```

负例：

```sh
racket compiler/main.rkt tests/syntax/negative/06-cond-else-last.rt \
  -o /tmp/case.bin 2>&1 | grep -F "$(cat tests/syntax/negative/06-cond-else-last.error)"
```
