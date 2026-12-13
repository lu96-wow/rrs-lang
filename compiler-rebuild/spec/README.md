# spec — 显式数据契约（可执行）

这一目录不是构建的一部分，是**模块前半段的形状规范**：展开器、语言 consumer、interface 装配器之间交换什么数据、由哪些纯函数处理。目标是把"谁拥有 value 绑定"这类问题变成"数据里有没有这个字段 / 有没有这个 pass"。

```text
              producer A (expander)        producer B (language consumer)
                     │                              │
                     └────── def-req ───────────────┘
                                │
                     assign-identities          ; 一次身份分配
                                │
                          binding-event
                                │
   require-req ── resolve-imports ──► binding-event(origin=imported) + effective-defs
                                │
   provide-req ── resolve-provides ──► export-event + diagnostic
                                │
                        assemble-interface ──► module-interface
```

所有中间产物都是 `#:transparent` struct，并且每类都有一个 `->datum`，可以打印、diff、当 golden、也可以手写一条做单步测试。

## 文件

生产代码在 `frontend/`；本目录只放设计页、golden 和 dump。

| 文件 | 作用 |
|---|---|
| `../frontend/binding.rkt` | 生产：`def-req` / `binding-event` / `assign-identities` / `lookup-binding` |
| `../frontend/interface.rkt` | 生产：`require-req` / `provide-req` / `resolve-imports` / `resolve-provides` |
| `../frontend/diagnostic.rkt` | 生产：`diagnostic` 数据 |
| `../frontend/error.rkt` | 生产：`syntax-exn` / `raise-diagnostics!` |
| `../frontend/phase1-store.rkt` | 生产：`phase1-store`（显式 opaque 值表） |
| `../frontend/host-module.rkt` | 生产：host module（Racket 过程实现的内建模块） |
| `../frontend/head.rkt` | 生产：`classify-head` |
| `../frontend/reader.rkt` | 生产：默认 reader |
| `../../lang/rt/reader.rkt` | 生产：rt 语言 reader（独立 tokenizer，core s-exp + 注入 `require`） |
| `../../lang/rt/syntax.rkt` | 生产：`rt-syntax` host module（Racket 宏） |
| `binding/example.rkt` | 3 模块例子（宏 / 值 / 重导出 / only-in / replace / 诊断） |
| `binding/golden.rkt` | 绑定/接口产物断言 |
| `binding/dump.rkt` | 绑定/接口产物打印 |
| `phase/phase.rkt` | phase 参考模型：transformer 值、`begin-for-syntax` 体、phase 索引查找 |
| `phase/example.rkt` | p1（宏 + `begin-for-syntax` + 值）/ p2（for-syntax 导入 + 用宏） |
| `phase/golden.rkt` | phase 产物断言 |
| `phase/dump.rkt` | phase 产物打印 |
| `head/head.rkt` | head 分类参考：protocol / macro / prelude / core / variable / opaque |
| `head/golden.rkt` | head 分类断言 |
| `head/policy.rkt` | 展开策略数据：datum barrier = `quote` / `quote-syntax` |
| `head/policy-golden.rkt` | 展开策略断言 |
| `reader/reader.rkt` | core datum + reader-spec + `normalize`（参考模型，不是共享库） |
| `reader/example.rkt` | rt / scheme 两套 reader-spec 与同一批 raw token |
| `reader/golden.rkt` | reader 输出是 core s-exp |
| `reader/dump.rkt` | raw -> core 打印 |

```sh
racket compiler-rebuild/spec/binding/golden.rkt
racket compiler-rebuild/spec/binding/dump.rkt
racket compiler-rebuild/spec/phase/golden.rkt
racket compiler-rebuild/spec/phase/dump.rkt
racket compiler-rebuild/spec/head/golden.rkt
racket compiler-rebuild/spec/head/policy-golden.rkt
racket compiler-rebuild/spec/reader/golden.rkt
racket compiler-rebuild/spec/reader/dump.rkt
```

`tests/run.rkt` 跑 `binding/golden`、`phase/golden`、`head/golden`、
`head/policy-golden`、`reader/golden`。

## 数据形状

### 请求（producer 写，定义在 `frontend/binding.rkt` / `frontend/interface.rkt`）

```scheme
(def-req phase space name-id form-index origin)
;; phase      : 0 | 1                绑定所在 phase
;; space      : value | type | macro
;; name-id    : 带 scope 的 identifier
;; form-index : module body 里的位置
;; origin     : source | macro | prelude

(require-req spec paths spaces phase origin replace? form-index)
(provide-req phase specs origin replace? form-index)
;; provide-req 的 phase：0 = 普通 provide，1 = (provide (for-syntax ...))
```

`def-req` 是**唯一**的定义请求形状。展开器为 `#%define-values` / `#%define-syntaxes` 生产它，语言 consumer 为 `define-var` / `struct` / `asm label` 生产它。没有"所有权"，只有"生产者清单"。

### surface 只有名字，space 在内部

用户语言的 require/provide 只用裸名字：

```scheme
(provide inc base)
(require (only-in lib inc))
(require (rename-in lib [inc plus]))
```

`value` / `type` / `macro` / `label` 是内部数据字段，不是用户必须写的 selector。
同名需要区分时用 `rename-in` / `rename-out`，space 仍然分开。
模块内冲突默认报错；只有显式 `(replace ...)` 才能顶掉旧绑定/导入/导出，
并且 scope 表和 `effective-defs` 必须同步。详见 `../../design-rebuild/module-names.md`。

### 事件（纯 pass 写）

```scheme
(binding-event phase space hname name scope-ids form-index origin source-path)
;; origin = source | macro | prelude | imported
;; source-path = #f（本地定义）| provider path（导入）
;; export 时 origin != imported 记为 defined

(export-event name space hname phase kind type origin)
;; kind/type 来自 consumer 的 declaration；没有就是 unknown

(diagnostic who msg srcloc form)   ; frontend/diagnostic.rkt
(module-interface path lang exports imports)
(declaration kind type)        ; hash[hname -> declaration] 是 consumer 的输入
(host-module path lang interface transformers)
;; interface    = module-interface
;; transformers = phase1-store
;; 与源码 module 同形状；expand-program 用 #:host-modules 显式解析路径
```

定义和导入共用 `binding-event`：`source-path` 区分来源。解析用和 `common/scope.rkt` 相同的"最大子集"规则，但表是参数，不是藏在 scope 里的可变 hash。

## 三个纯 pass

```scheme
(assign-identities def-reqs path base-scope-ids [defined-table])
  ;; -> (values binding-event* defined-table)
  ;; defined-table : hash[defined-sym -> (source-symbol . scope-ids)]
  ;; 可打印、可跨生产者传递：展开器先分配它看到的定义，语言 consumer 接着传下去

(resolve-imports require-reqs interface-db defs importer-scope-ids initial-env)
  ;; -> (values imports effective-defs diagnostics)
  ;; effective-defs = defs 减去被 (replace (require ...)) 顶掉的本地定义
  ;; 未匹配的 only-in / rename-in / except-in 名字 -> diagnostic
  ;; 导入冲突、导入与本地定义冲突 -> diagnostic（replace 可替换）

(resolve-provides provide-reqs defs imports initial-env [declarations])
  ;; -> (values exports diagnostics)
  ;; 未定义 -> diagnostic；prelude/core 名字 -> 显式 diagnostic（MO4），不再静默丢弃
  ;; 同 hname 重复导出合并；不同 hname 冲突 -> diagnostic，replace 可替换
```

## phase 页定下的规则

```scheme
(transformer-def macro-hname eval-phase form-index)
;; 宏绑定在 phase 0；transformer 的值在 eval-phase = binding-phase + 1 求值

(phase-body phase definitions)      ; 一个 module 的所有 begin-for-syntax 一个体
(phase-plan phase definitions eval-order)
;; definitions = 全部槽（先分配）；eval-order = RHS 求值顺序
;; 两者分开就是 letrec：多个 begin-for-syntax 属于同一个体

(phase1-store values)               ; hash[hname -> opaque]；唯一的不纯边
```

纯 pass / 查询：

```scheme
(transformer-defs-of bindings)      ; 本地宏 -> transformer-def（导入不给）
(collect-phase-body phase def-reqs) ; 把该 phase 的定义收集成一个体
(plan-phase-body body bindings)     ; slots 先于 eval-order
(syntax-local-value id bindings transformers phase)  ; phase 显式
(free-identifier=?-at a b bindings phase space)      ; phase 显式
```

`phase/golden.rkt` 验证：

- p1 的 `begin-for-syntax` 形成 `(phase-body 1 (f g))`，plan 的 slots 和 eval-order 都是 `[f g]`；多个 form 合成一个体；
- `(transformer (module-ref p1 0 twice) 1 0)`：绑定在 phase 0，值在 phase 1；
- p2 的 `(require p1)` 只导入 phase-0 的 `twice`/`base`，`(require (for-syntax p1))` 只导入 phase-1 的 `f`/`g`；
- `syntax-local-value twice 0` 得到 transformer，`syntax-local-value twice 1` 是 `unbound`（不跨 phase 泄漏）；
- `(for-syntax (only-in p1 twice))` 得到 `phase mismatch` diagnostic。

## reader 层：把非 s-exp 消灭在宏之前

core datum 只有：

```scheme
core-datum := nil | symbol | integer | boolean | (core-datum . core-datum)
;; nil 是唯一的空表；所有 list（code 和 data）都以 nil 结尾
;; (1 2) = (1 . (2 . nil))
;; '() 直接规范化为 nil，不生成 (#%quote nil)
```

reader 输出里不再有 string / char / bytes / vector / quote 简写；非统一写法
`"..."` / `#\...` / `#x...` / `#(...)` 都不进入核心。能直接变成 atom 的
（integer / boolean / nil / `#x`）直接变成 atom；其余变成保留 `#%` 前缀的
**编译器求值形式**（不是宏）。求值 `#%...` 形式后得到 char / string /
bytevector / vector / quoted datum atom。自求值的 core atom 外层 quote 直接消掉：

```scheme
'()        -> nil
'x         -> (#%quote x)
'(1 2)     -> (#%quote (1 2 . nil))   ; core->datum 显示为 (#%quote (1 2))
'5         -> 5
'#t        -> #t
#x10       -> 16                ; 十六进制直接变成 integer atom
#\A        -> (#%utf8 A)         ; rt：保留 surface 名
           -> (#%char A)         ; scheme
#\wow      -> (#%utf8 wow)       ; 名字/码点由语言 tokenizer 决定
           -> (#%char wow)
"abc"      -> (#%bytes 97 98 99) ; rt
           -> (#%string 97 98 99); scheme
#(1 2)     -> (#%vector 1 2)
#u8(1 2)   -> (#%bytes 1 2)
```

char 的 payload 是 `symbol | integer`：reader **不调用 `char->integer`**。
它保留 tokenizer 给出的 surface 名（如 `A`、`wow`），或者 tokenizer 已经算好的
码点；名字/码点的语义、合法性和最终字面量 lowering 都属于语言层。

`#%...` 是显式的编译器求值约定：reader 只产生普通 s-exp list，expander 不解释
它们，核心求值器把 `#%utf8` / `#%string` / `#%bytes` / `#%vector` / `#%quote`
求值成 atom。语言只决定 payload 的含义和合法性。

核心语法树的 list 以 `nil` 结尾，不再是 host `'()`；`common/syntax.rkt` 已加
`syntax-nil?` / `syntax-end?` / `make-syntax-nil`，`stx->list`、`make-syntax-list`
和展开器的 list 遍历都已改成 `syntax-end?`。`stx->datum` 是 host 视图：把
nil 结尾的链显示成普通 list，空表显示成 `nil`。

语言差异只在 `reader-spec` 这张数据表里：

```scheme
(reader-spec lang
  quote-head quasiquote-head unquote-head unquote-splicing-head
  char-head string-head bytes-head vector-head
  inject-requires)
```

- reader 同时把 `inject-requires`（例如 `(rt-syntax)`）注入 module 头；
  `#%utf8` / `#%string` / `#%bytes` / `#%vector` / `#%quote` 这些是**显式的
  编译器求值形式**，不是宏：expander 留作 opaque，核心求值器把它们求值成原子；
  `rt-syntax` 本身是 `lang/rt/syntax.rkt` 里的 host module，用 Racket 过程写，
  不用 rt/Scheme 宏语言，只放真正的语言语法糖（目前是 `cond`）；
- `#%` 前缀是保留命名空间，用户绑定不能占用；
- srcloc 跟着 surface token 走到生成的 `#%...` 形式上；
- `normalize : raw-token × reader-spec -> core-syntax` 是纯函数，raw token 也是
  可打印数据；
- form spine 和 list 都以 `nil` 结尾，`core->datum` 只是把 nil 结尾的链渲染成
  普通 list 的显示视图；`core-datum?` 接受 nil 结尾、拒绝宿主 `'()`。

**与 E 的关系**：reader 规范化之后，宏模式里不再出现 char/string/vector 字面量，
`E` 的 pattern 语言缩小为 core s-exp + ellipsis 规则；ellipsis 语义仍然要定，但
可以晚点做。

**实现策略**：`frontend/reader.rkt` 是编译器自带的默认 reader；每个语言**独立**
写自己的 reader，不共享 tokenizer/normalizer。`spec/reader/reader.rkt` 里的
`reader-spec` / `normalize` 只是形状参考（不同语言对同一 surface 的规范化约定），
不是必须调用的库。

默认 reader 已经改成 `nil` 结尾；语言 reader 之后按同样的 spine 约定把
`#%...` 形式和注入的 `require` 交给 expander。module 头注入、`#%` 保留检查还在
语言 reader 侧，不在前端。

## 展开策略（已定 a）

保持简单：**宏位置 = 所有非 barrier 位置**，barrier 只有 `quote` /
`quote-syntax`。语言形式如果有 datum 位置，由语言自己 `quote` 保护。

```scheme
(default-policy)   ; (expansion-policy (quote quote-syntax))
(walk-children? policy head-ref)
```

- barrier 只在 head 解析到 core form `quote`/`quote-syntax` 时生效；被同名
  局部绑定遮蔽后就不是 barrier，和普通标识符一样。
- 宏可以被 module 绑定遮蔽（head 分类按绑定走），只有模块协议形式按拼写保留。
- 语言形式整体是 `opaque`，前端仍然会走进去；这是 (a) 明确接受的代价。
- `frontend-test.rkt` 里 `(quote (q))` 不展开、`(list (q))` 展开，就是这条规则的
  end-to-end 断言。

**后续路线（不在本 slice）**：语言内置宏不再是隐式 prelude。它们变成普通外部
module，语言读取器用自己的 read rule 自动在 module 头加 `require`；编译器只提供
通用机制（reader/expander/require/provide），不内置任何语言宏。这样
`#:language-preludes` 这类按 profile 注入宏的入口也会一起消失。

## head 分类

`walk!` 不再按符号名分派。每个 form 的 head 先分类成数据：

```scheme
(head-ref kind symbol binding tag)
;; kind = protocol | macro | prelude | core | variable | primitive | opaque
(classify-head head bindings initial-env phase context)
;; context = module-top | expression
```

两条不同的规则，不能混：

1. **模块协议形式按拼写保留**（`require` / `provide` / `replace` /
   `layout-bind` / `bind-rt-entry`，12 §2）。宏生成的 `require` 带 intro
   scope，仍然按拼写认；同名宏/定义不得遮蔽它。
2. **其它 head 按绑定解析**。core form 在显式 initial env 里，所以
   `(define begin 1)` 之后 `(begin 1 2)` 是 `variable`，不是定义上下文的
   splice。`#%define-values` / `if` / `quote` 同理。

`opaque` 不是错误：前端对这个 head 没有绑定，这正是语言形式（`define-var`、
`struct`、asm 指令……）的正常状态。后续由 consumer 决定。`'ambiguous` 变成
`diagnostic`，不再静默当普通应用。

## 错误契约

pass 只返回 `(listof diagnostic)`，不调 `raise`。边界处：

```scheme
(diagnostics->syntax-failure ds)  ; #f 或 syntax-failure（exn:fail 子类型）
(raise-diagnostics! ds)           ; ds 为空时无操作
```

这样 `exn?` / `exn:fail?` / `with-handlers` / `check-exn` 都能正常工作，
同时每个错误在成为异常之前都是可打印、可收集、可比较的数据。旧的
`syntax-exn` 是裸 struct，捕不到，已经由这条规则取代。

## 接入状态

已接入 `frontend/`：

- `frontend/head.rkt`：`walk!` / `handle-replace!` 按绑定分类，不再按符号分派；
- `frontend/error.rkt`：`syntax-exn` 是 `exn:fail` 子类型；
- `expand-module`：`assign-identities` 分配身份，`module` 带
  `definitions`（`def-req`）、`bindings`（`binding-event`）、
  `import-bindings` 和装配好的 `iface`（`module-interface`），source order；
  不再带 exports namespace；
- `expand-program`：宏导入走 `resolve-imports`（`#:spaces '(macro)`），
  provider interface 直接取模块的 `iface`；require 只解析一次，
  模块数据和 graph 共用同一份 `import-request`；
- `provide` 走 `resolve-provides`（`#:spaces '(macro)`）：macro 导出、冲突、
  `all-defined-out` / `all-from-out` / rename / prefix / except 都已接；
  expander 同时给宏提供 `declaration`（kind = macro）；
  value/type/label 的 provide 在这个 pass 里被跳过（deferred），留给 consumer；
- 策略 (a)：`quote`/`quote-syntax` 之外都走；
- `phase1-store` 是 `frontend/phase1-store.rkt` 中的不可变数据，作为参数
  穿过 `expand-module` / `expand-program`，最终放在 `program` 里；没有任何
  可变宏表逃出展开阶段；
- `lang/rt/reader.rkt`：独立 rt reader（自己的 tokenizer，不调用默认 reader），把
  string/char/bytes/vector/quote 规范化为显式 `#%...` 求值形式（`#x` 直接变
  integer atom），char 保留 surface 名（如 `#\wow` -> `(#%utf8 wow)`），并在
  module 体前注入普通 `(require rt-syntax)`；
- `frontend/host-module.rkt` + `lang/rt/syntax.rkt`：host module 与源码
  module 共用 `module-interface` / `phase1-store` 形状；`expand-program`
  通过显式 `#:host-modules` 表解析 reader 注入的路径。`rt-syntax` 目前
  提供 `cond`（port 自 `compiler/lang/rt/prelude.rkt`，含 `else` / test-only /
  `=>`）。`#%...` literal 形式不进 rt-syntax：它们由核心求值器求值成 atom。

已在 v1 简化：

- 模块环境 pass：所有定义先安装 binding，再展开 body；宏支持前向引用；
- 所有 `begin-for-syntax` 合成一个 module-wide phase-1 body；
- `#:language-preludes` 已删除。语言内置宏就是普通模块；reader 负责注入
  `require`，expander 只有一个隐式入口也没有。

## 本 slice 定下的语义

- **phase 是显式字段**。宏绑定在 phase 0；transformer 的**值**在 phase 1 求值并存到独立的 `phase1-store`（见 phase 页）。不再从 `ectx` 推断。
- **身份分配是纯 fold**：`defined-table` 是 immutable hash，作为参数传入、作为返回值传出。源码写的名字保持原名；宏引入的名字得到 `x.1`。`example.rkt` 里 lib 的宏由"展开器"分配、值由"consumer"接着分配，演示这条链。
- **导入是别名**：`hname` 指向原 module 的 `(module-ref path phase defined-sym)`，`source-path` 记录实际 provider。所以 `mid` 重导出 `lib` 的宏后，`app` 拿到的身份仍然是 `(module-ref lib 0 inc)`。
- **`all-defined-out` 只看 defs**，`all-from-out` 只看 imports，符合 `12 §5.2`。
- **`replace` 是 request 的字段**，不是语法包装；冲突替换发生在 pass 内，并显式返回被替换后的 `effective-defs`。

## 故意不在本 slice 里

- layout / asm 的 protocol 事件（`layout-bind` / `bind-rt-entry`）：形状类似，单独一轮。
- parse / typecheck 的 declaration 内容：`declaration` 只有 `kind`/`type` 两个槽，具体 payload 由类型层定。
- transformer 闭包与 phase-1 求值器：唯一必须"不纯"的边，已由显式
  `phase1-store` 包住；闭包本身仍是 opaque 值。

## 硬规则

1. 一个 stage 是纯函数，输出只依赖输入。
2. 跨 stage 只传本文件里的数据（或 `stx`）；不传可变 hash、不传"边展开边填"的半成品。
3. 每个产物都有 `->datum`。
4. 解析不到的名字是 `diagnostic`，不是被丢掉的项；`diagnostic` 只在边界变成 `exn:fail`。
5. 新增信息时先加字段/加 pass，而不是在某个阶段偷偷查全局状态。
