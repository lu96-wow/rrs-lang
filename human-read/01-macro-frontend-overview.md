# 01 · 宏前端总览

## 1. 前端边界

`compiler/frontend/` 的职责可以压成一句话：

> 把带 srcloc 的 syntax 树，按 scope 和 phase 展开成
> “宏已消失、语言形式仍未解释”的 syntax 流，同时产出模块接口和三路协议数据。

它明确**不做**：

- 不认识 `define-fun` / `define-var` / `let` / `region` / `label` / `struct` 等语言形式；
- 不建立语言级局部 binder（那是 `lang/rt/binders.rkt`）；
- 不做类型检查、不生成 core-expr、不生成 BIR；
- 不 import 任何语言消费者；
- 不把语言 prelude 写死在展开器里。prelude 是**数据**，由语言消费者通过
  `expand-program #:language-preludes` 传入。

它明确**做**：

- reader：文本 → syntax；
- phase-0 通用宏展开；
- phase-1 宏语言展开 + 解释执行；
- scope / binding / 卫生；
- `module` 顶层协议：`require` / `provide` / `override` / `layout-bind` / `bind-rt-entry`；
- 模块依赖图与 `program-expansion`。

`frontend/api.rkt` 是门面，只 re-export frontend 自己的文件，不 re-export `common` 或 `types`。
当前实现里个别文件仍 `require types/api.rkt`（例如 `phase1-prims.rkt` 用 `module-symbol?`），
但设计上 frontend 只依赖 `common`，以及 `types` 的模块符号/宏身份。

---

## 2. 主流水线

```text
文件 / 字符串
    │
    ▼
frontend/reader.rkt
    read-syntax-file / read-syntax-string / read-syntax-port
    → (listof stx)
    每个 stx: e(原子/pair/vector) + scopes(空集) + srcloc + props
    │
    ▼
frontend/expand-program.rkt
    expand-program(forms, #:language-preludes)
    │
    ├─ 建 modules: path → module-form
    ├─ 建 source-order: (listof path)
    ├─ expand-one!(path)            ; 按 require 边按需 DFS
    │    │
    │    ├─ 选 language prelude: language-preludes[lang] 或空表
    │    ├─ expand-module(module-form, require-handler, prelude)
    │    │    │
    │    │    ├─ 给 body 加 prelude scope（可选）
    │    │    ├─ 给 body 加 module scope
    │    │    ├─ walk 顶层 form:
    │    │    │    ├─ expand-head: 反复展开宏头
    │    │    │    ├─ begin: 展平到同层
    │    │    │    ├─ require: 调 handler，必要时先展开 provider
    │    │    │    ├─ provide: 记录原始 provide 形式
    │    │    │    ├─ #%define-syntaxes: phase-1 展开/求值/安装 transformer
    │    │    │    ├─ begin-for-syntax: phase-1 定义/求值
    │    │    │    ├─ layout-bind / bind-rt-entry: 写入 protocol 流
    │    │    │    └─ 其他: expand-generic，保留语言形式
    │    │    └─ module-expansion
    │    │
    │    ├─ resolve-provide-macros → module-interface
    │    └─ 记录 expansion / interface / order
    │
    └─ program-expansion
         { order, interfaces, expansions, modules, protocol }
    │
    ▼
lang/rt（或其他语言消费者）
    declare → binders → parse → typecheck → ...
```

关键点：**模块图不是预先扫描 header 建出来的**。`require` 可以由宏生成，所以只能一边展开
一边发现依赖；遇到宏导入时先展开 provider，再继续展开当前模块。细节见 02。

---

## 3. 核心数据结构

### 3.1 syntax

```racket
(struct stx (e scopes srcloc props) #:transparent)
;; e ::= symbol | number | string | char | boolean | bytes
;;     | (cons stx stx)        ; 可为 improper
;;     | (vectorof stx)
;; scopes  : scope-set
;; srcloc  : #f | (srcloc source start end)
;; props   : hash，至少可放 'origin
```

一个 syntax 对象的每个 car/cdr/vector 位置仍然是 syntax。`stx-e` 只取当前节点，
`stx->datum` 递归压平。srcloc 只由 reader 和 `datum->syntax` 制造，展开器不伪造。

属性里最重要的是：

- `'origin`：`apply-transformer` 最后用 `syntax-track-origin` 把展开结果指回使用点。

### 3.2 scope / binding

```racket
(struct scope (id kind [table #:mutable]))
;; kind : 'module | 'local | 'macro | 'prelude（kind 只用于诊断/结构，不参与解析）
;; table: phase → space → symbol → hash[scope-key → binding]

(struct binding (kind payload hname))
;; kind: 'variable | 'transformer | 'type | 'core-form | 'primitive
;; variable    payload = key（局部）或 module-symbol（模块级，后续由语言层建立）
;; transformer payload = procedure 或 (module-symbol . procedure)
;; type        payload = 类型身份 + 类型声明
;; core-form   payload = tag
;; primitive   payload = prim-id
```

`scope-key` 是一个**降序的 scope id 列表**。scope set 本身是不可变值：

```racket
(struct scope-set (scopes key) #:transparent)
;; scopes : 按 id 降序的 scope 列表
;; key    : 对应的 id 列表
```

### 3.3 绑定身份

| 结构 | 用途 |
|---|---|
| `key` | 局部绑定的唯一身份（name + 递增 id） |
| `hname` | 通用卫生名身份：`(space id spelling)` |
| `module-symbol` | 模块级绑定身份（types 层，由语言消费者建立） |
| `label-chain` | 模块/类型 label 身份（types 层） |

所有“绑定敏感”的比较最终走 `hname`。symbol 的拼写只用于显示、导出名和链接协议；
`hname` 才是 identity。局部 `key` 只是 `hname.id` 的一种。

### 3.4 上下文

```racket
(struct ectx (phase env scopes context module only-immediate? phase1-env intro))
(struct module-ctx (path scope lang))
```

| 字段 | 含义 |
|---|---|
| `phase` | `0` 运行期展开；`1` 宏语言展开 |
| `env` | initial env：`phase → space → symbol → binding` |
| `scopes` | 预留/历史字段；当前模块展开把 module scope 直接加在 syntax 上，模块 scope 存在 `module-ctx` 里 |
| `context` | `'expression` / `'module` / `'top` |
| `module` | 当前模块的 `(path module-scope lang)`；嵌套 module 不支持 |
| `only-immediate?` | 只执行一次宏应用、不继续递归；当前主要被 phase-1 使用 |
| `phase1-env` | phase-1 词法帧（box 表） |
| `intro` | 当前宏引入 scope 栈，供 `syntax-local-introduce` 使用 |

### 3.5 输出记录

```racket
(struct module-expansion
  (path lang syntax-stream requires provides protocol
        local-macros imported-macros)
  #:transparent)

(struct module-interface
  (path lang macro-exports value-exports type-exports label-exports
        requires provides protocol)
  #:transparent)

(struct program-expansion
  (order interfaces expansions modules protocol)
  #:transparent)
```

`module-interface` 里的 `macro-exports` 在展开期填好；`value-exports` / `type-exports`
默认空，由后续 `driver/analyze-program` 的语言 declare 阶段补上。
`program-expansion.order` 是**宏依赖意义上的** provider-before-dependent 顺序，不是完整的
运行期 value/type 拓扑序（运行期图在 `analyze-program` 再走一遍）。

---

## 4. phase 模型

只有两个 phase：

| phase | 内容 | 产出 |
|---|---|---|
| 0 | 运行期代码、模块协议、宏使用 | 展开后的 syntax 流 |
| 1 | 写宏的语言（transformer body） | transformer procedure |

关键形式：

| 形式 | 所在 phase | 行为 |
|---|---|---|
| `#%define-syntaxes` | 仅 phase 0 | RHS 在 phase 1 展开并求值，结果安装为 phase-0 transformer |
| `begin-for-syntax` | 仅 phase 0 | body 在 phase 1 定义/求值，结果留在 phase-1 frame，不进入运行期 syntax |
| `quote-syntax` | 仅 phase 1 | 捕获当前 syntax（含 scope），不求值 |
| `#%define-values` | phase 1 | phase-1 变量定义 |
| `lambda` / `if` / `begin` / `set!` / `#%app` / `#%datum` / `#%top` | phase 1 | 宏语言的 core form |

phase 0 的 core form 和 phase 1 的 core form 是**两张不同的表**，都在
`frontend/initial-env.rkt`：

```racket
;; phase 0 只认识模块协议 + 宏定义 + 少量常量形式
core-form-tags =
  '(module
    begin
    require provide override
    layout-bind bind-rt-entry
    #%define-syntaxes begin-for-syntax
    quote quote-syntax #%datum)

;; phase 1 是 Scheme 类宏语言
phase1-core-form-tags =
  '(#%define-values #%app #%datum #%top quote quote-syntax
    if begin lambda set!)
```

注意 phase 0 **没有** `#%define-values`、`#%app`、`lambda`。语言形式由语言消费者解释，
通用展开器只在宏/协议层工作。

---

## 5. phase-0 通用展开

### 5.1 dispatch

```racket
(define (expand s ctx)
  (if (= (ectx-phase ctx) 1)
      (expand-phase1 s ctx)
      (expand-generic s ctx)))
```

`expand-generic` 的四种情况：

1. **symbol**
   - 查 macro space；是 transformer → 应用宏，并对结果继续展开；
   - 否则原样返回（变量、语言关键字都由后续语言层处理）。
2. **pair**
   - head 解析到 transformer → `apply-transformer`，结果继续展开；
   - head 解析到 generic core form → 交给 `expand-generic-core`；
   - 否则递归展开 list 的每个元素。
3. **vector**：逐元素递归展开。
4. **原子**：原样返回。

`expand-generic-core` 只处理这些 tag：

- `quote` / `quote-syntax` / `#%datum`：不展开；
- `begin`：重建 `begin`，子形式递归展开；
- `#%define-syntaxes`：phase-1 求值并安装；
- `begin-for-syntax`：phase-1 定义；
- `module`：报“嵌套 module 不支持”；
- `require` / `provide` / `override` / `layout-bind` / `bind-rt-entry`：
  留给 module walker，原样返回；
- 其他：报 unknown generic core form。

### 5.2 `expand-head`

模块 walker 只需要知道“这个顶层 form 的头部最终是什么”。`expand-head` 只反复应用
head 位置的宏，不递归子形式：

```racket
(expand-head s ctx)
  loop fuel = 10000:
    if head is transformer:
       s ← apply-transformer(...)
       continue
    else return s
```

这样 `(define-syntax req ...)` + `(req lib)` 会先变成 `(require lib)`，
module walker 再按 `require` 处理。`fuel` 防止宏无限展开。

### 5.3 宏应用与卫生

```racket
(define (apply-transformer t s ctx)
  (define intro (new-scope 'macro))
  (define in    (flip-syntax-scope s intro))   ; 输入先 flip 上 intro
  (define out
    (parameterize ([current-expansion-context ctx]
                   [current-introduction-scopes
                    (cons intro (ectx-intro ctx))])
      ((transformer-procedure t) in)))
  (unless (stx? out) (raise-syntax-error ...))
  (define out* (flip-syntax-scope out intro))  ; 输出再 flip 回来
  (stx-track-origin out* s))
```

净效果：

- 来自输入的 syntax 被 flip 两次 → scope 不变；
- transformer 新造、且不带 `intro` 的 syntax 被 flip 一次 → 得到 `intro`；
- 因此“宏引入的标识符”和“使用点输入的标识符”scope 集不同，解析到不同 binding。

这不是改名，也不是 `original?` 标记，而是 scope 集差异。细节见 03。

---

## 6. phase-1 宏语言

`expand-phase1` 是一个小 Scheme 展开器：

- 标识符：查 value space；未绑定在 module 上下文报错，否则用 `#%top`；
- 列表：
  - head 是 core form → 对应 expander；
  - head 是 transformer → 应用宏；
  - 否则隐式包成 `#%app`；
- 原子：隐式包成 `#%datum`。

支持的 core form：

```text
#%define-values  #%app  #%datum  #%top
quote  quote-syntax
if  begin  lambda  set!
```

`lambda` 会建立新的 `'local` scope，把 formals 和 body 都加上该 scope，并在
value space 安装 phase-1 变量 binding。`set!` 必须解析到 phase-1 variable。

phase-1 的执行不是编译成机器码，而是直接解释：

```text
frontend/phase1-eval.rkt
  eval-for-syntax
    → eval-expression
       ├─ identifier: frame lookup / primitive / transformer
       ├─ #%app: 求值 rator + rands，apply host procedure
       ├─ if / begin / lambda / set!
       └─ quote / quote-syntax / #%datum
```

`frontend/phase1-env.rkt` 的 frame 是 `(parent, table)`，table 里是 `key → box`。
box 让 phase-1 `set!` 和闭包共享位置。

`frontend/phase1-prims.rkt` 提供三类原语：

- P0：`new-scope` / `add-scope` / `flip-scope` / `syntax-scopes` / `resolve` / `add-binding!`；
- P1：`syntax?` / `identifier?` / `syntax-e` / `syntax->datum` / `datum->syntax` /
  `free-identifier=?` / `bound-identifier=?` / `syntax-local-*` / `generate-temporaries` /
  `local-expand` / `raise-syntax-error`；
- 普通值操作：list / number / string / vector / bytevector / box / error 等。

### 6.1 `syntax-rules` 和 `syntax-case` 是宿主 bootstrap

当前实现不是“用语言自己写 boot-0”，而是宿主 Racket 辅助实现：

- `syntax-rules` 是 phase-1 宏，展开成
  `(syntax-rules-impl (quote-syntax <原形式>))`；
  `syntax-rules-impl` 是 phase-1 primitive，编译规则并返回 transformer procedure。
- `syntax-case` 是 phase-1 宏，展开成普通 phase-1 代码：
  `syntax-case-match` / `syntax-case-ref` / `syntax-case-template` 三个 primitive
  加 `let` / `if` / `set!`。
- 模式变量用 `#%syntax-case-bindings` 这个 phase-1 全局 alist 传递，以支持嵌套
  `with-syntax`。

当前子集：

- 支持 literal、`_`、datum pattern、proper/improper list、vector、每层一个 ellipsis；
- 不支持自定义 ellipsis、模板嵌套 ellipsis、`(... ...)` 转义；
- `syntax-case` 不支持 fenders / quasisyntax。

这部分是“boot 的临时宿主实现”，设计目标是以后用语言自身重写；但 P0/P1 接口和
卫生语义已经是最终形状。

---

## 7. 模块展开：三路数据

`expand-module` 处理一个 `(module path lang form ...)`，输出一个 `module-expansion`。
它做的是**顶层扫描**，不是完整语言解析：

```text
输入 body forms
  │
  ├─ prelude scope（可选）加到每个 form
  ├─ module scope 加到每个 form
  │
  └─ walk! 每个顶层 form
       │
       ├─ expand-head 展开宏头
       ├─ begin → 展平，递归 walk!
       ├─ override → 按内层 head 分派
       ├─ require → require-handler
       ├─ provide → 记入 provides
       ├─ layout-bind / bind-rt-entry → 记入 protocol
       ├─ #%define-syntaxes → phase-1 展开/求值/安装
       ├─ begin-for-syntax → phase-1 定义/求值
       └─ 其他 → expand-generic 后放入 syntax-stream
```

输出：

```racket
(module-expansion path lang
  syntax-stream      ; 语言消费者看到的流；协议/宏定义/begin-for-syntax 不在这里
  requires           ; 原始 require 形式（含 override 包装）
  provides           ; 原始 provide 形式（含 override 包装）
  protocol           ; layout-bind / bind-rt-entry / override-*
  local-macros       ; 本模块定义的宏：name → transformer（按拼写索引）
  imported-macros)   ; 从 require 进来的宏：name → transformer
```

注意：

- `local-macros` / `imported-macros` 是按**拼写**建的 hash，只用于 provide 导出解析；
  实际标识符解析始终走 scope table。
- `#%define-syntaxes` 和 `begin-for-syntax` **不进入** `syntax-stream`。
- `require` / `provide` / `layout-bind` / `bind-rt-entry` **不进入** `syntax-stream`。
- 顶层 `begin` 会被展平；因此宏生成的 `begin (require ...)` 也能被 module walker 看到。
- `override` 包住语言级定义时，会保留 `(override inner)` 交给语言消费者。

### 7.1 宏定义的顺序

`#%define-syntaxes` 是**按出现顺序安装**的：

1. 先在 phase 1 展开 RHS；
2. 在 phase-1 frame 求值得到 transformer；
3. 把 transformer 绑定到 phase-0 macro space；
4. 后面的 form 才能使用它。

反向使用会解析不到宏（变量可以前向引用，但宏不可以）。这与设计文档里的
“宏可见顺序例外”一致。

模块级变量/类型定义（`define-fun`、`define-var`、`struct`、`let` 等）不由宏展开器登记；
它们留在 syntax stream 里，由 `lang/rt/declare.rkt` 和 `binders.rkt` 用**同一套 scope 表**
建立 letrec 绑定。因此宏展开阶段只保证宏可见性，语言层的变量 letrec 语义在后续 pass 完成。

### 7.2 prelude 与 module 的遮蔽关系

```text
initial-env（core form / primitive / boot 宏）   ← 最后 fallback，不是 scope 表
        ▲
        │
prelude scope（语言 prelude 宏，可选）
        ▲
        │
module scope（整个模块体；模块宏定义、require 导入、后续 value/type 定义）
        ▲
        │
local scope（语言 binder 后续添加）
```

body 的每个 form 同时带 prelude scope 和 module scope。模块自己的宏定义挂在 module scope；
prelude 宏挂在 prelude scope。因为 module scope 的 id 更大，module 绑定的 scope-key 是
prelude key 的超集，`resolve` 的最大子集规则会让模块定义遮蔽 prelude。

`rt-cond-test.rkt` 里的例子：

```scheme
(module m rt
  (define-syntax cond (syntax-rules () ((_ x) 7)))
  (define-fun (f ()) s64 (return (cond 1)))
  (provide f))
```

模块内的 `cond` 定义遮蔽语言 prelude 的 `cond`，所以最终展开成 `(return 7)`。

---

## 8. `program-expansion` 之后

`program-expansion` 交给 `driver/analyze-program`。后者会：

- 对 `asm` module 调 `lang/asm/parse`；
- 对 `rt` module 依次做 `declare`、`binders`、`parse`、`typecheck`、`optimize`、`flow`；
- 用 `module-interface` 的 `provides` 和语言声明补上 `value-exports` / `type-exports`；
- 再按 value/type require 边做一遍运行期依赖图 DFS（与宏图类似，但边和错误信息不同）。

也就是说，前端留下的是：

```text
展开后的 syntax（scope 还在）
+ 宏接口（macro exports）
+ 原始 require/provide/protocol
```

语言消费者负责把 scope 解析成 key/hname，然后 scope 在 parse 之后消失。

---

## 9. 设计不变量（与代码对应）

| 不变量 | 含义 | 落点 |
|---|---|---|
| S1 | 每个 car/cdr/vector 位置都是 syntax | `common/syntax.rkt`、reader |
| S2 | scope id 单调递增不复用，scope set 不可变 | `common/scope.rkt` |
| S3 | 先按 scope 子集解析，无候选才查 initial-env | `resolve` |
| S4 | 宏应用双重 flip；输入不变，引入物得到 intro | `apply-transformer` |
| S5 | 定义 letrec；宏定义按顺序安装 | 语言 declare / `#%define-syntaxes` |
| S8 | phase 0 代码不在展开期执行，phase 1 代码不进入输出 | `expand` / `expand-phase1` |
| S9 | 语言形式不是编译器内建语法知识，由 prelude/语言消费者提供 | `initial-env` / `expand-program` |
| S10 | 输出顺序来自源码/拓扑序，不依赖 hash 遍历 | module walker / program walker |

---

## 10. 当前实现的几个“设计 vs 代码”差异

读代码时容易困惑，先列出来：

1. **module walker 是单遍的**。设计文档 `01 §8.1` 描述了“第一遍登记、第二遍完整展开”的两遍
   module body 处理；当前 `expand-module` 是顺序 `walk!`，每遇到一个 form 就展开/安装/记录。
   因为宏定义按顺序可见，这个行为是可解释的；语言级变量 letrec 留给 `declare` 完成。
2. **`ectx-scopes` 当前基本未使用**。模块 scope 直接加在 body syntax 上，
   `module-ctx` 保存 path/scope/lang；不要以为 `ectx-scopes` 是当前 binder 状态。
3. **`only-immediate?` 主要服务 phase 1**。设计里的“模块头扫描”用途在当前 phase-0
   module walker 中没有完整落地。
4. **`begin-for-syntax` 只支持定义**，且不进入运行期 syntax stream；当前没有 phase 2。
5. **`syntax-rules` / `syntax-case` 是宿主实现**，不是 in-language boot-0；功能子集见 6.1。
6. **前端只建宏图**。value/type require 只记录，不强制展开 provider；运行期图在
   `analyze-program` 再建，环检测也在那里。
7. **嵌套 module 不支持**；`module` 只在 `context = 'top` 合法。
8. **`module-interface` 的 value/type exports 默认空**；它们由 `analyze-program` 重建接口时填。
