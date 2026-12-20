# Scheme 语法一致性套件

按当前 scheme 表面语法/展开边界（`history/design/scheme-syntax.md` 与
`rebuild/design/scheme-layer.md`）重新设计的语法正确性测试。旧
`history/compiler/tests/scheme/{syntax-frontend-test,syntax-qemu-test,boundary-qemu-test}`
只作为素材来源：本目录去掉旧实现内部的 frame/declaration 固定值 golden，
把断言落在**每个语法项/语法组**的 reader 归一化、宏展开边界、整体编译、
负例诊断和 QEMU 运行语义上；boundary 用例按新 L2 manifest + mixed-reader
协议重写（旧 `boundary-export` 已删除）。

## 文件与运行

```text
scheme/tests/syntax/
  syntax-frontend-test.rkt     快测试：reader/宏展开/分组代表程序/负例诊断矩阵
  syntax-qemu-test.rkt         QEMU：按语法组运行完整程序（reader/core/prelude/
                               macros/records-modules/module-body/quasiquote）
  boundary-syntax-test.rkt     QEMU + 负例：mixed rt/scheme、L2 manifest 转换/
                               state-param/leaf/may-gc?/ABI 校验
```

```sh
cd rebuild
racket tests/run.rkt scheme-syntax   # 快测试
racket tests/run.rkt qemu-syntax     # QEMU 语法组（含 boundary）
```

## 语法组覆盖

| 语法组 | 测试位置 | 覆盖项 |
|---|---|---|
| reader/literals | `syntax-frontend-test.rkt` §1；`syntax-qemu-test.rkt` §1 | 括号族 `()[]{}`、行/嵌套块/datum 注释、`'`/`` ` ``/`,@`、转义符号、char 名字/单字符/Unicode、string 转义、bytes `#u8/#vu8`、vector `#()`、精确整数/bignum、nil vs `()`、shorthand module、s-expr module path、reader 负例 |
| core forms/binding | frontend §2/§4；qemu §2 | `module`/`#%define-values`/`#%app`/`#%datum`/`quote`/`quote-syntax`/`if`/`begin`/`lambda`/`set!`；fixed/dotted/bare formals、核心名遮蔽、局部/全局 `set!`、letrec 前向、空 `begin`/arity/shape/set! 负例 |
| prelude surface | frontend §2；qemu §3 | `define`/`let`/`let*`/`letrec`/`letrec*`/named let/`begin0`/`case-lambda`/`case`/`cond`/`when`/`unless`/`and`/`or`/`list`/`vector`/`append`；短路/单次求值/真假规则 |
| macros/phases | frontend §2；qemu §4 | `define-syntax`/`syntax-rules` literals/省略号/自定义省略号/嵌套、`syntax-case`/`with-syntax`/`syntax`/fenders、`begin-for-syntax` 值/函数/letrec/phase 隔离/卫生性、非 transformer 负例 |
| records/modules | frontend §4；qemu §5 | `define-struct`/`struct`/零字段、`struct-out`、`all-defined-out`/`all-from-out`/`rename-in`/`rename-out`/`prefix-in`/`prefix-out`/`only-in`/`except-in`/`except-out`、`replace` define/provide、module body 初始化顺序、模块冲突/cycle/缺 export 负例 |
| quasiquote/append | frontend §2；qemu §6 | 模板/unquote/unquote-splicing/dotted/vector/嵌套深度、unquote 内宏展开、`append`/`list`/`vector` 语义 |
| boundary (scheme→rt) | `boundary-syntax-test.rkt` | mixed-reader rt/scheme 模块、`#:rt-manifests` 显式 L2 manifest、`raw`/`fixnum`/`boolean`/`void` 转换、显式 `state-param`、`leaf`/`may-gc?`、缺失 manifest/ret ABI 不匹配/state-param 越界/`may-gc?` 缺 state-param 负例 |
| runtime fatal | `syntax-qemu-test.rkt` §7 | 固定单栈溢出输出 `STACK OVERFLOW` |

## 负例诊断矩阵

`syntax-frontend-test.rkt` 的 `negative-cases` 按语法组分类：

- core/binding：未绑定变量、重复模块定义/formal、非法 dotted formals、
  runtime `quote-syntax`、quasiquote 外 `unquote`、非法字符字面量、空 `begin`、
  `set!` 目标错误、`if`/`#%app`/`#%datum`/`lambda` 形状、entry 参数、primitive arity；
- macro/phase：phase 值泄漏、未支持 `let-values`、syntax-rules 无匹配、
  `define-syntax` 形状、非过程 transformer；
- record/module：字段重复/非法、缺 export、import 冲突/本地冲突、依赖环、
  undefined/冲突 provide。

所有正例和负例都不依赖 `history/`；`qemu-syntax` 组同时覆盖 rt 与 scheme
两套语法实例。
