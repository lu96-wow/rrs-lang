# 04 · 走查、不变量与调试

## 1. 一个最小模块的完整走查

输入：

```scheme
(module m rt
  (define-syntax twice
    (syntax-rules () ((_ x) (begin x x))))
  (foo (bar (twice 1)))
  (provide y))
```

### 第 1 步：reader

`read-syntax-string` 产出若干 `stx`：

- 每个节点有 `e`、空 `scopes`、精确 `srcloc`、空 `props`；
- `'`、`#(`、注释等由 reader 处理；
- 不做任何宏/绑定解释。

### 第 2 步：`expand-module`

创建 module scope（假设 id=1），给 body 每个 form 加上它。
没有语言 prelude，所以没有 prelude scope。

### 第 3 步：walk `define-syntax`

`expand-head` 看到 `define-syntax` 解析到 phase-0 的 boot 宏（`boot-prelude.rkt` 安装），
于是应用它，得到：

```scheme
(#%define-syntaxes (twice)
  (syntax-rules () ((_ x) (begin x x))))
```

`walk!` 的 `#%define-syntaxes` 分支：

1. `expand-define-syntaxes` 以 phase=1 展开 RHS；
2. phase-1 求值 `syntax-rules`，得到 transformer procedure；
3. 把 `twice` 以 transformer 绑定到 phase-0 macro space，挂在 module scope；
4. 不把 `#%define-syntaxes` 放进 `syntax-stream`。

### 第 4 步：walk `(foo (bar (twice 1)))`

`expand-head` 看 head `foo`：不是宏，返回原 form。
`expand-generic` 处理这个 form：

- head `foo` 不是 transformer/core form；
- 递归展开 list 的每个元素；
- 子节点 `(bar (twice 1))` 同理；
- 子节点 `(twice 1)` 的 head 解析到 transformer；
- `apply-transformer`：
  - 新建 intro scope（假设 id=2）；
  - 输入 `(twice 1)` flip 上 intro；
  - 调用 syntax-rules transformer；
  - 模板 `(begin x x)` 里的 `begin` 用定义点上下文构造，`x` 是 pattern variable，
    直接取输入中的 `1`；
  - 输出再 flip 掉 intro；
  - 结果 `(begin 1 1)` 继续在 `expand-generic` 中展开；
- `begin` 是 phase-0 generic core form，递归展开子节点 `1`、`1`，保持 `begin`。

最终 `syntax-stream`：

```scheme
((foo (bar (begin 1 1))))
```

`provide y` 被记录到 `provides`，不进入 syntax stream。

### 第 5 步：`module-interface`

`resolve-provide-macros` 看到 `(provide y)`：

- `y` 不是 visible macro；
- 宏接口不导出 `y`；
- 接口仍保留原始 `provides`，供语言层 later 解析 value/type。

### 第 6 步：`program-expansion`

输出：

```racket
(program-expansion
  (list 'm)
  #hash(('m . interface))
  #hash(('m . expansion))
  #hash(('m . module-form))
  protocol)
```

测试 `generic-expand-test.rkt` 的第二个用例就是宏生成 require：

```scheme
(module m rt
  (define-syntax req (syntax-rules () ((_ p) (require p))))
  (req lib)
  (provide x))
```

`expand-head` 把 `(req lib)` 展开成 `(require lib)`，module walker 记录到 `requires`，
`require-datums` 得到 `'((require lib))`。

---

## 2. 模块图走查

输入：

```scheme
(module lib rt
  (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
  (provide (macro inc)))

(module app rt
  (require lib)
  (define-var (s64 x) (inc 1))
  (provide x))
```

`source-order = (lib app)`，`modules = {lib, app}`。

### 第一遍：`expand-one!(lib)`

- state[lib] = expanding，stack = (lib)；
- 展开 lib，得到 macro-exports `{inc → transformer}`；
- state[lib] = expanded，order-rev = (lib)，stack = ()。

### 第一遍：`expand-one!(app)`

- state[app] = expanding，stack = (app)；
- 展开 app，遇到 `(require lib)`：
  - `may-import-macro?` = #t；
  - `expand-one!(lib)` → 已 expanded，直接拿接口；
  - `resolve-require-macros` 得到 `inc → transformer`；
  - `install-macro-imports` 装进 app 的 module scope；
- 继续展开 `(inc 1)`，得到 `(+ 1 1)`；
- app 完成，order-rev = (app lib)，stack = ()。

### 最终

```text
reverse(order-rev) = (lib app)
```

provider 在 dependent 前，宏可用。`expand-program-test.rkt` 的 `pe1` 验证：

```racket
(program-expansion-order pe1) ; => '(lib app)
(expanded-syntax pe1 'app)    ; => '((define-var (s64 x) (+ 1 1)))
```

### 宏生成 require

```scheme
(module app rt
  (define-syntax req (syntax-rules () ((_ p) (require p))))
  (req lib)
  (define-var (s64 x) (inc 1))
  (provide x))
```

`walk!` 先 `expand-head` 把 `(req lib)` 变成 `(require lib)`，才进入 require 分支。
所以图边是在展开过程中发现的，不是静态扫描。

### 宏环

```scheme
(module a rt (require b) (provide x))
(module b rt (require a) (provide y))
```

- expand a：state[a] = expanding；
- require b：expand b；
- b require a：state[a] = expanding → 报 `macro require cycle: (b a b)`（路径以实际 stack 为准）。

`expand-program-test.rkt` 用 `check-exn exn:fail?` 覆盖。

### value-only require

```scheme
(module a rt
  (require (only-in b (value x)))
  (provide y))

(module b rt
  (require a)
  (define-syntax m (syntax-rules () ((_ x) x)))
  (provide (macro m) x)
  (define-var (s64 x) 1))
```

`a` 对 `b` 的 require 是 `(value x)`，`may-import-macro? = #f`，所以宏图里没有 a→b 边。
但 `b` 是 source root，第一遍会展开它；`a` 也会展开。`program-expansion-order` 会包含两者，
但顺序不保证是 value/type 拓扑序。value/type 顺序在 `analyze-program` 决定。

---

## 3. 卫生走查

### 3.1 用户与宏引入同名局部

```scheme
(module m rt
  (define-syntax wow (syntax-rules () ((_ ) (define (s64 a) 0))))
  (define-fun (fn ()) s64
    (define (s64 a) 1)
    (wow)
    (return a))
  (provide fn))
```

假设 module scope id=1，wow 展开 intro id=2。

- 用户 `(define (s64 a) 1)` 的 `a`：scope key `(1)`（简化，不含 prelude）；
- wow 模板引入的 `(define (s64 a) 0)` 的 `a`：定义点 scope + intro，key 例如 `(2 1)`；
- `(return a)` 的 `a`：用户输入，key `(1)`。

用户引用 `a` 只会命中 `(1)`，不会命中 `(2 1)`，因为 `(2 1)` 不是 `(1)` 的子集。
键不同：

```racket
(check-false (equal? user-key macro-key))
(check-true  (equal? user-key user-ref))
```

### 3.2 宏内部引用自己的 binder

```scheme
(define-syntax wow
  (syntax-rules () ((_ ) (begin (define (s64 a) 0) (return a)))))
...
(wow)
```

宏展开出的 `define a` 和 `return a` 都带同一个 intro，`return a` 的 key 是 `(2 1)`，
命中宏自己的 `(2 1)`，不会命中用户 `(1)`。

### 3.3 跨模块定义点绑定

```scheme
(module lib rt
  (define-fun (helper ()) s64 (return 1))
  (define-syntax m (syntax-rules () ((_ ) (helper))))
  (provide (macro m)))

(module app rt
  (require (only-in lib (macro m)))
  (define-fun (helper ()) s64 (return 2))
  (define-fun (main ()) s64 (return (m)))
  (provide main))
```

`m` 的模板 `helper` 带 lib 定义点 scope；应用后仍解析到 lib 的 helper。
`hygiene-test.rkt` 检查 `call-expr` 的 target 是 lib 的 helper key，而不是 app 的。

---

## 4. Prelude 遮蔽走查

```scheme
(module m rt
  (define-syntax cond (syntax-rules () ((_ x) 7)))
  (define-fun (f ()) s64 (return (cond 1)))
  (provide f))
```

- `expand-module` 给 body 加 prelude scope（id=0）和 module scope（id=1）；
- 语言 prelude 的 `cond` 装在 prelude scope，key `(0)`；
- 模块的 `cond` 定义装在 module scope，key `(1)`；
- `(cond 1)` 的 id key `(1 0)`；
- 候选 `(0)` 和 `(1)`；`(0) ⊂ (1)`，模块定义胜出；
- 展开成 `7`。

`rt-cond-test.rkt` 验证最终 syntax stream 是 `(return 7)`。

---

## 5. 调试入口

### 5.1 看模块顺序

```racket
(program-expansion-order pe)
```

这是宏边意义上的拓扑序。不是完整的 value/type 顺序。

### 5.2 看宏导出

```racket
(program-expansion-interfaces pe)
(module-interface-macro-exports iface)
```

### 5.3 看一个模块的展开结果

```racket
(module-expansion-syntax-stream exp)
(module-expansion-requires exp)
(module-expansion-provides exp)
(module-expansion-protocol exp)
(module-expansion-local-macros exp)
(module-expansion-imported-macros exp)
```

### 5.4 看 scope

```racket
(stx-scopes id)
(scope-set-key (stx-scopes id))
(resolve id 0 'value (initial-lookup (make-initial-env)))
```

phase-1 里可用：

```racket
(syntax-scopes id)
(resolve id)
```

### 5.5 看环

错误信息里的 `stack` 是当前 DFS 路径；从错误消息的 `macro require cycle: (...)` 直接读。

### 5.6 跑测试

```sh
racket compiler/tests/run.rkt -c syntax -j 4
racket compiler/tests/generic-expand-test.rkt
racket compiler/tests/expand-program-test.rkt
racket compiler/tests/hygiene-test.rkt
```

---

## 6. 不变量清单

| 编号 | 不变量 | 违反时的典型症状 |
|---|---|---|
| S1 | 每个 car/cdr/vector 位置都是 syntax | `stx-e` 拿到裸 pair，后续崩溃 |
| S2 | scope id 单调递增不复用；scope set 不可变 | 旧绑定被意外“复活” |
| S3 | 先按 scope 子集解析，无候选才查 initial-env | 用户定义遮不住 prelude，或反之 |
| S4 | 宏应用双重 flip；输入不变，引入物得 intro | 宏引入的 `a` 捕获用户 `a` |
| S5 | 定义 letrec；宏定义按顺序安装 | 宏反向引用、变量前向引用行为错 |
| S7 | parse 不改 scope、不调用展开器 | scope 泄漏到 core-expr |
| S8 | phase 0 代码不在展开期执行，phase 1 代码不进入输出 | 宏语言变量出现在运行期 |
| S9 | 语言形式不是编译器内建语法知识 | frontend 里出现 `define-fun` 分支 |
| S10 | 输出顺序来自源码/拓扑序，不依赖 hash 遍历 | 同一输入两次输出顺序不同 |

---

## 7. 当前实现缺口 / 读代码时要注意

1. **module walker 是单遍的**。设计文档 `01 §8.1` 描述两遍 body 处理；当前 `expand-module`
   是顺序 `walk!`。宏定义按出现顺序安装；语言变量 letrec 在 `declare` 完成。
2. **`ectx-scopes` 当前基本未使用**。模块 scope 直接加在 syntax 上，`module-ctx` 保存
   path/scope/lang。
3. **`only-immediate?` 主要服务 phase 1**，不是当前 phase-0 module walker 的“第一遍扫描”开关。
4. **`begin-for-syntax` 只接受定义**，不进入运行期 syntax stream；没有 phase 2。
5. **`syntax-rules` / `syntax-case` 是宿主 bootstrap**：
   - 支持 literals、`_`、datum、proper/improper list、vector、每层一个 ellipsis；
   - 不支持自定义 ellipsis、模板嵌套 ellipsis、`(... ...)` 转义、fenders、quasisyntax。
6. **前端只建宏图**。value/type require 只记录，不强制 provider 展开；运行期图在
   `driver/analyze-program` 再建。
7. **跨 profile 宏导入是允许的**。`expand-program-test.rkt` 的 `pe4` 用 `scheme` 模块导出宏、
   `rt` 模块导入；运行期 value/type 的同 profile 约束在语言层。
8. **`all-from-out` 当前导出所有 imported macros**，没有 origin 追踪；设计上还需要改进。
9. **`module-interface` 的 value/type exports 默认空**，由 `analyze-program` 重建接口时填。
10. **`local-macros` / `imported-macros` 按拼写索引**，只用于 provide 解析；实际解析仍走 scope。
11. **嵌套 module 不支持**；`module` 只在 `context = 'top` 合法。
12. **phase-0 没有 `#%define-values` / `#%app` / `lambda`**；这些是 phase-1 core form。
    语言形式对通用展开器不透明。

---

## 8. 如果要扩展前端

### 8.1 新增一个语言消费者

不要改 `frontend` 的语言知识。做三件事：

1. 提供 `language-preludes`：`hash 'lang prelude-macro-table`；
2. 写 `binders`：用 `new-scope` / `add-binding!` 建立语言局部 binder；
3. 写 `declare` / `parse`：用 `resolve` 把 identifier 换成 key/hname，然后进入自己的
   core-expr / 类型检查。

### 8.2 新增一个模块协议形式

需要同步改：

- `initial-env.rkt` 的 `core-form-tags`；
- `expand.rkt` 的 `expand-generic-core` / `expand-module` 的 walk case；
- `module-expansion` 的流字段（或 protocol 流）；
- `modules/interface.rkt` 或 `modules/link-protocol.rkt` 的解析/聚合；
- 测试：宏生成形式、override、非法嵌套位置。

### 8.3 新增宏语言能力

优先加在 phase-1 primitives / `syntax-case` bootstrap 里，保持：

- 所有 syntax 构造经过 `datum->syntax` / scope 操作；
- 不直接改 `stx-scopes`；
- 新原语如果需要当前上下文，从 `current-expansion-context` 取；
- 新引入标识符要走 `apply-transformer` 的双重 flip，不要自己发明“新鲜名字”机制。

### 8.4 新增图算法

先问：这是宏图、CFG、liveness 还是干涉图？

- 宏图：不要用 `common/graph.rkt`；在 `expand-program` 的状态机里加边/状态；
- CFG 可达性：用 `graph-reachable` + 自己的 `successors`；
- 干涉图：用 `graph-add-edge!` + `regalloc/color.rkt`；
- 需要新容器时，放在 `common/`，保持“无阶段语义”。

---

## 9. 最后一页：核心架构图

```text
                         ┌─────────────────────────────┐
text ──reader───────────▶│ syntax                      │
                         │ e + scope-set + srcloc      │
                         └──────────────┬──────────────┘
                                        │
                         ┌──────────────▼──────────────┐
                         │ frontend/expand-program     │
                         │                             │
                         │  module DFS (macro edges)   │
                         │    states: white/gray/black │
                         │    stack: cycle path        │
                         │    order: postorder reverse │
                         │                             │
                         │  expand-module              │
                         │    prelude/module scope     │
                         │    macro defs → phase 1     │
                         │    require → DFS provider   │
                         │    provide → interface      │
                         │    protocol → link stream   │
                         └───────┬─────────────┬───────┘
                                 │             │
                    macro-exports│             │syntax-stream
                                 ▼             ▼
                         module-interface   lang/rt declare
                                            → binders (local scope)
                                            → parse (resolve → key)
                                            → typecheck ...
                                 │
                                 ▼
                         program-expansion
                         { order, interfaces,
                           expansions, modules, protocol }
```

核心记忆点：

1. **scope 是唯一的绑定机制**，宏展开和语言 binder 共用；
2. **宏应用是整树 flip + 一次 transformer 调用**，卫生来自 intro scope；
3. **模块图是展开时按 require 长出来的 DFS**，只对宏边做环检测和拓扑；
4. **frontend 不懂语言**，语言 prelude 是数据，语言 binder/parse 在后续边界；
5. **输出是纯数据 + syntax**，不是闭包/AST；scope 在 parse 后消失。
