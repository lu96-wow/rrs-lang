# 01 · 前端：文本 → core-expr

> 覆盖 reader、scope/绑定、卫生宏、core form、`module`、静态展开、parse。
> **模块符号、provide/require、value/type/macro 命名空间见 `12`**；本文只保留与展开器直接相关的接口。
> 不涉及：值表示（`02`）、帧与段（`03`）、调用约定（`04`）、原语（`06`）。

---

## 1. 范围

**做**：文本 → syntax（含精确 srcloc）；scope 集与绑定表；卫生宏；core form 展开；`module` 边界与两遍模块体；静态变量展开与纯表达式折叠；到 `core-expr` 的边界。

**不做**：模块图与 provide/require 的导出/导入语义（见 `12`；本文只保留接口）；内部定义、`letrec-values`、`case-lambda`、`with-continuation-mark`、多 phase；优化、指令选择、寄存器分配。

---

## 2. 语法对象

```racket
(struct syntax (e scopes srcloc) #:transparent)
;; e ::= symbol | number | string | char | boolean | bytes
;;     | (cons syntax syntax)        ; 可为 improper，car/cdr 均为 syntax
;;     | (vectorof syntax)
;; scopes ::= scope-set              ; §3，不可变
;; srcloc ::= #(source start end) | #f
```

`e` 必须能表示 reader 可能产生的每一种 datum：proper list 是 pair 链的特例；`'(1 . 2)` 与 `(quote #(1 2))` 必须可表示。

| 操作 | 契约 |
|---|---|
| `syntax-e` | 返回 `e`（原子 / pair / vector），不复制 |
| `identifier?` | `(and (syntax? x) (symbol? (syntax-e x)))` |
| `syntax->datum` | 递归压平 |
| `datum->syntax(ctx, d)` | `d` 中已有 syntax 原样保留；非 syntax 节点用 `ctx` 的 scopes/srcloc/props 包装；`ctx = #f` 时用空 scope set、`#f` srcloc、空 props（Racket 语义） |
| `syntax->list` | proper list 或 `#f` |
| `syntax-srcloc` / `syntax-property(-set)` | 读 srcloc / 属性哈希（至少 `'origin`） |

- **S1** 每个 `car`/`cdr`/vector 位置都是 syntax。
- srcloc 只由 reader 与 `datum->syntax` 产生；展开器不得自行构造非 `#f` 的 srcloc。

---

## 3. 作用域与绑定

### 3.1 scope set

```racket
;; 不可变，按 scope id 降序（新在前）；接口不暴露表示
(scope-set-add s sc) (scope-set-remove s sc) (scope-set-flip s sc)
(scope-set-member? s sc) (scope-set-subset? a b) (scope-set=? a b)
(scope-set-max s)          ; id 最大的 scope = 绑定表的挂载点
```

降序排列 + `max` 挂载 + 从新到旧遍历，三者共同实现"新绑定遮蔽旧绑定"。**S2** scope id 单调递增不复用，scope set 不可变。

### 3.2 scope 与 binding

```racket
(struct scope (id kind table))    ; kind: 'module | 'local | 'macro
(struct binding (kind payload))
;; 'variable    payload = key（局部：唯一 fixnum/gensym；模块级：module symbol）
;; 'transformer payload = procedure（模块级为 (macro-symbol . procedure)）
;; 'type        payload = type module symbol + type-decl
;; 'core-form   payload = tag
;; 'primitive   payload = prim-id      ; 见 04 §6
```

`scope.table : phase → space → sym → {scope-set → binding}`；`space ∈ {value, type, macro}`（`12 §4`）。
core form 与 P1 原语**不在** scope 表中，而在 `initial-env`。

### 3.3 添加绑定

```
add-binding!(scopes, space, sym, b, phase, [override? #f])
  sc = scope-set-max scopes        ; 关键：挂在最大 scope
  sc.table[phase][space][sym][scopes] = b
```

挂载在 max scope 使解析只需遍历标识符携带的少数几个 scope，且遮蔽由子集关系表达、无需删除旧绑定。

**同一 `{phase, space, sym, scopes}` 已存在绑定时报重复定义**（不得静默覆盖）。唯一例外是显式覆盖：`add-binding!` 可带 `override? = #t`，此时替换同一键的旧绑定；该标志只由模块协议形式 `override` 设置（`12 §5.6`，**MO11**）。

### 3.4 resolve（最大子集）

```
resolve(id, phase, space):
  id-sc = scopes(id)
  cands = { (bset . b) | sc ∈ id-sc, (bset . b) ∈ sc.table[phase][space][syntax-e id], bset ⊆ id-sc }
  cands = ∅  → initial-env[phase][space][sym]    ; 可能为 #f
  唯一最大 bset → 对应 b
  否则          → 'ambiguous（报错）
```

**S3** 第 1 层只用子集关系；第 2 层只在第 1 层无候选时查询 `initial-env`。不采用最近 scope 优先、multi-scope 或回退。`space` 的选择见 `12 §4`：head 先查 macro，再查 value；类型位置查 type。

### 3.5 标识符相等

```
free-identifier=?  : 双方未绑定 → 比符号文本；否则比绑定身份
bound-identifier=?: 符号相同 且 scope-set 相等
```

`free-identifier=?` 是宏字面量匹配的唯一依据；`bound-identifier=?` 只用于重名检查。

---

## 4. 阶段

`phase ∈ {0, 1}`：0 = 运行期，1 = 展开期。**S8** phase 0 的代码不在展开期执行，phase 1 的代码不进入输出。

| 形式 | 所在阶段 | 绑定到 |
|---|---|---|
| `#%define-values` | `ctx.phase` | 同阶段 |
| `#%define-syntaxes` | 仅 phase 0 | phase 1 |
| `begin-for-syntax` body | phase 1（body 内仅 `#%define-values`） | phase 1 |
| `quote-syntax` | 仅 phase 1 | — |

```racket
(struct ectx (phase env scopes context module only-immediate?))
;; context: 'expression | 'top | 'module
;; scopes : 当前定义点新建绑定时应添加的 scope 列表
```

**定义上下文为 `'module`**；`'top` 仅用于模块外入口。`module` 仅在 `context = 'top` 合法。

定义形式是 **letrec** 语义（**S5**）：

1. 先为所有被定义的名字建立绑定；
2. 再在扩展后的环境里展开各自 RHS。

宏的可见顺序例外：`#%define-syntaxes` 按出现顺序安装，反向使用报未绑定；变量可前向引用。

---

## 5. 展开器

### 5.1 dispatch

```racket
(define (expand s ctx)
  (define e (syntax-e s))
  (cond
    [(symbol? e)                           (expand-id s ctx)]
    [(and (pair? e) (identifier? (car e))) (expand-form s ctx)]
    [(or (pair? e) (null? e))              (expand-implicit '#%app s ctx)]
    [else                                  (expand-implicit '#%datum s ctx)]))
```

四种情况覆盖全部输入形态。

- `expand-id`：`resolve` → 未绑定用 `#%top`；transformer 走 `apply-transformer`；core form 在标识符位置报错；variable 原样返回。
- `expand-form`：head 解析为 variable → 视为函数调用 `#%app`；core form / transformer 按各自路径。
- `expand-implicit`：先构造显式 `(#%app …)` / `(#%datum . d)` / `(#%top . id)` 再展开。
- `only-immediate? = #t` 时：解析到宏只执行一次 `apply-transformer` 并返回，不递归（模块体头部扫描用）。

### 5.2 卫生：双重 flip

```racket
(define (apply-transformer t s ctx)
  (define intro (new-scope 'macro))
  (define in    (flip-scope s intro))     ; 输入 flip 上
  (define out   (t in))                   ; 调用 transformer
  (define out*  (flip-scope out intro))   ; 输出 flip 回
  (syntax-track-origin out* s))
```

**S4**：

- 来自输入的语法被 flip 两次 → 净效果为零，保持使用点 scope；
- transformer 新造的语法（`quote-syntax` / `datum->syntax`）未携带 `intro` → 一次 flip 后获得它。

因此引入标识符与输入标识符的 scope 集不同，解析到不同绑定。不依赖 `original?` 标志，不做改名。`t` 必须收到 syntax 并返回 syntax，否则报错。

### 5.3 local-expand

```
(local-expand id ctx) → 逐次展开直到 head 解析到 core form 或非 transformer 的变量
```

只执行展开，不改 scope，不递归展开子形式。用途：实现 `syntax-case`、让库宏检查展开后的头部形状。

---

## 6. 原语接口

### 6.1 P0：引导原语（仅 `boot/`）

```
new-scope(kind)  add-scope(s, sc)  flip-scope(s, sc)  syntax-scopes(s)
resolve(s, phase)  add-binding!(scopes, sym, b, phase)
```

### 6.2 P1：宏作者可用

```
syntax? identifier? syntax-e syntax->datum syntax->list
syntax-srcloc syntax-property syntax-property-set datum->syntax
free-identifier=? bound-identifier=?
syntax-local-introduce(s)        ; 翻转当前全部 introduction scope
syntax-local-context()           ; 当前上下文：'expression | 'module | 'top-level
syntax-local-phase-level()       ; 当前 phase
syntax-local-value(id, phase)    ; 取 transformer 的编译期值
generate-temporaries(ids)
local-expand(id, ctx)            ; ctx: ectx | 'expression | 'module | 'top-level
raise-syntax-error(who, msg, stx)
```

**S9** P1 之外不存在编译器内置的语法知识。`define`、`let`、`cond`、`syntax-case`、`syntax-rules` 全部由 P1 与 core form 组装。

---

## 7. 库引导

| 层 | 可用工具 | 产出 |
|---|---|---|
| boot-0 | core form + P0 + P1 | `syntax-case**`（模式编译器，纯宏） |
| boot-1 | boot-0 | 公开的 `syntax-case`、`syntax-rules`、`syntax`、`syntax/loc` |
| prelude | boot-1 全部 | `define`、`define-fun`、`let`、`letrec`、`cond`、`when`、`quasiquote`、`define-syntax`、`do` … |

- boot-0 不得使用 `syntax-case`（此时尚未定义），只能用 `#%define-syntaxes` + P0/P1。
- prelude 由同一展开器展开；编译器**不得**为 prelude 提供专用路径。
- `(define (f x) body ...)` 是**库宏**，展开为 `(#%define-values (f) (lambda (x) body ...))`；编译器不认识该形状本身。
- boot-0 / boot-1 / prelude 是 **initial-env** 的一部分，不是用户 module：每个用户 module 展开前它们已经就绪，不参与 `12` 的 provide/require、module graph 或 module-symbol。用户 module 的同名定义/导入按 **S3** 遮蔽它们；`require` / `provide` / `layout-bind` / `bind-rt-entry` 是模块协议保留形式，不受此影响。

---

## 8. core forms（`scheme` profile，13 个）
```
module
#%define-values  #%define-syntaxes  begin-for-syntax
#%app  #%datum  #%top
quote  quote-syntax
if  begin  lambda  set!
```

每个展开器签名统一：`expand-core-form : syntax × ectx → syntax`，输入 head 已确认，输出 head 不变、子形式已递归展开。**S6** 禁止在此构造 AST 或 IR。

| core form | 形状 | 语义 |
|---|---|---|
| `module` | `(module path lang body ...)` | 仅 `context = 'top`；建 module scope；两遍处理 body（§8.1） |
| `#%define-values` | `(#%define-values (id) expr)` | letrec；先绑定后展开 RHS；v1 仅单 `id` |
| `#%define-syntaxes` | `(#%define-syntaxes (id ...) expr)` | RHS 在 phase+1 展开并求值（结果为 procedure），安装为 phase 1 transformer |
| `begin-for-syntax` | `(begin-for-syntax form ...)` | body 在 phase+1 处理 |
| `#%app` | `(#%app rator rand ...)` | 递归展开各子形式 |
| `#%datum` | `(#%datum . d)` | 自求值常量 |
| `#%top` | `(#%top . id)` | 未绑定引用；模块体内报错 |
| `quote` | `(quote d)` | 常量；`d` 不展开 |
| `quote-syntax` | `(quote-syntax s)` | 捕获 `s` 当前 scope，不展开；仅 phase 1 |
| `if` | `(if test then else)` | 三支必需；单分支用 `when`/`unless`（prelude 宏，不是 core form） |
| `begin` | `(begin expr ...)` | 顺序展开；空 `begin` 仅定义上下文 |
| `lambda` | `(lambda (id ...) expr ...)` | 新建 local scope 加于 formals 与 body；v1 formals 为 proper identifier list，body 内无 define |
| `set!` | `(set! id expr)` | `id` 必须解析到 variable |

`provide` / `require` / `layout-bind` / `bind-rt-entry` / `override` 是**模块协议形式**，不是表达式 core form；它们只在 `context = 'module` 的顶层合法，由 `12` 的模块展开器处理。`scheme` 的表达式 core form 仍是上表 13 个（**S9**）。

### 8.1 `module`

1. 要求 `context = 'top`；读取 `path`（符号，不解析）与 `lang`（`rt`、`scheme`、`asm` 或 `layout`，未知 profile 报错）。`layout` 是编译期 profile，见 `11 §2`；`asm` 是扁平 text profile，见 `12 §2.3`。二者都不进入 parse。
2. 运行期 module 按 `12 §2.1` 在展开中发现 `require`：provider 先展开；循环/未知 path 报错。模块协议形式（含 `require`/`provide`/`bind-rt-entry`）可以由宏生成，但必须出现在 module 顶层；`bind-rt-entry` 是全程序唯一的编译标记，重复即错误。
3. `msc ← new-scope('module')`；对 `body ...` 整棵树 `add-scope(msc)`。
4. `ctx' = ctx[context := 'module, module := (module-ctx path msc)]`。
5. **第一遍**（`only-immediate? = #t`）：initial-env（core form、P1、boot/prelude）已就绪；先安装 `require` 导入（value/type/macro，`12 §5`）；逐 form 反复展开头部直到得到 core form 或非定义表达式；按 profile 登记定义（`scheme`：`#%define-values`；`rt`：`define-var`/`define-fun`），`#%define-syntaxes` 就地求值安装，`begin` 展平到同层，`begin-for-syntax` 在 phase 1 处理，其余保留为模块体表达式。`override` 包住一个定义/`require`/`provide`/`layout-bind`/`bind-rt-entry`，按其内层形式处理，但允许替换同 phase/space/local name/scope set 的冲突项（`12 §5.6`）。
6. **第二遍**：在登记完成的 `ctx'` 中完整展开所有 RHS 与表达式；处理 `provide` 生成导出签名；处理 `layout-bind` 记录到 link（`12 §5`/§6），处理 `bind-rt-entry` 记录 rt 入口；`override` 的冲突替换在第一遍/对应协议阶段已经完成。
7. 输出 `(module path lang form** ...)`。

- 模块体内不得再出现 `module`（v1 不支持嵌套）。
- `lang` 只选择 profile，不存在 language 提供的模块体协议。
- `provide`/`require`/`layout-bind`/`bind-rt-entry`/`override` 是模块协议形式，不是表达式 core form；它们可以由宏生成，但必须出现在 module 顶层（`begin` 可展开到同层），不得嵌套在表达式里。`bind-rt-entry` 是编译标记，全程序唯一。冲突项只有被 `override` 包住才允许替换（**MO11**）。
- `layout` profile 的 `region`/`place`/`symbol`/`entry` 是 profile 专属 core form，参数不递归展开；它们不属于 `scheme` 的 13 个 core form（**S9**）。该 module 由 `11` 的 layout 层消费，不产生 `core-expr`。
- `asm` profile 的 `label` 与扁平指令由 `lang/asm` 消费；它只产生 `text` section，不产生 `core-expr`。

---

## 9. 展开后的核心语言与 parse

### 9.1 展开后语法

```
program := (module path lang form ...)
form := (#%define-values (id) expr) | (#%define-syntaxes (id ...) expr)
      | (begin-for-syntax form ...) | expr
;; provide / require / layout-bind / bind-rt-entry / override 已在模块展开期消费，不进入 form**；
;; id 是模块级 key（module symbol）或局部 key。
expr := (#%app expr expr ...) | (#%datum . d) | (#%top . id)
      | (quote d) | (quote-syntax s)
      | (if expr expr expr) | (begin expr ...) | (lambda (id ...) expr ...)
      | (set! id expr) | id
```

### 9.2 core-expr（无 scope）

```racket
(struct module-expr     (path globals body))
(struct define-values-expr (id rhs))          ; v1 单 id / 单 rhs
(struct code-expr       (name formals free layout body))
(struct free-entry      (key mode))           ; mode = 'value | 'box
(struct app-expr        (rator rands))
(struct if-expr         (test then else))
(struct begin-expr      (exprs))
(struct set-expr        (key rhs))
(struct box-expr        (rhs))
(struct box-ref-expr    (key))
(struct closure-expr    (code free-refs))
(struct global-expr     (sym))
(struct global-set-expr (sym rhs))
(struct prim-app-expr   (prim rands))         ; 运行期原语（06 §1）
(struct quote-expr      (datum))
(struct var-ref-expr    (key))
;; top-ref-expr 保留给 v1 之外的顶层环境，v1 不产生
```

`core-expr` 不含用户 `id`，只有 `key`；模块级 `key` 是 module symbol（`12 §3`），局部 `key` 是唯一 fixnum/gensym。`prim-app-expr` 的 `prim` 是原语标识而非用户名字。`global-expr` / `global-set-expr` / `code-expr.name` 使用 module symbol；链接器按其中的 binding label chain 建表。

### 9.3 parse 契约

```
parse : syntax × ectx → core-expr
```

- 前置条件：输入已完全展开（head 只可能是 core form 或变量）。
- 遇 identifier：`resolve(id, phase, space)` 一次取 `key`；模块级 `key` 是 module symbol，局部是 fixnum/gensym；解析到 transformer 属内部错误。`space` 选择见 `12 §4`。
- `quote-syntax` 仅 phase 1；`#%define-syntaxes` / `begin-for-syntax` 已在展开期消费，**不产生 core-expr**。
- **S7** parse 不修改 scope、不调用展开器。

### 9.4 静态展开

`static : module-expr → module-expr`，只做两件事：

1. **静态变量展开**：模块级 `key` 未被 `set!` 且 RHS 可静态求值 → 记为静态值，引用替换为常量。
2. **纯表达式折叠**：操作数全为静态的纯表达式在编译期求值。

```
Static  ::= number | boolean | char | symbol | string-literal | quoted-datum
StaticEnv : key -> Static | 'unknown
```

- 构造：收集所有 `set-expr` 的 `key` 到 `mutated`；初始化全 `'unknown`；定点迭代（状态单向从 `unknown` 变 `Static`，必然终止）。
- `string-literal` 在 v1 **不可变**（无 `string-set!`），因此可共享。
- 折叠规则：`if` 的 test 为静态则取选中分支；`app` 的 rator 为纯原语且 `rand` 全静态则 `eval-static`（抛错则保留原表达式，错误延迟到运行期）；`code-expr` 体内折叠但参数视为 `'unknown`；`prim-app`/`box`/`closure`/`global*` 一律不折叠。
- 纯性白名单：算术、比较、fixnum、char、boolean、symbol 操作，以及不分配可变对象的谓词与访问器。`set-expr` 与未知函数调用不纯。
- 仅 `pure` 表达式可被折叠或删除；被 `set!` 的 key 不得静态化；折叠结果继承原 srcloc；不得改变可观察行为（含错误时机）。

---

## 10. 错误与溯源

- 语法错误一律 `raise-syntax-error(who, msg, stx)`；错误对象至少含 `who`、`msg`、`srcloc`、原始语法。
- `syntax-track-origin` 在 `apply-transformer` 最后一步执行，为展开结果添加 `'origin` 属性指回使用点。

## 11. 参考取舍

| 本文 | Racket | 取舍 |
|---|---|---|
| scope/绑定/最大子集 | `syntax/scope.rkt` | 保留降序 + 子集语义；排除 multi-scope、shift、fallback、ambiguous 累积优化 |
| 双重 flip | `expand/main.rkt: apply-transformer` | 保留；排除 use-site scope 与 def-ctx 累积 |
| core forms | `expand/expr.rkt` | 31 → 13 |
| module | `expand/module.rkt` | 只保留边界与两遍 body；排除 `#%module-begin`、子模块 |
| parse | `expand/expr.rkt` 的 `parsed-*` | 保留"展开后再解析绑定"的两段式 |
| 静态展开 | Chez cp0 常量折叠 | 只保留纯表达式与不可变静态变量；无内联、无类型推断 |

**已知代价**：scope flip 是整树复制（未采用 Racket 的 lazy propagation），宏展开成本为 O(树大小 × 嵌套深度)，每次 flip 为每个节点分配新的 scope 集合。这是 v1 的显式取舍。
