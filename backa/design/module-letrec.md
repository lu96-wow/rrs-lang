# 模块局部名字：letrec 环境

> 状态：设计约束 + 当前实现说明。
> 目标：module 内名字只跟环境有关，跟源码位置无关。
> 职责边界：宏前端只负责宏/phase 名字；语言核心（rt）负责 value/type/label 名字。
> 两者共享 `common/scope` 的 scope/hname 规则，但各自维护自己的 defined-table。

## 1. 规则

### 宏前端负责的 letrec

宏前端的 module 环境在展开 body 之前建立：

```text
#%define-syntaxes / define-syntax
begin-for-syntax 里的 phase 定义
宏转换器（transformer）
```

因此：

- 宏可以在定义之前使用；
- 宏 transformer 的 RHS 可以引用后面的宏；
- 多个 `begin-for-syntax` 属于同一个 phase body；
- 名字冲突仍然默认报错，显式 `(replace ...)` 才能替换。

### 语言核心负责的 letrec

语言级定义不在宏前端安装 value/type/label binding；宏前端把它们作为
language-facing syntax 保留下来。rt `declare` 在自己的 environment pass 中建立：

```text
struct / layout-struct      -> type space
define-var / define-fun    -> value space
lambda-ptr 声明糖          -> value space
require/provide/replace    -> rt 自己解析 value/type/label 投影
```

因此：

- 变量/函数/类型可以前向引用；
- 函数初始化和模块 global 初始化仍按源码顺序执行；
- 名字冲突默认报错；`(replace ...)` 是唯一覆盖方式（宏投影已实现；
  rt declare 的 value/type/label replace 仍待补齐，见 `rt-syntax.md §10`）。

这不等同于“初始化顺序无关”。letrec 只保证名字先存在；RHS 求值时仍然有初始化顺序：

```scheme
(begin-for-syntax
  (define a b)   ; b 的 binding 已存在，但值还没初始化 -> 报错
  (define b 2))
```

rt 的 block 级变量 `define`（内部归一为 `define-var`）也采用同样的 block letrec scope：名字在整个 block
预先可见，initializer 在声明位置执行。

## 2. 环境 pass

### 宏前端

`macro/module-expand.rkt` 在展开 body 前先做宏/phase 环境 pass：

```text
body forms
  -> 收集 require / provide / replace / #%define-syntaxes / define-syntax
     / begin-for-syntax
  -> assign macro identities（scope/hname）
  -> 安装 macro / phase binding
  -> 求值 phase 定义
  -> 求值宏 transformer
  -> 再展开 body
```

语言级 `#%define-values` / `define-var` / `define-fun` / `struct` 对该 pass 仍是
opaque 或保留形式，不安装 value/type binding。

### rt `declare`

`lang/rt/declare.rkt` 消费一个 `macro-module` 的 language-facing syntax：

```text
forms
  -> 收集 module 级 function headers / variable decls / type forms / provide
  -> 为 value/type 名字分配 rt hname（value 与 type 分开）
  -> 按依赖顺序解析 struct/layout-struct 并计算布局
  -> 安装全部函数/变量/类型 binding（letrec，body 解析前名字已存在）
  -> 解析 provide 投影 -> rt-declarations（含 exports/structs/funs/globals）
```

parse 通过 `rt-declarations` 和 scope binding 解析引用；parse 之后不再有 scope。

## 3. 宏前向引用

宏定义在环境 pass 中先安装为 placeholder transformer：

```text
binding payload = (hname . placeholder-proc)
```

placeholder 第一次被调用时 force 真正的 transformer：

```text
force:
  expand-phase RHS
  evaluate-phase RHS
  用真正 procedure 替换 placeholder binding
  写入 phase-store
```

因此：

- body 中先使用后定义的宏可以工作；
- 宏 RHS 里引用后面的宏也会 force 对方；
- 互相依赖的宏形成初始化环时报告错误。

环境 pass 结束时会把所有 prepared macro 都 force 一遍，所以未使用的宏定义错误
也会在模块展开期暴露。

## 4. phase body

所有 `begin-for-syntax` 定义被收集成一个 `phase-items` 列表：

```text
items : (list (id rhs hname))，source order
```

先安装全部 phase binding，再按 source order 求值 RHS，共用一个 `eval-frame`：

```text
for item in items:
  rhs* = expand-phase rhs
  v    = evaluate-phase rhs*
  frame[hname-id] = v
```

这样跨 `begin-for-syntax` 的前向引用在“调用发生在初始化之后”时成立。
phase 是命名 symbol（`runtime` / `syntax` / named-symbol），不是整数。

## 5. language consumer 的责任（rt 已实现）

通用宏前端只认识：

```text
#%define-values
#%define-syntaxes
begin-for-syntax
```

`define-var` / `define-fun` / `struct` / `layout-struct` 仍是 opaque。
语言 consumer 如果也要 letrec 语义，必须在自己的 environment pass 里：

1. 收集所有模块级定义；
2. 为名字生成 identity（`common/scope` 的 hname/defined-sym 规则）；
3. 在解析 RHS/body 前安装 binding；
4. 再进入自己的 parse/check/storage/lower。

这正是 rt `declare` 所做的实现；多模块 value/type 自动投影与 runtime 拓扑
顺序已由 `lang/rt/imports.rkt` + `lang/rt/program.rkt` 接入（见 `rt-frontend.md §7`）。

## 6. 测试

已覆盖：

- 宏使用在宏定义之前；
- 宏 RHS 引用后面的宏；
- 跨多个 `begin-for-syntax` 的 phase body；
- 本地冲突报错；
- `(replace ...)` 替换本地宏定义/宏导入；
- import/export selector 的裸名字组合；
- rt 模块 letrec 前向函数引用与单模块 `provide`（`tests/rt/frontend-test.rkt`）；
- rt 顺序 `let` 不允许前向/自引用（与 module/block letrec 对比）。

## 7. 不变量

1. 宏前端在展开 body 前，module 内所有宏/phase 定义的 binding 已经存在。
2. rt declare 在解析 body 前，module 内所有 value/type 绑定的 binding 已经存在。
3. 宏前端不安装 value/type/label binding；语言 consumer 不重复实现宏/phase 身份。
4. 宏 binding 和 transformer 值分离；placeholder 只是初始化顺序机制。
5. 替换必须同时更新 scope 表、definitions、bindings、import/export 数据。
6. 冲突默认是错误，不按源码位置静默覆盖。
7. 宏前端和 rt 共享 scope/hname 规则，但不共享 binding 数据。
