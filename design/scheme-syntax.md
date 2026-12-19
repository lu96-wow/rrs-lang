# scheme 语言核心：Racket 参考的表面语法与展开边界

> 状态：设计稿 + 当前 v1 语言子集已实现。语言核心参考 `refs/racket`（Racket 的
> expander / core-syntax / module 系统）；控制语义见 `scheme-control.md`，
> 运行时见 `scheme-runtime.md`，ABI 见 `scheme-abi.md`。当前已实现独立 scheme
> reader、默认语法模块 `lang-lib/scheme-default-syntax.scm`、`case-lambda`
> （fixed + dotted/bare rest clause）、`define-struct`/`struct`/record type
> space、复合 `quote`/字面量常量图、`quasiquote`/`unquote`/`unquote-splicing`、
> 精确整数/bignum、对象/record/hash、一等函数/primitive、`apply` 与 TCO；
> 多值/关键字/optional、REPL 等仍后续补齐。
>
> 与 rt 的区别：rt 是静态类型 raw 语言；scheme 是 Racket 风格的动态语言
> consumer，核心只负责展开后的 13 个 core forms 与模块/绑定边界，语法糖全部
> 由 prelude 宏提供。

---

## 0. 参考位置

| 内容 | refs/racket 位置 | 本项目采用方式 |
|---|---|---|
| expander dispatch、隐式 `#%app/#%datum/#%top` | `racket/src/expander/expand/main.rkt`、`expand/expr.rkt` | 参考展开顺序；共享宏前端已按 Racket scope/hygiene 做展开 |
| core forms / kernel 边界 | `racket/src/expander/expand/`、`compile/built-in-symbol.rkt` | 保留本文 §2 的 13 个 core forms；不把语法糖塞进编译器 |
| 模块展开/两遍 body/require+provide | `racket/src/expander/expand/module.rkt`、`require+provide.rkt`、`body.rkt` | 参考模块边界与 letrec 环境；复用 `compiler/common/module-spec`、`module-graph` |
| prelude 语法糖（`define`/`let`/`cond`…） | `racket/collects/racket/private/core-syntax.rkt` | 用宏实现，不作为编译器内建形式 |
| 语法对象/scope/hygiene/phase | `refs/racket/racket/collects/racket/syntax`、`src/expander/syntax/` | 复用现有 `compiler/macro/` 与 `compiler/common/scope` |
| delimited continuation / prompt / marks / winders | `racket/src/cs/rumble/control.ss`、`src/cs/demo/control.ss` | 控制语义的唯一语言参考，详见 `scheme-control.md` |

原则：编译器只认识 core forms、模块协议和展开后的 core-expr；`define`、`let`、
`let*`、`letrec`、`cond`、`when`、`unless`、`and`、`or`、`list`、`vector` 等
全部是 prelude 宏，不提供编译器专用路径。

---

## 1. 表面语法与前端流水线

```text
source (.scm)
  -> scheme reader policy
       S-expression、quote/quasiquote、char/string/bytes/vector 字面量、
       module 包装、require 相对路径解析
  -> syntax objects（scope + srcloc）
  -> 共享 macro frontend
       scope set / hygiene / named phase / module-graph / macro expansion
       输出 macro-module（value/type/label 留给 scheme 语言核心）
  -> scheme declare/env
       模块 letrec 环境、provide/require 投影、record 类型/模块全局槽
       -> scheme-declarations
  -> parse
       syntax + declarations -> raw scheme-module / core-expr（名字已解析成 key，
       无 scope）
  -> closure/slot/live-map/lower
       -> scheme core IR（见 `scheme-core-ir.md`）
```

- reader/宏前端与 rt 共用基础设施，但 scheme reader policy 接受
  `quote`/`quasiquote`；rt 的“拒绝 quote”规则不继承；
- 语法对象、scope set、绑定解析、双重 flip、`syntax-local-*` 等语义对齐 Racket；
- phase 表示沿用本项目的命名 phase（`runtime` / `syntax` / named symbol），
  不引入 Racket 的整数 phase 表示，但 phase 隔离和 `begin-for-syntax` 语义与
  Racket 对齐；
- 模块路径/`require`/`provide` 复用 `common/module-spec` 与共享 module-graph；
  语言 profile 为 `scheme`，与 `rt` 默认不互相 require；
- 诊断使用统一 `(diagnostic kind who message srcloc form)`，错误只在 driver
  边界转成异常。

---

## 2. 展开后的 core forms（v1）

语言核心表达式形式保持 13 个，与 `history-log/stable/01-syntax.md` 的
Racket 对齐方案一致：

```text
module
#%define-values  #%define-syntaxes  begin-for-syntax
#%app  #%datum  #%top
quote  quote-syntax
if  begin  lambda  set!
```

分层说明：

- 这些是 **language-facing core forms**；宏展开后只允许出现这些形式、变量引用
  和字面量；
- Racket `#%kernel` 中还有 `#%plain-lambda`、`#%plain-app`、
  `#%plain-module-begin`、`#%expression`、`#%variable-reference` 等更内核形式；
  本项目 v1 不引入第二套 plain core form 层，但如果以后需要支持可替换的
  `#%app`/`#%module-begin` 语言宏，按 Racket 的 `#%plain-*` 分层思路扩展；
- `module` 只在顶层合法；`module` body 的展开遵守 Racket 风格的两遍流程：
  先建立模块全部定义/导入/导出的 letrec 名字环境，再展开 RHS/body；
- `lambda`：支持 proper identifier list、dotted `(a b . rest)` 与 bare `args`
  三种 formals；dotted/bare 使用 rest 调用协议（required + rest slot）；
- `case-lambda`：prelude 宏展开为内部 `#%case-lambda`；clause formals 同样支持
  fixed/dotted/bare rest；rest clause 按源码顺序匹配 `nargs >= required`，在
  app caller 侧构造 rest list；
- `define`：`(define (f a . rest) ...)` 与 `(define (f . args) ...)` 展开为
  模块 global + variadic closure（fixed 直接 `define` 仍是静态函数）；
  模块 body 表达式按源码顺序在模块初始化期求值（隐藏 `%top-expr` global，结果丢弃）；
- `if`：三支必需；真值规则为 Scheme/Racket 的“仅 `#f` 为假”；
- `quote` / `#%datum` 生成常量；`quote-syntax` 只在 phase 1/宏展开期使用；
- `set!` 只作用于 variable binding；被闭包捕获且被 `set!` 的变量由 closure pass
  装箱；
- `#%define-syntaxes` / `begin-for-syntax` 在共享宏前端中消费，不进入运行期
  core-expr。

### 2.1 prelude 宏

默认语法模块 `lang-lib/scheme-default-syntax.scm` 导出以下宏（不进入 core forms）：

```text
define let let* letrec letrec* begin0 case-lambda case cond when unless and or
with-continuation-mark append list vector define-struct struct
```

- `define`/`let`/`let*` 等展开为 `#%define-values`/`lambda`/`set!`/`begin`，
  不建立运行期帧（lambda 才是帧边界）；
- `cond`/`when`/`unless`/`and`/`or`/`case` 按 Racket 风格宏实现，不依赖编译器特殊路径；
- `define-struct`/`struct` 是宏，展开为内部 `#%define-struct`；
- `define-syntax`、`syntax-rules`、`begin-for-syntax`/`#%define-syntaxes` 由共享
  宏前端初始环境提供；
- `quasiquote`/`unquote`/`unquote-splicing` 由 scheme parse + 常量图构造直接处理，
  不属于默认语法模块宏；
- `let-values`、`define-for-syntax` 尚未提供（与多值支持一起后续补齐）；
- 默认语法模块本身也是 scheme 模块，走同一 reader/expander/frontend。

---

## 3. 模块、绑定与命名空间

- 模块形式参考 Racket：

```scheme
(module <path> scheme
  form ...)
```

- 文件入口沿用现有 reader 约定：首词 `scheme` 简写可自动包 `(module <path> scheme ...)`；
- 模块级定义采用 **letrec**：`declare/env` 在解析 body 前安装全部 value/type/
  struct 绑定；初始化按源码顺序执行；多模块 globals 由每模块
  `(<path> #%module-init)` 按 provider-first 顺序由 `__scheme-start` 调用；
- `require` / `provide` 支持现有 `common/module-spec` 的 rename/prefix/only/
  except/for-phase 形式；冲突默认报错，`(replace ...)` 是唯一覆盖方式；
- 多 runtime module 的 value/type require/provide 投影、provider-first 拓扑分析、
  re-export 与 core 合并已实现，详见 `scheme-modules.md`；scheme require rt
  模块是 boundary 依赖，不把 rt 名字投影进 scheme；
- 命名空间：`value`、`type`（record 名）、`macro`、`label` 内部分离，用户主要
  写裸名字；scheme 的 `type`/record 是 GC heap object 语义，和 rt 的无 GC
  裸内存布局 `struct`/`layout-struct` 不互通、不共享 type space；
- v1 模块顶层允许：`define`、`define-struct`、宏定义、`require`/`provide`、
  `replace`；普通表达式在模块顶层按 Racket 模块 body 语义由 `#%module-begin`
  风格展开处理（初始化按序执行）。

---

## 4. reader 与值域（与 Racket 的差异）

### 4.1 reader

- 支持 `(...)`, `[...]`, `{...}`；`;` 行注释、`#| |#` 嵌套块注释、`#;` datum
  注释、`|escaped symbol|`；
- 支持 `quote`/`quasiquote`/`unquote`/`unquote-splicing`；
- 字面量：整数、boolean、char、string（immutable UTF-8）、bytes、vector、
  symbol、list/pair；
- 精确整数支持任意精度 fixnum/bignum 字面量（运行时归一化：fixnum 范围内的
  值保持 tagged immediate，范围外构造 bignum type 15）；非整数/浮点/有理数/
  复数仍在 reader 阶段报错（这是与 Racket 完整数值塔的明确偏离，见 §5）。

### 4.2 值域与标准库范围

v1 运行时值：

- 精确整数 fixnum/bignum（`+ - * quotient remainder modulo`、`abs`、`min/max`、
  `add1/sub1`、比较/谓词，以及安全 `fx*`；通用算术自动提升 bignum，除零与
  `fx*` 溢出/非 fixnum trap）、char、boolean、immediate（`#t/#f/'()/eof/
  undefined/unspecified`）、pair/list、symbol、immutable string、vector、
  bytevector、box、closure、record、hash（mutable/immutable，equal?/eqv?/eq?
  key 模式）、continuation/prompt；
- 无 flonum/ratio/complex、无多值返回（v1 单值）；`case-lambda` 与普通
  `lambda`/`define` 均支持 fixed 与 dotted/bare rest clause；命名模块函数和
  primitive 均可作为一等值（隐藏 global 缓存 closure；primitive wrapper 在
  parse 期合成并按 arity 使用 fixed lambda/case-lambda/rest+helper）；`apply`
  支持 closure/case-lambda/continuation；尾位置 direct call 使用 `tailcall`
  （slot 重叠走 temp staging），动态 closure 尾调用使用 `tailcall-app`
  （fixed/rest-arity 均复用 frame），尾位置 `apply` 使用 `tailcall-app-list`
  （rest 复用 list tail）；
- `equal?` 对 pair/vector/string/bytevector/record 结构递归（不处理环），数值
  按精确整数值比较；`eqv?` 对 fixnum/bignum 按数值比较，其余按 eq?；
- 标准库命名尽量对齐 Racket/Scheme（`pair?`、`cons`、`car`、`vector-ref`、
  `box`、`unbox`、`call-with-continuation-prompt` 等），但只实现 v1 子集。

---

## 5. 与 Racket 的明确偏离

| 维度 | Racket | 本项目 v1 |
|---|---|---|
| 数值塔 | fixnum/flonum/bignum/ratio/complex | fixnum+bignum 精确整数；无 flonum/ratio/complex |
| 参数/多值 | 变参、关键字、多值 | 已支持 fixed/rest arity、`case-lambda`、`apply`、一等 primitive 与 TCO；多值/关键字/optional 后续 |
| phase 表示 | 整数 phase | 命名 phase（`runtime`/`syntax`/…），语义隔离对齐 |
| core forms | `#%kernel` 多套 plain forms | 保留 13 个 language-facing core forms，不暴露 plain 层 |
| 模块语法 | `#lang` / `module` / 子模块 | `module` + 文件简写；v1 不做子模块/动态加载 |
| 运行时 | Chez/CS 运行时、大量 Racket 原语 | 自研 Racket 风格语言核心 + Chez 风格 runtime；只实现 v1 原语 |
| continuation | prompt/tags/composable/`call/cc`/marks/winders 完整语义 | 有界 prompt/abort/composable/`call/cc`/`call/ec`、marks 与 dynamic-wind 正常/转移路径已实现；one-shot 优化、整栈 capture、多进程后续 |
| hash 表 | immutable/mutable、weak/ephemeron、custom/custom equal、序列 API | mutable/immutable、strong、equal?/eqv?/eq? 基础 API |

---

## 6. 不变量（语言核心）

| ID | 不变量 |
|---|---|
| SC-S1 | 编译器只认识 §2 的 core forms、模块协议和展开后的 core-expr；语法糖全部在 prelude 宏中 |
| SC-S2 | reader/宏前端沿用 Racket 风格 scope/hygiene/phase 语义；value/type/label 绑定由 scheme declare 建立 |
| SC-S3 | 模块 letrec：名字在 RHS/body 展开前全部可见；初始化按源码顺序 |
| SC-S4 | parse 之后无 scope，core-expr 只含已解析 key；lower 之后无语言形式 |
| SC-S5 | 语言核心与 rt frontend 隔离；scheme 语法/特性不反向进入 rt |
| SC-S6 | 控制语义以 `scheme-control.md` 的 Racket prompt/delimited 模型为准，core forms 不内建 `call/cc` 等控制糖 |
| SC-S7 | 所有阶段数据为可打印 s-exp；诊断/顺序/确定性规则与 rt 相同 |
