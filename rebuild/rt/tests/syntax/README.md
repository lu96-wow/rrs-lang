# rt 语法一致性套件

本目录把旧的 `history/tests/syntax` 实例按当前已定型的 rt 语法重新归纳为
**按语法项/语法组**组织的正确性套件。旧实例只作为素材来源；本目录中的程序
按最终表面语法重写（更新过时注释/示例），并补齐了 reader 边界、类型形式、
asm effects/result、编译期常量宏以及按语法章节分组的负例矩阵。

## 目录与运行

```text
rt/tests/syntax/
  positive/                 完整可运行入口模块（QEMU 比对 .expected）
    control/                if/let/cond/asm/macros/modules/protocol/...
    data/                   reader/types/primitives/aggregates/arrays/pointers/values
  negative/                 旧负例实例（.rt + .error 诊断子串）
  rt-syntax-test.rkt        快测试：全管线编译正例 + 负例/语法矩阵诊断
  syntax-qemu-test.rkt      QEMU 测试：逐字比对每个正例的串口输出
```

```sh
cd rebuild
racket tests/run.rkt rt-syntax       # 快测试（编译 + 负例）
racket tests/run.rkt qemu-syntax     # QEMU 组（含本目录正例）
```

`positive/` 中的 `lib.rt`、`mid.rt`、`*-lib.rt`、`06-modules/*`、`07-protocol/*`
辅助 provider 不是独立入口；入口清单显式维护在测试文件中。

## 正例覆盖矩阵（按语法章节）

| 语法项 | 实例 | 覆盖要点 |
|---|---|---|
| §1 reader/注释/括号/转义/原子 | `data/01-reader.rt`、`data/09-literal-edges.rt` | 三种括号嵌套、行/嵌套块/datum 注释、转义标识符、`#x/#b/#o`、bool 别名、字符名字/码点/Unicode、字符串转义、`#u8/#vu8`、空 bytes、空/非空 vector |
| §2 标识符与命名空间 | `data/02-types-decls.rt`、`control/05-macros.rt` | value/type 同名共存、模块 letrec 前向引用、函数/变量/字段名字、卫生性、`#%` 保留 |
| §3 模块与协议 | `control/06-modules/app.rt`、`control/07-protocol/app.rt` | 相对文件 require、`rename-in`/`prefix-in`/`only-in`/`except-in`/`all-from-out`/`rename-out`/`except-out`/`all-defined-out`/`prefix-out`、`value` selector、`for-phase runtime`/`for-syntax`、`replace` require/define/provide、`layout-bind`/`bind-rt-entry`、跨模块类型/值/函数/宏/阶段值 |
| §4 类型与声明 | `data/02-types-decls.rt`、`data/10-type-forms.rt` | 全部整数宽度/符号、bool/void/never/addr/val/char/string/bytes + `bytevector` 别名、`(ptr τ)`、显式/糖式 `lambda-ptr`、`struct`/`layout-struct`、`define` 变量/函数/`lambda` RHS、`lambda-ptr` 声明与取值、`shadowing`/无隐式转换 |
| §5 编译期常量 | `control/09-macro-const.rt` | 零参 `syntax-rules` 常量、`begin-for-syntax` 值、procedural transformer、跨模块宏 provide/require |
| §6.2 控制与块 | `control/01-control.rt`、`control/03-cond.rt` | `if` 值/语句/分支返回、`when`/`unless`/`while`/`begin`/`return`、block 变量 define、循环内定义、嵌套控制 |
| §6.3 顺序 `let` | `control/02-let-scope.rt` | 顺序可见性、遮蔽、嵌套遮蔽、block letrec 声明位置初始化 |
| §6.4–6.5 place/地址 | `data/04-aggregates.rt`、`data/05-nested-aggregates.rt`、`data/06-arrays.rt`、`data/07-pointers.rt` | 变量/字段/索引/deref/`deref raw T` place 链、`set!`、`get-addr`、typed pointer 解引用 |
| §6.6 聚合构造 | `data/04-aggregates.rt`、`data/05-nested-aggregates.rt`、`data/06-arrays.rt` | `make`/`make-zero`/`array-of`/vector literal、整体赋值、按值传参/返回/sret/tail、嵌套聚合、array/vector of struct/array |
| §6.7 编译期查询 | `data/04-aggregates.rt`、`data/06-arrays.rt` | `sizeof`/`alignof`/`offsetof`/`array-bytes` |
| §6.8 类型转换 | `data/03-primitives.rt`、`data/09-literal-edges.rt` | `truncate`/`zext`/`sext`/`bitcast`、`char <-> b32`、宽度/符号无隐式提升 |
| §6.9 直接内存访问 | `data/07-pointers.rt` | `load`/`store` 常量与动态 offset、地址/typed pointer 视图 |
| §6.10 算术/比较/布尔/指针原语 | `data/03-primitives.rt`、`data/07-pointers.rt` | `+ - * / rem neg`、位运算/移位、比较/布尔、`ptr-add/sub/diff/null/null?`、`make-foreign/foreign?/foreign-ptr/value-tag/unsafe-borrow`、`object-as-layout/layout-as-object` |
| §6.11 layout 引用 | `data/08-values-misc.rt` | `layout-addr/end/size/align`、`layout-bind` |
| §6.12 `cond` | `control/03-cond.rt` | 空 `cond`、普通/多表达式子句、test-only 单次求值、`else`、`=>`、嵌套、`when`/`unless` |
| §7 inline asm | `control/04-asm.rt`、`control/04-asm-vars.rt`、`control/08-asm-effects-result.rt` | `in/out/inout/temp`、`fixed-reg`、`:memory-write`/`:memory-read` effects、raw 指令、asm 结果类型、模块 global/`layout-bind`/导入 global 绑定 |
| §8 宏前端（cross-cutting） | `control/05-macros.rt`、`control/09-macro-const.rt` | `syntax-rules` literals/省略号/自定义省略号、`syntax-case`/`with-syntax`/`syntax`/fender、phase letrec/函数/值/quasiquote、卫生性 |

## 负例覆盖矩阵

`negative/01..12` 迁移旧实例；`rt-syntax-test.rkt` 内 `negative-cases` 按章节补足：

| 语法组 | 覆盖 |
|---|---|
| reader | quote/quasiquote、括号/块注释/列表终止、非整数数字、bytevector 元素、字符名字/码点、非法 UTF-8 string |
| declarations/names | 重复 value/type、保留 `#%`、内部 `define-var/define-fun`、模块顶层表达式、表达式位置 lambda、let 自引用/前向/重复局部名、block function define |
| types/layout/aggregates | 未知/递归类型、`val` 聚合约束、layout 对齐/重叠/尺寸、array 长度、`make` 缺失/未知/重复字段、`make-zero` 标量、聚合赋值/元素类型不匹配 |
| control/let/cond | `if`/`when`/`while` test 类型、分支 join、`return` 规则、`cond` else 位置/`=>`/空/形状/test 类型 |
| primitives/conversions | 字面量范围、混合宽度算术、string/bytes 比较、转换宽度/符号约束、指针运算地址约束、foreign/value-tag 类型、primitive arity |
| places/memory | 字段/索引/deref base 类型、set! 非 place、load/store 地址与值类型、get-addr 右值、未知字段 |
| inline asm | effects 缺失/未知、禁止控制流/`la`、物理寄存器操作数、fixed-reg 规则、asm 名/重复 bind、in/out/temp 读写规则、非法 bind mode |
| macros/phases | phase 值泄漏到 runtime、未知函数/宏 |
| modules/protocol | import 冲突、缺 export、undefined provide、未导入私有名、自 require、重复模块路径 |

## 约定

- 正例是完整入口模块；每个 `main` 通过 UART0 输出固定标记序列，返回后
  boot stub 输出 `OK\n`；`.expected` 是完整 stdout。
- 负例必须编译失败；`rt-syntax-test.rkt` 捕获诊断数据并匹配期望子串/正则，
  不以异常文本做脆弱匹配。
- 测试不依赖 `history/`；`history/tests/syntax` 仅保留为归档来源。
