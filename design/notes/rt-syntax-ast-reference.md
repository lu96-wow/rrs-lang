# rt 语法 / asm 约束 / AST 参考

> 目的：把当前 `rt` 的表面语法、绑定/类型/控制约束、`asm` 约束，以及从
> surface datum 到 `rt core-expr`、`flow-core`、`BIR`、`vasm` 的 AST 形状放到一张图里，
> 作为改语法时的检查表。
>
> 本文以**当前代码**为准，同时标注与 `design/stable/` 目标的差异。
> 规范来源仍是 `01` / `07` / `08` / `11` / `12` / `13`，本文只做交叉索引和实现状态盘点。

## 0. 状态标记

| 标记 | 含义 |
|---|---|
| ✅ | 当前代码已实现并有测试路径 |
| ⚠ | 部分实现，或只实现了文档的一个子集 |
| ✘ | 文档已写，但代码没有对应路径；或实现与文档冲突 |
| ❓ | 文档本身未定义，改语法前需要先决定 |

---

## 1. 分层与唯一事实来源

```text
text
  │ syntax/reader                 datum / srcloc
  ▼
surface datum
  │ modules/scan + modules/graph  顶层协议形式、require 图、layout module
  ▼
rt surface forms
  │ rt/scope                      类型、函数签名、全局/局部 letrec 绑定
  │ rt/parse                      surface → rt core-expr
  ▼
rt core-expr (AST)                common/key、type、frame
  │ rt/typecheck                  IntVar/join、字段/下标/调用检查
  ▼
typed rt core-expr
  │ rt/flow                       ANF + 基本块 + 终结指令
  │ rt/core-cfg                   可达性、定值、全路径返回、不可达裁剪
  ▼
flow-core
  │ bir/lower-rt                  槽、label、BIR block
  ▼
BIR
  │ bir/slot-regs                 全函数 BIR 槽寄存器分配、call spill/reload
  │ vasm/                          i-asm -> asm-region 接入
  │ asm-region/                    region 局部 liveness / 图着色
  ▼
BIR + 已分配 asm
  │ backend/emit                  RV64、段、code-desc/layout、flat 镜像
  ▼
image
```

| 层 | 主要文件 | 数据结构 |
|---|---|---|
| reader | `compiler/syntax/reader.rkt` | syntax / datum |
| 模块协议 | `compiler/modules/{scan,graph,require-spec,signature,layout-bind}.rkt` | datum、module-graph、signature |
| rt 绑定 | `compiler/rt/scope.rkt` | `var-binding` / `fun-info` / `type-env` / `local-scope` |
| rt surface→AST | `compiler/rt/parse.rkt` | `rt-module` + core-expr |
| 类型 | `compiler/rt/typecheck.rkt` | typed core-expr |
| ANF | `compiler/rt/flow.rkt` | `flow-code` / `f-block` |
| core CFG 分析 | `compiler/rt/core-cfg.rkt` | 派生分析，不改变 AST |
| BIR | `compiler/common/bir.rkt`、`compiler/bir/lower-rt.rkt` | `bir-code` / `bir-block` |
| BIR RA | `compiler/bir/slot-regs.rkt` | `bir-code.regs : slot → preg` |
| asm | `compiler/vasm/*` | `vreg` / `vbind` / `vblock` |
| 后端 | `compiler/backend/{effects,emit}.rkt` | native 指令、section、image |
| layout | `compiler/layout/*` | region / section / symbol / bind |

**关键边界**

- `rt/parse.rkt` 直接消费 datum，不经过 `scheme` 的 expander；`rt` 没有用户宏。
- `rt/scope.rkt` 负责“名字先于表达式”，`parse` 不再做模块第一遍登记。
- `typecheck` 之后类型字段必须填满；`flow` 之后不再有表达式树的递归执行语义。
- `core-cfg` 是派生分析；`BIR` 是跨 profile 的规范低层 AST（**R13**）。
- `vasm` 不是第三层 CFG；`asm` 内部是静态直线块。

---

## 2. 文本与程序外形

### 2.1 reader

- 当前 `rt` 的 reader 是项目自己的 `syntax/reader.rkt`；CLI 也用它读文件。
- 支持 proper / improper list、vector、bytevector、quote 糖、注释、精确 srcloc。
- `rt` 的 surface 本身是 **datum**：`parse-rt-program` 只匹配：
  ```scheme
  (module <path> rt <body> ...)
  ```
- `<path>` 可以是 symbol 或 symbol list；`rt/parse.rkt` 会规范成 list，但模块图用原
  path 作 hash key。改 path 语法时要同时看 `modules/graph.rkt` 与 `driver/program.rkt`。

### 2.2 程序

```text
program := module+
module  := (module path lang form ...)
path    := symbol | (symbol ...)
lang    := rt | layout | scheme        ; rt 入口只接受 rt
```

- 当前 `rt` 支持多 module 整程序编译；单 module 的 `--emit` 路径只走 `rt-compile.rkt`。
- 一个程序可以没有 `layout` module；有则至多一个（`modules/graph.rkt`）。
  文档目标是“恰好一个”，当前实现是“0 或 1”，见 §12。
- 运行期 module 的 path 必须唯一；`layout` module 不参与 require 图。
  当前 `modules/graph.rkt` 只检查运行期 module 的 path 重复，没有检查 layout path
  与运行期 path 是否碰撞。

---

## 3. 模块协议形式

### 3.1 顶层扫描

`modules/scan.rkt`：

1. 先把 module body 顶层的 `begin` 递归展平；
2. 再识别 `(require ...)` / `(provide ...)` / `(layout-bind ...)`；
3. 其余形式按源码序进入 module body。

因此这三种协议形式可以出现在 module 顶层任意位置。它们不是表达式 core form。

> `override` **没有实现**：`scan-module` 不识别它，最终会落到 `rt/scope` 的
> “unsupported module-level form”。见 §12。

### 3.2 `require`

```text
require-spec := path
              | (rename-in path [old new] ...)
              | (prefix-in prefix require-spec)
              | (only-in path name-spec ...)
              | (except-in path name-spec ...)

name-spec := id | (value id) | (type id) | (macro id)
             ; 解析器接受三种选择器，但当前签名只装 variable/procedure
```

- 文档要求同 profile（**MO9**）：`rt` 只能 require `rt`。当前 `modules/graph.rkt`
  没有显式 profile 检查，跨 profile 依赖通常会在后续 `rt/parse` / 签名阶段失败。
- 导入是**别名**：本地名解析到提供者的原始 `var-binding` / `fun-info`，
  不产生新槽、不复制 code。
- 同一本地名来自不同绑定 ⇒ 错误；未匹配的 rename/only/except ⇒ 错误。
- 类型/macro 跨模块导入当前未实现；签名只有 `(cons 'variable …)` /
  `(cons 'procedure …)`。

### 3.3 `provide`

```text
provide-spec := name-spec
              | (rename-out [old new] ...)
              | (prefix-out prefix provide-spec ...)
              | (except-out provide-spec name-spec ...)
              | (all-defined-out)
              | (all-from-out path ...)
```

- 裸 `id` 导出该名字存在的所有空间；`(value id)` 只导出 value 空间。
- `(type id)` / `(macro id)` 在当前 `parse-provide-spec` 中会落到 unsupported 分支。
- 导出名冲突（同一空间指向不同绑定）⇒ 错误；未定义名字被 provide ⇒ 错误。
- `all-defined-out` 只含本模块自己定义的 global/function；`all-from-out` 只含导入。

### 3.4 `layout-bind`

```scheme
(layout-bind <id> <layout-symbol>)
```

- `<id>` 必须是**本模块自己定义**的 value/procedure；不能是 import / local / type / macro。
- `<layout-symbol>` 是字面 symbol，不参与 scope 解析。
- 链接侧还要求：目标是显式 `symbol`，不是自动符号；一对一；kind/flags/size/align 匹配。
- 当前 v1 只支持 **变量** 的 layout-bind；`procedure` 明确报未实现。
- `mmio` 目标必须是无 init、raw、非 `val` 的变量。

### 3.5 `layout` module

```text
layout-form := (region name option ...)
             | (place module-path section-kind region-name option ...)
             | (symbol name location option ...)

option    := (base mexpr) | (after region) | (align mexpr) | (size mexpr)
           | (flags flag ...) | (at mexpr) | (region r) | (offset mexpr) | (kind k)

mexpr     := integer | symbol
           | (addr s) | (end s) | (size s) | (align s)
           | (+ e ...) | (- e ...) | (* e e) | (div e e) | (mod e e)
           | (align-up e e) | (align-down e e) | (min e ...) | (max e ...)
```

当前 `layout/elaborate.rkt` 实际支持：

- `region` 的 `(base …)` / `(after …)` / `(align …)` / `(size …)` / `(flags …)`；
- `symbol` 的 `(at e)` / `(region r)(offset e)` / `(region r)(size e)`，
  以及 `size/align/kind/flags`；
- `place` **只支持无 option 的形式**；`(size)/(at)/(align)` 明确报
  “not implemented yet”；
- 默认 placement：未显式 place 的 `(module, kind)` 按 module 顺序进入同名 region；
- 自动符号：`r`、`r-end`、`r-size`、`r-align`、`m/s`、`m/s-end`、`m/s-size`、
  `m/s-align`。

`layout` module 当前**没有**经过 expander，也没有展平顶层 `begin`；只扫描
`region/place/symbol`，其它形式静默忽略。文档中“layout 可以用宏 / begin”未实现。

---

## 4. rt 表面语法

### 4.1 总语法

```text
module-form := (require ...) | (provide ...) | (layout-bind id sym)
             | type-def
             | define-var | define-fun | define
             | expr

type-def    := (struct S ((field τ) ...))
             | (layout-struct S (size n) (align n) ((field τ off) ...))

define-var  := (define-var (τ name))
             | (define-var (τ name) expr)

define-fun  := (define-fun f ((τ x) ...) τ body ...)

define      := (define (τ name) [init])                 ; 变量
             | (define (f (τ x) ...) τ body ...)       ; 函数
             | (define f (lambda ((τ x) ...) τ body ...))

body        := module-form / expr（函数体内）
```

### 4.2 表达式语法

```text
expr := integer | boolean | id

      | (if expr expr expr)                  ; else 必需
      | (when expr expr expr*)               ; 至少一个 body
      | (while expr expr*)
      | (begin expr*)
      | (let (( (τ id) expr ) ...) expr*)
      | (set! lvalue expr)
      | (return) | (return expr)

      | (f expr*)                            ; 静态函数调用
      | (prim expr*)                         ; 原语调用

      | (lambda-ptr f)                       ; f 是静态 define-fun
      | (lambda-ptr-call expr expr*)

      | (get-addr id)
      | (field-ref expr τ field) | (field-addr expr τ field)
      | (index-ref expr (array τ n) expr) | (index-addr expr (array τ n) expr)
      | (sizeof τ) | (alignof τ) | (offsetof τ field) | (array-bytes τ)

      | (load τ expr expr)                   ; (load τ p off)
      | (store τ expr expr expr)             ; (store τ p off v)
      | (truncate τ expr) | (zext τ expr) | (sext τ expr) | (bitcast τ expr)
      | (ptr->b64 expr) | (b64->ptr expr)
      | (make-foreign expr) | (foreign? expr) | (foreign-ptr expr) | (value-tag expr)

      | (object-as-layout expr τ) | (layout-as-object expr τ)
      | (unsafe-borrow expr)

      | (layout-addr sym) | (layout-size sym) | (layout-align sym)
      | (asm (bind ...) (effects ...) instr ...)

lvalue := id | (field-ref expr τ field) | (index-ref expr (array τ n) expr)
```

**不在 rt 语法里**

- `lambda` 不能作为一般表达式；只能出现在 `(define f (lambda ...))` 的 RHS。
- 没有闭包、box、capture/prompt、`apply`、变参。
- 没有字符串/字符字面量的 parse 路径（reader 能读，`rt/parse` 只接受整数/布尔）。
- 没有 `define` 变量糖；没有裸 `(τ x)` 声明。
- `trap` 不是 surface 特殊形式；语言层的 `trap` 是 `runtime/rt/rt.rt` 里的普通函数。
- 没有 `layout-end`，虽然 `11` 文档提到它。

### 4.3 各种形式的约束和落点

| 形式 | 位置/绑定 | 类型/语义 | 当前状态 |
|---|---|---|---|
| `define-var` | 模块体或 block 顶层；同一 block 内名字先全部绑定 | 声明 τ；init 可省；init 类型必须等于 τ；未初始化读取由 core CFG 检查 | ✅ |
| `define-fun` | 只能模块级 | 静态函数；签名含形参/返回；函数名不是一等值 | ✅ |
| `define` | 模块级/块顶层声明位置 | 自动归一为 `define-var`（变量）或 `define-fun`（函数）；块内只能是变量 | ✅ |
| `struct` | 模块级 | 自动布局；字段可以是标量/ptr/lambda-ptr/嵌套 struct/array；禁止 `val`（当前未在声明处完整检查） | ⚠ |
| `layout-struct` | 模块级 | 显式 size/align/field offset；校验对齐/重叠/容量 | ✅ |
| `let` | 表达式或 block | 不是 lambda 糖；新增局部定义区；letrec 绑定、init 源码序 | ✅ |
| `begin` | 表达式/block | 块；块顶层 `define-var` 构成定义区，不要求连续 | ✅ |
| `if` | 表达式/尾位置 | test bool；三支必需；`join(then, else)` | ✅ |
| `cond` | 表达式/尾位置 | rt prelude 宏；展开为嵌套 `if`；test bool；支持 `else` / test-only / `=>`(lambda-ptr) | ✅ |
| `when` | 语句 | test bool；body 是块；结果恒 `void` | ✅ |
| `while` | 语句 | test bool；结果 `void`；不是尾位置 | ✅ |
| `return` | 任意语句位置 | 从最内层 `define-fun` 返回；`if/when/begin/while` 不捕获 | ✅ |
| `set!` | 语句 | 左值变量/field-ref/index-ref；类型由声明决定 | ✅ |
| 静态调用 `(f ...)` | 表达式 | `f` 必须是本模块或 require 的 `define-fun`；arity/类型逐一匹配 | ✅ |
| `lambda-ptr` | 表达式 | `f` 必须是静态函数；结果 `(lambda-ptr (τ...) τ)`，存 `code-desc` 地址 | ✅ |
| `lambda-ptr-call` | 表达式/尾位置 | `fp` 必须是 lambda-ptr；尾位置是间接尾调用 | ✅ |
| `field-ref` | 表达式/左值 | base 必须 `ptr`；结果只能是标量/ptr/lambda-ptr；聚合字段用 `field-addr` | ✅ |
| `field-addr` | 表达式 | base `ptr`；结果 `ptr` | ✅ |
| `index-ref` | 表达式/左值 | base `ptr`；`(array τ n)`；下标 `b64`；聚合元素用 `index-addr` | ✅ |
| `index-addr` | 表达式 | 同上，结果 `ptr` | ✅ |
| `get-addr` | 表达式 | 只接受变量名；结果 `ptr`；局部取帧地址，全局取符号地址 | ✅ |
| `sizeof/alignof/array-bytes` | 表达式 | 编译期常量，结果 `b64`；`array-bytes` 实际就是 `type-size` | ✅ |
| `offsetof` | 表达式 | 字段必须存在，结果 `b64` | ✅ |
| `load/store` | 表达式 | 第一参数是类型；只允许 scalar/ptr/lambda-ptr；off 是 `b64` | ✅ |
| 转换 | 表达式 | `truncate/zext/sext/bitcast` 第一参数是目标类型；`ptr->b64/b64->ptr` | ✅ |
| 跨界 | 表达式 | `make-foreign : ptr→val`、`foreign-ptr : val→ptr`、`value-tag : val→b8`、`foreign? : val→bool` | ⚠ |
| `object-as-layout/layout-as-object` | 表达式 | 当前都只做 `mov`，typecheck 都返回 `ptr`；语义未定 | ❓/⚠ |
| `layout-addr/size/align` | 表达式 | parse 产生 `(layout-ref name field)`；当前 lower 只取 name，size/align 字段被丢掉 | ✘ |
| `asm` | 表达式 | 静态直线块；结果类型取第一个 out/inout | ⚠ |
| `trap` | — | 文档曾有 surface 形式；当前由 runtime 库函数提供 | ✘/文档冲突 |

### 4.4 原语表（`rt/prims.rkt`）

| 类别 | 原语 | 类型规则 |
|---|---|---|
| 算术 | `+ - * / rem` | 两操作数同整数类型，结果同类型；`/` 整除；溢出回绕 |
| 一元 | `neg bnot` | 同类型 |
| 位 | `band bor bxor` | 两操作数同类型 |
| 移位 | `shl shr sar` | 左 `τ`，右 `b64`；结果 `τ` |
| 比较 | `= != < <= > >=` | 同类型（整数或 ptr），结果 `bool` |
| 布尔 | `land lor lnot` | `bool` |
| 指针算术 | `ptr-add ptr-sub` | `ptr` + `b64` → `ptr`；`ptr-diff` → `s64` |
| 指针 | `ptr-null : ptr`、`ptr-null? : ptr→bool` | |
| 内存 | `load/store` | 见 §4.3 |
| 地址/布局 | `get-addr sizeof alignof offsetof array-bytes` | |
| 转换 | `truncate zext sext bitcast ptr->b64 b64->ptr` | 不隐式插入 |
| 跨界 | `make-foreign foreign? foreign-ptr value-tag unsafe-borrow object-as-layout layout-as-object` | |

> 注意：`prim-app-expr` 的 `rands` 不只是表达式：类型实参 `τ`、字段名 symbol
> 也直接放在 `rands` 里，`flow`/`lower` 会跳过 `type?` / `symbol?` 的项。
> 这是当前 AST 的“元参数混入”，改语法时要么保留这个约定，要么显式拆出 `type-args`。

### 4.5 声明位置 vs 表达式位置

- 类型名不占 value 命名空间；`(τ name)` 只在声明位置是声明。
- 表达式位置的 `(τ x)` 没有特殊语义；当前 parse 会把它当作普通调用或未知函数报错。
- **是否声明位置由模块体/块顶层扫描决定，不由宏模式决定**。

---

## 5. 类型

### 5.1 类型表达式

```text
τ := b8 | b16 | b32 | b64
   | s8 | s16 | s32 | s64
   | ptr | val | bool | void | never
   | (lambda-ptr (τ ...) τ)
   | (struct S)
   | (array τ n)
```

- `(array τ n)` 的 `n` 必须是字面非负整数。文档限制元素只能是标量/ptr；
  当前 `make-array-type` 未在声明处拒绝 struct/array/val 元素。
- `(lambda-ptr ...)` 是独立 raw 8B 类型，不能与 `b64`/`ptr` 隐式互转。
- 内置类型在 `type-env` 中；用户 struct 在模块类型表中。
- 当前 `make-struct-type` 的 type label chain 是 `(path S)`，**不是**模块 path + S；
  跨模块同名 struct 会碰撞。文档目标是 `(path <module> S)`，见 §12。

### 5.2 类型规则

- 整数字面量：`IntVar`；由上下文统一，未约束默认 `s64`。
- 不做整数提升、不混合符号、不混合宽度；不做隐式转换。
- `if`：`test : bool`；`type = join(then, else)`；两支必须一致。
- `never` 吸收：`join(τ, never) = τ`。
- `return`：有值必须等于函数返回类型；无值要求返回类型 `void`。
- `call`：实参类型必须逐一等于形参类型；结果 = 返回类型。
- `lambda-ptr-call`：目标必须是 lambda-ptr；实参逐一匹配；结果 = 签名返回类型。
- `asm`：结果类型取第一个 `out`/`inout` 的类型；没有则 `void`。
- `set!`：RHS 类型必须等于左值声明类型；结果 `void`。
- `when/while/set!/store` 等语句结果 `void`；`void` 不能存储/作操作数。
- `val` 的限制（**R4**）：只能赋值/传参/返回/`value-tag`/无分配区借用；
  禁止算术、比较、字段访问、作为 struct 字段或 array 元素。
  当前 typecheck **没有完整前移这些检查**，见 §12。

### 5.3 槽分类

- `val` → value 区，GC 扫描。
- `ptr`、`lambda-ptr`、整数、`bool`、struct、array → raw 区，不扫描。
- `void`/`never` 不占语义槽；实现里给临时槽让 IR 形状统一。
- raw 区内所有槽（标量/ptr/bool/聚合）按真实 `size`/`align` 放置；frame-size 16 对齐。
- BIR 值仍是 64 位规范值：`slot-load` 按类型扩展，`slot-store` 按类型截断（`0018`）。
- `bool` 是 1 字节存储，load `lbu` + `andi 1`，store `sb`。

---

## 6. 绑定、作用域与初始化

### 6.1 模块级

1. **类型名**：先收集所有 `struct`/`layout-struct` 名字，再按依赖解析布局；
   允许类型前向引用；禁止递归定义（当前会报 unresolved/recursive）。
2. **函数签名与全局变量**：先登记，允许前向引用。
3. **require 导入**：在 parse 之前安装为别名。
4. 名字冲突：
   - 函数名不能与类型名冲突；
   - 同一模块内 global/function 不能同名；
   - 同一类型名不能重复；
   - 导入名与本地定义同名同空间 ⇒ 错误。
5. 模块级 `define-var` 的 initializer 当前只允许字面量或 `(lambda-ptr f)`；
   `rt-module.inits` 恒为空，`rt.__init` 尚未实现。

### 6.2 局部

- 函数体、`begin`、`when` body、`while` body、`let` 都 push 新 local frame。
- 一个 block 顶层的所有 `define-var` **先全部绑定**（letrec 语义），
  然后 initializer 按源码顺序在声明位置执行。
- 声明前允许 `set!`；读取未初始化变量由 core CFG 的定值分析报错。
- 嵌套 block 可以遮蔽外层；同一 frame 内重复绑定报错。
- `let` 的绑定也是 letrec；initializer 仍按源码顺序执行。

### 6.3 初始化顺序

- 模块内：源码顺序。
- 模块间：拓扑序（provider 先于 dependent），同层按源码顺序。
- 不做依赖排序。
- 全局变量跨函数读写按 C 语义，编译器只做顺序检查，不做跨过程分析。
- `layout-bind` 到 `mmio` 的变量视为外部初始化，可无 init。

### 6.4 定值分析（core CFG）

```text
IN[b]  = ⋂ IN[pred]           ; 入口 = ∅
OUT[b] = IN[b] ∪ defs(b)
读 key 要求 key ∈ IN[b]
while：IN[body] = IN[while] 头，回代求定点
return/trap：终止路径，不贡献后继
```

- `define-var` 无 init 只分配槽，不构成定值。
- `when` 只有 true 分支定值；`if` 两支都定值才在汇合后定值。
- `while` 体不保证循环后定值。
- `get-addr x` 不读取 x 的存储值，所以未初始化变量也可以取址。
- 不可达代码保留语义检查，但在 `core-prune-unreachable` 后不进入 BIR。

---

## 7. 控制、返回与尾位置

### 7.1 返回

- 显式 `(return)` / `(return e)`。
- 函数体最后一个表达式是隐式尾返回。
- `begin`/`let` 的最后一个表达式、`if` 的两个分支是尾位置。
- `while` 不传播尾位置；非 void 函数以 `while` 结束时没有返回路径。
- 非 void 函数的尾位置表达式类型必须等于返回类型或是 `never`。
- `never` 函数尾位置落空时，flow 生成不可达 trap 以便通过 CFG。

### 7.2 尾调用

- 尾位置的 `call` → `f-tailcall`。
- `return` 的值位置是 `call` → `f-tailcall`。
- 尾位置的 `lambda-ptr-call` → `f-tailcall-ptr`。
- BIR 对应 `i-tailcall` / `i-tailcall-ptr`。
- 静态尾调用要求目标帧大小 ≤ 当前帧大小（backend `emit-tailcall` 检查）。
- 间接尾调用目标帧更大时退化为普通 call + return，语义仍是尾调用。

### 7.3 CFG 物理约束

- 每个 flow block 都有显式终结指令：`jump` / `branch` / `return` / `trap` /
  `tailcall` / `tailcall-ptr`；不存在 fallthrough term。
- `branch` 的 then 必须**紧接在本块之后**；BIR 用 fallthrough 表示 then。
- `core-check-structure!` 和 `bir-cfg` 都校验这个物理顺序。
- `return`/`trap`/`tailcall` 没有后继；不可达块裁剪后再 lower。

---

## 8. `asm` 设计约束

### 8.1 表面语法

```scheme
(asm
  (bind ((in    rt-var vreg)
         (out   rt-var vreg)
         (inout rt-var vreg)
         (temp  vreg (τ))))
  (effects :memory-read :memory-write :memory :trap
           :csr-read :csr-write :csr)                 ; 可为空
  instr ...)
```

- `bind` 必须是第二个元素，`effects` 必须是第三个元素；顺序固定。
- `in/out/inout` 只写 rt 变量名；vreg 类型从变量声明推断，不重复写 `(τ x)`。
- vreg 名不得与物理寄存器同名；指令操作数只写 vreg。物理寄存器只能在 `fixed-reg` 声明里出现。
- `temp` 没有 rt 绑定，类型必须显式写成 `(temp v (τ))`。
- `in/out/inout` 可以引用局部、本模块全局、require 导入、layout-bind 变量。
- 全局访问在 lower 时变成 asm 前的 load / asm 后的 store。
- `temp` 只存在于 vreg/寄存器层，不映射到外部变量。

### 8.2 bind 语义

| mode | 入口 | 出口 | BIR use/def | 备注 |
|---|---|---|---|---|
| `in` | 从 rt 槽 load 到 vreg | 不写回 | use | 读取 |
| `out` | 不 load | vreg 写回 rt 槽 | def | 块内必须被写 |
| `inout` | load | 写回 | use + def | 块内必须被写 |
| `temp` | 不 load | 不写回 | 无 | 只在 asm/vreg 层 |

- 同一 asm 块内 vreg 名不能重复。
- 每个 vreg 首次使用前必须已定义：
  - `in`/`inout` 在块入口算已定义；
  - 前一条指令写算已定义；
  - `fixed-reg` 让 vreg 在入口即拥有物理寄存器当前值。
- `out`/`inout` 在块尾必须已赋值。
- vreg 是 **region 级身份**：一个 `(asm ...)` 内独立；不同 region 不共享 vreg。
- `temp` 只在当前 region 内存在；不能跨 asm 块携带值。
- 跨 region 的值必须走 rt 槽 / `let` 变量。
- fixed vreg 默认 live 到 region 结束，不分析最后使用点。

### 8.3 直线块约束

`vasm/validate.rkt` 禁止：

```text
b j beq bne blt bge bltu bgeu beqz bnez blez bgez bltz bgtz
jal jalr jr call ret
```

即 asm 块内没有 label、branch、call、return。控制流只来自 BIR CFG。

另外：

- `la` 被 `backend/effects.rkt` 明确拒绝；取地址用 `get-addr` / `layout-addr` /
  `layout-bind`。
- 裸 label 或 `(label ...)` 没有 vasm 语义，会被 native 映射拒绝。
- `fence` / `ecall` / `ebreak` 允许。
- CSR / 块内 call 在文档中列为“后补”，当前没有专门校验或语法支持。

### 8.4 指令集

`backend/effects.rkt` 对 vasm 表面指令做两层处理：

1. 特殊重写：

```text
(move d s)          -> (add d s x0)
(li d imm)          -> (li d imm)
(shl d a b)         -> (sll d a b)
(shr d a b)         -> (srl d a b)
(sar d a b)         -> (sra d a b)
(cmp cc d a b)      -> eq/ne/lt/le/gt/ge 的 native 序列
(load size d addr off)  -> ld/lw/lh/lb（有符号）
(store size addr off s) -> sd/sw/sh/sb
(fixed-reg v p)     -> 伪指令，不发射
```

2. 其它指令原样交给 `riscv-compiler` 的 native 指令与
   `tools/instruction-effects`。

因此：

- 实际可接受的指令集合比文档的“最小指令集”更宽；最终由 native 编码器决定。
- `load`/`store` 的 `size` 只能是 `1/2/4/8`，必须与操作数宽度匹配。
- `cmp` 当前只支持 `eq/ne/lt/le/gt/ge`，且都是**有符号**比较；
  `ltu/geu` 等无符号 cc 在 vasm 表面没有实现。
- asm 的 `load/store` 与 rt surface 的 `(load τ ...)` 不是同一语法：
  asm 用字节宽度，rt 用类型。

### 8.5 effects

```text
:memory-read | :memory-write | :memory | :trap
:csr-read | :csr-write | :csr
```

- 文档要求“声明必须覆盖实际效果，编译器检查”。
- 当前实现已由 `0020` 落实：`vasm-instr-effects` 返回读写集合和实际效果标签，
  `validate-asm-block` 与 `(effects ...)` 比对。
- MEM/CSR 标签由 `backend/effects.rkt` 分类；`instruction-effects` 只提供寄存器
  与 CSR 读写，不含内存位置。
- A 扩展与 Zicsr 已接入；向量 V 仍待设计（`T5 §10`）。
- asm 指令操作数只允许 vreg；物理寄存器只在 `fixed-reg` 声明里出现。vreg 名不得与物理寄存器同名（`0020`）。
- `asm` 不是 safepoint（**R14**）；v1 asm 没有 call/alloc。

### 8.6 寄存器

固定角色（`13 §3`）：

| 物理 | 角色 |
|---|---|
| `s11` | `sfp` |
| `s10` | `ap` |
| `s9` | `lim` |
| `s8` | `slim` |
| `s7` | `seg` |
| `sp` / `ra` | 保留，不参与帧/调用 |
| `x0` | 零 |

BIR 槽 home 候选（`bir/slot-regs.rkt`）：

```text
s0 s1 a1 a2 a3 a4 a5 a6 a7 t4 t5
x8 x9 x11..x17 x29 x30
```

asm 自动分配候选（`asm-region`）：

```text
t0 t1 t2 a0 s2 s3 s4 s5 s6 t3
x5 x6 x7 x10 x18..x22 x28
```

- `fixed-reg` 把 vreg 钉到物理寄存器，约束只在本 asm region 内生效。
- 同一 asm region 内不得把两个 vreg 钉到同一 preg。
- fixed vreg 默认 live 到 region 结束；不分析 fixed 的最后使用点。
- asm region 之间不共享 vreg/temp/fixed，也不共享颜色保留。
- 当前 `fixed-reg` 没有强制“只允许 `13 §3` 表中的物理寄存器”；
  `sp`/`ra`/任意 preg 可能被接受，见 §12。
- vasm 不做 spill：没有颜色就直接报错。
- BIR 槽分配与 asm 的交互：
  - 槽有 home 寄存器时，vasm 把 bind 的 vreg 固定到同一 home；
  - `emit-asm` 对同寄存器的边界 load/store 可省略；
  - 如果同一 asm 块里已有显式 `fixed-reg`，或同一 preg 已被占用，
    某些 bind 会退回边界 load/store。

### 8.7 vreg liveness / 分配

`asm-region/analysis.rkt`：

- region 内直线 liveness；末尾 live 集合 = `out`/`inout` + 所有 fixed vreg。
- 每条指令的 `reads`/`writes` 与 `live-out` 形成团，建立干涉图。
- 指令写物理寄存器（clobber）时，对所有 live vreg 记录 forbidden。
- 不做函数级 merge：每个 region 独立。

`vasm/elaborate.rkt` 顺序：

```text
coalesce-asm-regs            ; out/inout + BIR home -> region fixed
  -> for each i-asm:
       i-asm->region
       -> validate-region
       -> region-liveness
       -> allocate-region
       -> rewrite vregs -> native
```

### 8.8 backend 发射

`backend/emit.rkt` 的 `emit-asm`：

```text
in/inout:  slot-load preg slot
instrs:    native 指令（fixed-reg 已移除）
out/inout: slot-store slot preg
```

- 如果槽有 home 且与 preg 相同，`slot-load/store` 返回空序列。
- asm 属于一个 BIR 基本块；BIR CFG 把整个 `i-asm` 当单个节点。
- `i-asm` 的 `bind` 在 lower 后是 `(preg mode slot type)`，`temp` 的 slot 为 `#f`。

---

## 9. AST 层

### 9.1 surface / datum

- 没有独立的 surface AST struct；`rt/parse.rkt` 直接匹配 datum。
- 因此新增语法通常要同时改：
  `rt/scope.rkt`（声明/名字）、`rt/parse.rkt`（表达式）、`rt/model.rkt`（节点）、
  `rt/typecheck.rkt`、`rt/flow.rkt`、`bir/lower-rt.rkt`。

### 9.2 `rt core-expr`（`compiler/rt/model.rkt`）

```racket
(rt-module path types structs inits defs exports)
(define-var-expr  type key init)
(define-fun-expr  type key formals ret body)
(assign-expr      type target rhs)
(if-expr          type test then else)
(when-expr        type test body)          ; body : (listof expr)，块
(while-expr       type test body)
(return-expr      type value)              ; value 可为 #f
(begin-expr       type exprs)              ; 块；块顶层 define-var 构成定义区
(call-expr        type target rands)       ; target = define-fun key
(lambda-ptr-expr  type target)             ; target = define-fun key
(call-ptr-expr    type target rands)
(prim-app-expr    type prim rands)         ; rands 可含 type / field symbol
(asm-expr         type bind effects instrs)
(trap-expr        type code)
(var-ref-expr     type key)
(void-expr        type)
(literal-expr     type datum)              ; 整数 / 布尔 / (layout-ref name field)
(field-ref-expr   type base struct field addr?)
(index-ref-expr   type base elem-type index addr?)
```

**字段约束**

- `type`：parse 置 `#f`，typecheck 必须填满。
- `key`：模块级是 `module-symbol`；局部是 `key`（fixnum/gensym）。
- `define-fun-expr.formals`：`(list (type key name))`。
- `assign-expr.target`：`var-ref-expr` / `field-ref-expr` / `index-ref-expr`。
- `when-expr.body` / `while-expr.body`：表达式列表，不是 `begin-expr`。
- `prim-app-expr.rands`：可能含 `type` struct、字段名 symbol、`layout-ref` datum；
  `flow`/`lower` 负责跳过或解释这些“元参数”。
- `asm-expr.bind`：`(list (vreg mode key type))`，`key` 对 temp 为 `#f`。
- `literal-expr.datum` 为 `(layout-ref name field)` 时，typecheck 给 `b64`；
  当前 lower 只看 `name`，`field` 被丢弃。

### 9.3 `flow-core`（`compiler/rt/flow.rkt`）

```racket
(flow-code formals ret blocks entry locals)
(f-block id stmts term)

(f-define key type init)        ; init : atom | #f
(f-set target value)
(f-eval expr dst)               ; dst : f-var | #f

(f-lvar key type)
(f-lfield base struct field)
(f-lindex base array idx)

(f-call type target rands)
(f-lambda-ptr type target)
(f-call-ptr type target rands)
(f-prim type prim rands)
(f-field type base struct field addr?)
(f-index type base array idx addr?)
(f-asm type bind effects instrs)

(f-var key type)
(f-lit datum type)
(f-void)

(f-jump id)
(f-branch cond then else)
(f-return value)                ; value : atom | #f
(f-trap code)
(f-tailcall type target rands)
(f-tailcall-ptr type target rands)
```

约束：

- 子表达式先 ANF 到 atom（`f-var`/`f-lit`/`f-void`），再进入语句/终结指令。
- 每个 block 必须有终结指令；没有 fallthrough term。
- `f-branch` 的 `then` 必须是物理上下一个 block。
- `f-return` 的值是 atom；`return` 后的代码进入不可达块。
- `f-tailcall` / `f-tailcall-ptr` 无后继。
- `f-asm` 保持 surface bind/effects/instrs，BIR 层再处理。

### 9.4 BIR（`compiler/common/bir.rkt`）

```racket
(bir-module path globals codes)
(bir-global label type init)
(bir-code label sym params layout entry blocks regs)
(bir-block label instrs term)
```

指令：

```text
(i-const dst op)              op : integer | label | (lambda-desc . chain) | (image …)
(i-mov dst src)
(i-binop op dst a b)          op : add/sub/and/or/xor/mul/div/rem/shl/shr/sar
(i-cmp cc dst a b)            cc : eq/ne/lt/le/gt/ge
(i-load type dst addr off)    off : integer | slot
(i-store type addr off src)
(i-addrof dst slot)
(i-addr dst base off)
(i-label id)
(i-jump id)
(i-brz a id)                  a == 0 → id
(i-brnz a id)
(i-call dst sym rands ret-id) dst : slot | #f
(i-call-ptr dst target rands ret-id)
(i-tailcall sym rands)
(i-tailcall-ptr target rands fallback-id ret-id)
(i-ret value)                 value : slot | #f
(i-alloc dst size)
(i-global-get dst label)
(i-global-set label src)
(i-trap code)
(i-asm bind effects instrs)
(i-spill slot) / (i-reload slot)
```

约束：

- BIR 是槽级、显式 blocks、有 label/branch；没有虚拟寄存器。
- `bir-code.regs : slot → preg` 是 BIR RA 的结果；`#f` 表示没有 home。
- 参数槽顺序即调用约定；`layout` 的 `param-slot[i]` 由 backend 使用。
- `i-call` 的结果按 C9 留在 `a0`；`dst` 由 lower 给出。
- `i-asm` 的 `bind` 在 vasm 后变为 `(preg mode slot type)`。
- `i-spill`/`i-reload` 是 RA 插入的帧槽访问，不改变语言语义。

### 9.5 vasm（`compiler/vasm/*`）

```racket
(vreg name type)
(vbind vreg mode source)       mode : in | out | inout | temp
                               source : BIR key | #f
(vinstr instr reads writes)
(vblock vregs binds effects instrs fixed)
```

- `vblock.vregs : hash name → vreg`
- `vblock.instrs`：已校验的直线指令，不含 `fixed-reg`
- `vblock.fixed : hash vreg-name → preg`
- `vinstr.reads` / `writes`：物理寄存器或 vreg 名；来自 `instruction-effects`
- `liveness`（`vasm/analysis.rkt`）：
  `live-in` / `live-out` / 干涉图 / forbidden / fixed

---

## 10. 改语法时的检查表

### 10.1 新增一个表达式形式

按顺序检查：

1. `compiler/rt/parse.rkt`：匹配形状，构造 core-expr。
2. `compiler/rt/model.rkt`：新增/复用节点；定义 `expr-type` / `set-expr-type`。
3. `compiler/rt/typecheck.rkt`：填类型、检查操作数、处理 `never`/`void`。
4. `compiler/rt/flow.rkt`：
   - 值位置：先 ANF 到 atom；
   - 控制形式：生成 block + 终结指令；
   - 尾位置：更新 `flow-tail`。
5. `compiler/rt/core-cfg.rkt`：uses/defs、终止性、定值、全路径返回。
6. `compiler/bir/lower-rt.rkt`：槽、label、`i-*` 指令。
7. `compiler/bir/slot-regs.rkt`：如果引入新的 use/def 形状，更新 use/def 分析。
8. `compiler/backend/emit.rkt`：native 发射；必要时更新 `effects.rkt`。
9. 若涉及 asm：`vasm/validate.rkt`、`analysis.rkt`、`elaborate.rkt`。
10. 测试：`compiler/tests/unit`、`integration`、`arch`、`e2e`；新增语法至少有一个
    `--emit` 层测试和一个 QEMU 用例（若可运行）。

### 10.2 新增一个声明形式

1. `compiler/modules/scan.rkt`：如果它是模块协议形式，先在顶层识别。
2. `compiler/modules/graph.rkt` / `require-spec.rkt`：如果影响依赖图。
3. `compiler/rt/scope.rkt`：
   - 类型声明：加入 `type-forms` / `resolve-type-forms`；
   - 变量/函数：加入 `build-module-scope` 的登记分支；
   - 局部声明：`parse-block` / `parse-let` 的 `decl-form?`。
4. `compiler/rt/parse.rkt`：把声明转成 core-expr。
5. `compiler/driver/program.rkt`：如果影响 module analysis / layout-bind。
6. `compiler/layout/elaborate.rkt`：如果它产生布局请求或改变 section。
7. 测试：名字前向引用、重复定义、初始化顺序、不可达/未初始化。

### 10.3 新增一个 `asm` 指令

1. `compiler/backend/effects.rkt`：
   - 若是 vasm 表面指令，加入 `vasm-instr->native` 与 `vasm-instr-effects`；
   - 若直接透传 native，确认 `instruction-effects` 能处理。
2. `compiler/vasm/validate.rkt`：如果它影响定值/写集合/禁止控制流。
3. `compiler/vasm/analysis.rkt`：如果读写集合不是由 effects 自动得到。
4. `compiler/backend/emit.rkt`：如果 native 形式需要特殊发射。
5. `compiler/rt/parse.rkt`：asm 指令本身**不解析**，保持 datum；不需要改 parse，
   除非指令需要新的 bind 形状。
6. 测试：非法控制流、读写未定义、fixed-reg 冲突、寄存器不足。

### 10.4 改 `asm` bind 语法

同时改：

- `rt/parse.rkt` 的 `parse-asm-bind` / `asm-bind-spec->raw`
- `bir/lower-rt.rkt` 的 `rewrite-asm-bind`
- `vasm/validate.rkt` 的 bind 校验
- `vasm/elaborate.rkt` 的 `coalesced-vregs` / `merge-vregs`
- `bir/bir-cfg.rkt` / `bir/slot-regs.rkt` 的 asm use/def
- `backend/emit.rkt` 的 `emit-asm`

---

## 11. 不建议在语法层做的事

- 不要在 `rt/parse` 里为 `let` 生成 lambda 应用：`rt` 没有闭包，会捕获外层帧。
- 不要让 `asm` 生成 BIR label/branch：`asm` 是直线块，控制流只能来自 BIR。
- 不要把 `la` 加进 vasm：地址材料应走 `get-addr` / `layout-addr` / `layout-bind`。
- 不要让 `layout-addr` 等变成新的 core form：文档要求它们是库宏/标记。
- 不要用 hash 遍历顺序决定 layout、provide、代码布局：违反确定性（**S10/L3**）。
- 不要把类型名放进 value 命名空间；类型位置必须查 type space。
- 不要在没有 `override` 的情况下静默 last-wins；当前实现是报错。

---

## 12. 当前未定义 / 文档与实现冲突清单

> 这些是改语法前最需要先拍板的点。按“会影响语法”优先排序。

### 12.1 明显未实现或行为错误

| # | 项 | 现状 | 影响 |
|---|---|---|---|
| 1 | 小标量帧槽宽度 | 已由 `0018` 修复：`common/frame.rkt` 按类型真实 size/align 布局，`backend/emit.rkt` 类型感知 load/store | 已修 |
| 2 | `layout-size` / `layout-align` | parse 生成 `(layout-ref name field)`，lower 只取 `name`，字段被丢掉 | 所有布局 size/align 常量实际变成地址 |
| 3 | `layout-end` | 文档有，parse 没有分支 | 语法不完整 |
| 4 | `place (size/at/align)` | `layout/elaborate.rkt` 明确报未实现 | layout 语法承诺与实现不一致 |
| 5 | `trap` surface | 文档 07/08 有 `trap`，当前 parser 没有；runtime 里有 `trap` 函数 | 语言语义与文档冲突 |
| 6 | 模块级 initializer | 只允许字面量 / `(lambda-ptr f)`；`inits` 恒空 | 文档说模块体表达式按序包装为 `rt.__init` |
| 7 | `define` 变量糖 | 已由 `0017` 修复：表面 `define` 自动归一为 `define-var` / `define-fun`，core 不变 | 已修 |
| 8 | `override` | 文档 12 §5.6 完整；rt 模块扫描不识别 | 重复定义无法显式覆盖 |
| 9 | 跨模块 type/macro | 文档 12 要求；签名只装 variable/procedure | 类型/macro 导入导出未定义 |
| 10 | struct 类型身份 | 当前 `(path S)`，不含模块 path | 跨模块同名 struct 碰撞 |
| 11 | `object-as-layout` / `layout-as-object` | typecheck 都返回 `ptr`；lower 都是 `mov` | 语义/类型未定 |
| 12 | `val` 的 R4 限制 | 未在 struct 字段、array 元素、形参/返回值处完整拒绝 | 可能生成 GC 不扫描的 `val` 聚合 |
| 13 | asm effects 检查 | 已由 `0020` 修复：比对 memory/CSR/trap 实际效果 | 已修 |
| 14 | asm `fixed-reg` 物理寄存器限制 | 已由 `0020` 修复：只接受 GPR，保留 x0/ra/sp | 已修 |
| 15 | asm 多 `out` 的结果类型 | 取第一个 out/inout；多个 out 类型不同未定义 | 语义不明 |
| 16 | layout module 宏/begin | 文档允许；elaborate 只扫三种声明 | 宏生成布局声明不可用 |
| 17 | 无 layout module | 文档要求恰好一个；实现允许 0 个 | 单模块切片与目标不一致 |
| 18 | 无符号比较 | 已由 `0015` 修复：`b*`/`ptr` 发 `sltu/leu/gtu/geu`，`s*` 发有符号比较 | 已修（BIR/后端骨架） |
| 19 | `truncate/zext/sext` | `0018` 调整：`truncate` 直接按目标宽度 `i-norm`，不能先 `shl` 再写窄槽；`zext`/`sext` 仍按源宽度展开 | 已修 |

### 12.2 需要明确的语义

| # | 项 | 需要决定 |
|---|---|---|
| 1 | `return` 的类型 | 文档 0011 说 `never`；当前 `return-expr.type` 是返回类型。两者会影响 `begin` 的类型和 `never` 传播。 |
| 2 | 帧内标量宽度 | 已由 `0018` 决定：按真实宽度；BIR 值 64 位 canonical。 |
| 3 | `bool` 的 size/align | 已由 `0018` 决定：1 字节存储，`lbu` + `andi 1` load，`sb` store。 |
| 4 | `if` 语句位置的 join | 0011 提到“语句位置 if 不强制 join”；当前 typecheck 一律 join。 |
| 5 | `when` 的 body | 当前是表达式列表，不是 `begin-expr`；改语法时要统一。 |
| 6 | `let` 空 body / `when` 零 body | 当前 `when` 至少一个 body；`let` 可为空。是否统一？ |
| 7 | `asm` 指令白名单 | 文档是最小集；实现透传 native。是否要收紧为显式白名单？ |
| 8 | `asm` 的 `cmp` 无符号 | 当前只有有符号 cc。 |
| 9 | `asm` temp 跨 BIR 块 | 文档 0011 一处说可以，当前实现报错；07 说同块。 |
| 10 | `asm` 内 `ecall` 是否算 safepoint | 当前 R14 假设不是；若 ecall 可能进入 GC/内核，需要重新定义。 |
| 11 | `layout` module 是否走 expander | 文档要求复用宏；当前直接扫 datum。 |
| 12 | `layout-bind` 函数 | 文档支持 procedure；当前明确未实现。 |
| 13 | `require`/`provide` 的 `type`/`macro` 空间 | 文档有；当前只装 value。 |
| 14 | `layout-bind` 与 pinned 全局的初始化 | 当前 pinned 变量无 init 检查/生成；mmio 例外。 |
| 15 | aggregate 的初始化/整体赋值 | 文档禁止按值传/返；当前 parser/typecheck 未完整覆盖。 |
| 16 | `define-var` 无 init 的全局定值 | 当前只做顺序检查；`rt.__init` 未实现时如何处理？ |

### 12.3 文档内部冲突

- `07 §3.1` 已由 `0017` 更新：表面 `define` 可写变量或函数；core 仍只保留
  `define-var` / `define-fun`，不再恢复裸 `(τ name)` 声明。
- `0011 §5.6` 说 `temp` 可以跨 BIR 块；`07 §5.1` 和当前实现说只能同 BIR 基本块内。
- `13 §4.2` 已更新为自然宽度；`common/frame.rkt` 与 backend 已对齐。
- `11 §2.2` 说 layout 允许宏/`begin`；`layout/elaborate.rkt` 不经过 expander。
- `12 §3.2` 说用户 struct 类型 chain 含模块 path；`common/type.rkt` 用 `(path S)`。

---

## 13. 一页速查

```text
surface
  module / require / provide / layout-bind
  struct / layout-struct
  define-var / define-fun / define(函数糖)
  if / when / while / begin / let / set! / return
  调用 / 原语 / lambda-ptr / lambda-ptr-call
  field-ref / field-addr / index-ref / index-addr / get-addr
  sizeof / alignof / offsetof / array-bytes
  load / store / 转换 / 跨界
  layout-addr / layout-size / layout-align
  asm(bind, effects, instr...)

AST
  atom        integer / boolean / var-ref / void / literal
  lvalue      var-ref / field-ref / index-ref
  control     if / when / while / begin / return / trap
  call        call / call-ptr / prim-app
  address     field-ref(addr) / index-ref(addr) / get-addr
  asm         asm-expr
  module      rt-module(defs, structs, exports)

asm
  静态直线块
  bind: in / out / inout / temp
  effects: :memory-read / :memory-write / :memory / :trap
           :csr-read / :csr-write / :csr
  禁止 b/j/label/call/ret/la
  vreg region 级；temp 只在当前 asm region
  fixed-reg 钉物理寄存器，约束只在本 region
  fixed vreg 默认 live 到 region 结束
  region 内图着色，不 spill
```

---

## 14. 参考

- `design/stable/01-syntax.md`：scope / 绑定 / 展开器（`rt` 复用其 scope 语义）
- `design/stable/07-rt-lang.md`：rt 表面语法、类型、struct/array、lamdba-ptr、asm
- `design/stable/08-pipeline.md`：core-expr、类型检查、槽分类、BIR
- `design/stable/11-layout.md`：region/place/symbol/mexpr/link
- `design/stable/12-modules.md`：module symbol、provide/require、layout-bind、override
- `design/stable/13-backend.md`：BIR→native、寄存器、帧、段、镜像
- `design/changes/0011-cfg-scope-runtime-refactor.md`：CFG、letrec、asm、runtime 外置
- `design/changes/0012-lambda-ptr.md`：函数指针
- `compiler/rt/README.md`、`compiler/vasm/README.md`、`compiler/bir/README.md`、
  `compiler/backend/README.md`
