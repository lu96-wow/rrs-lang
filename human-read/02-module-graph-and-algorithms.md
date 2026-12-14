# 02 · 模块图：结构与算法

## 1. 为什么模块图是“长出来的”

传统前端可以静态扫 `require` 建图，因为 `require` 只出现在文件头。这个项目不行：

```scheme
(module app rt
  (define-syntax req
    (syntax-rules () ((_ p) (require p))))
  (req lib)
  ...)
```

`require` 是宏展开的产物。因此模块依赖图必须是**展开过程的一部分**：

- 展开一个模块时，遇到 `require` 才去解析 provider；
- 如果 provider 还没展开，就先展开它；
- 如果 provider 已经在展开中，说明出现宏依赖环；
- provider 展开完成后，把它的宏导出装进当前模块的模块 scope，再继续展开当前模块。

`frontend/expand-program.rkt` 的注释写得很直接：

> There is no static "build graph then expand" step. A module is expanded on demand
> when a require is encountered.

---

## 2. 图的数据结构

`expand-program` 没有显式建 `graph` 结构，而是用几张 hash + 列表表示一次 DFS：

```racket
modules      : path → module-form      ; 输入的全部模块
source-order : (listof path)           ; 输入顺序，去重后的模块路径

states       : path → 'unstarted | 'expanding | 'expanded
interfaces   : path → module-interface
expansions   : path → module-expansion
order-rev    : (listof path)           ; 完成顺序（逆序累加）
stack        : (listof path)           ; 当前 DFS 路径，用于报环
```

这四个状态就是 DFS 的三色标记：

| 状态 | 颜色 | 含义 |
|---|---|---|
| `'unstarted` | 白 | 还没开始展开 |
| `'expanding` | 灰 | 在递归栈上，正在展开 |
| `'expanded` | 黑 | 已完成，结果已 memo |

`stack` 只保存“当前路径”，所以环错误能打印完整链条：

```text
macro require cycle: (a b c a)
```

注意：**这里没有 SCC、没有 Kahn、没有拓扑排序库**。图是隐式有向图，DFS 后序本身就是拓扑序
（对宏边而言）。任何宏环都是致命错误，所以不需要“缩点后继续”。

---

## 3. 算法主干

伪代码（和 `expand-program.rkt` 一一对应）：

```text
expand-program(forms, language-preludes):
  modules = {}
  source-order = []
  for form in forms:
    p = module-path(form)
    if p in modules: error "duplicate module path"
    modules[p] = form
    source-order.append(p)

  states = {}; interfaces = {}; expansions = {}
  order-rev = []; stack = []

  expand-one!(p):
    case states[p]:
      'expanded:
        return interfaces[p]
      'expanding:
        error "macro require cycle: " + reverse(cons(p, stack))
      'unstarted:
        states[p] = 'expanding
        stack = cons(p, stack)

        form    = modules[p]
        lang    = module-lang(form)
        prelude = language-preludes.get(lang, {})

        exp = expand-module(form,
                            require-handler = lambda(req, override?):
                                                handle-require!(p, req, override?),
                            #:prelude-macros prelude)

        macro-exports = resolve-provide-macros(exp.provides,
                                               exp.local-macros,
                                               exp.imported-macros)
        iface = make-module-interface(p, lang, macro-exports,
                                      exp.requires, exp.provides, exp.protocol)

        expansions[p] = exp
        interfaces[p] = iface
        states[p] = 'expanded
        stack = cdr(stack)
        order-rev = cons(p, order-rev)
        return iface

  for p in source-order: expand-one!(p)
  for p in source-order: expand-one!(p)   ; 防御性补扫

  order = reverse(order-rev)
  protocol = make-link-protocol(concat(protocol-from-expansion(expansions[p])
                                       for p in order))
  return program-expansion(order, interfaces, expansions, modules, protocol)
```

`handle-require!` 是 DFS 的“边遍历”：

```text
handle-require!(importer, req-form, override?):
  entries = []
  for spec-syn in cdr(req-form):
    spec  = stx->datum(spec-syn)
    paths = require-spec-paths(spec)
    for dep in paths:
      unless dep in modules: error "requires unknown module"
      if require-spec-may-import-macro?(spec):
        dep-iface = expand-one!(dep)           ; ← 递归 DFS
        entries += resolve-require-macros(spec, dep-iface.macro-exports)
      else:
        ; value/type-only require：只记录，不建立宏边
        entries += []
  install-macro-imports(entries, override?)
```

`order-rev` 是“完成顺序的逆序”（每完成一个模块就 `cons` 到表头）；最后再 `reverse`
得到完成顺序。沿**宏边**，provider 一定先完成，所以 order 中 provider 在 dependent 之前。
但这不是完整的运行期拓扑序：value/type-only require 在展开期不形成边，运行期顺序由
`driver/analyze-program` 再建一张图决定。

### 3.1 两遍扫 source-order 的意义

第一遍已经对每个 source root 调用了 `expand-one!`，因此正常情况下所有模块都会展开。
第二遍是防御性补扫：如果以后改变“source root”策略，或者某个模块在第一遍因为某种策略被跳过，
第二遍保证“每个模块最终都有 expansion/interface”。当前输入 API 里每个 form 都是 root，
所以第二遍通常是 no-op。

---

## 4. 边的分类：宏边 vs 记录边

`require` 并不是一律建宏边。`require-spec-may-import-macro?` 判断一个 require 是否**可能**
带入宏：

| require 形式 | 是否可能导入宏 | 说明 |
|---|---|---|
| `(require lib)` | 是 | 导入 lib 的所有宏 |
| `(require (rename-in lib [old new]))` | 是 | 改名后的宏 |
| `(require (prefix-in p lib))` | 是 | 前缀后的宏 |
| `(require (except-in lib name ...))` | 是 | 可能还剩下宏 |
| `(require (only-in lib (macro m)))` | 是 | 明确要宏 |
| `(require (only-in lib m))` | 是 | 裸名字可能指向宏 |
| `(require (only-in lib (value x)))` | 否 | 明确只要 value |
| `(require (only-in lib (type T)))` | 否 | 明确只要 type |

对应代码：

```racket
(define (require-spec-may-import-macro? spec)
  (may-import-macro? (parse-require-spec spec)))

(define (may-import-macro? s)
  (match s
    [(require-path _) #t]
    [(require-rename _ _) #t]
    [(require-prefix _ inner) (may-import-macro? inner)]
    [(require-only _ names) (for/or ([n names]) (name-spec-macro? n))]
    [(require-except _ _) #t]))
```

`name-spec-macro?` 的规则：

- 裸 symbol：可能；
- `(macro id)`：是；
- `(value id)` / `(type id)`：否。

这意味着：

- `(only-in lib (value x))` **不会**触发 provider 的宏展开；
- 但 `module-expansion.requires` 仍然保存原始 require form，供后续 value/type 分析使用；
- 如果 provider 最终没被任何宏边拉进来，第一遍 source-order 会把它当 root 展开；
- 如果 provider 是 `analyze-program` 才需要的，宏图里可能没有它的边，这是正常的。

### 4.1 为什么 value/type 环不在这里报

宏展开只需要宏导出。value/type 的循环依赖不会阻止宏展开：

```scheme
(module a rt (require (only-in b (value x))) ...)
(module b rt (require (only-in a (value y))) ...)
```

两个 require 都 `may-import-macro? = #f`，所以宏图没有边；两个模块都能展开。
真正的 value/type 环在 `driver/analyze-program` 的 `analyze-one!` 里用同样的 DFS 状态机检测，
错误信息是 `runtime value/type cycle`。

---

## 5. require 解析：spec → 名字集合

`frontend/modules/require-spec.rkt` 把 require spec 解析成小结构：

```racket
(struct require-path   (path))
(struct require-rename (path pairs))
(struct require-prefix (prefix inner))
(struct require-only   (path names))
(struct require-except (path names))
```

`parse-require-spec` 支持：

- 裸符号：`lib`；
- `(rename-in lib [old new] ...)`；
- `(prefix-in p lib)` / 嵌套 prefix；
- `(only-in lib name ...)`；
- `(except-in lib name ...)`；
- 不支持 `(file ...)`。

`resolve-require-macros` 只解析**宏空间**：

```text
require-path      → 全部宏导出
require-rename    → 按 pairs 改名
require-prefix    → 给每个名字加前缀
require-only      → 只保留指定名字；显式 (macro m) 时缺失会报错
require-except    → 去掉指定名字
```

注意：

- 裸名字在 `only-in` 里如果不存在，不报错（可能只是 value/type 名字）；
- 显式 `(macro m)` 不存在会报 `~a is not a macro export`；
- `rename-in` 的旧名字不存在也不报错（可能在 value/type 空间）。

安装：

```racket
(install-macro-imports entries override?)
  ; entries : (listof (cons local-name transformer))
  ; 同一个 local-name 来自两个不同 transformer → 冲突错误
```

然后 `install-require!` 把每个 entry 通过 `add-binding!` 装进**当前模块的 module scope**：

```racket
(add-binding! (scope-set-add empty-scope-set module-scope)
              'macro name (make-binding 'transformer proc)
              0 override?)
```

所以导入宏和本模块定义的宏在同一个 macro space 里竞争；`override` 包住的 require 才允许替换
同一 scope-key 的旧绑定。

---

## 6. provide 解析：本模块宏 → 接口

`expand-module` 只记录原始 provide 形式，真正解析在
`frontend/modules/interface.rkt` 的 `resolve-provide-macros`。

### 6.1 可见宏集合

```racket
visible = imported-macros ∪ local-macros   ; local 覆盖 imported
```

然后按 provide spec 物化：

| provide spec | 宏导出的含义 |
|---|---|
| `name` | 如果 `visible[name]` 是宏，导出；不是就忽略 |
| `(macro name)` | 必须是宏，否则报错 |
| `(value name)` / `(type name)` | 宏接口忽略 |
| `(all-defined-out)` | 导出本模块 `local-macros` 的全部 |
| `(all-from-out)` | 导出 `imported-macros` 的全部（当前没有 origin 追踪） |
| `(rename-out [old new] ...)` | 改名导出 |
| `(prefix-out p sub ...)` | 给子 spec 的导出名加前缀 |
| `(except-out sub name ...)` | 从子 spec 结果中去掉名字 |

`provide` 形式可以包在 `override` 里；`provide-form-datums` 会先剥掉 `override` 再取 spec。
最终：

```text
macro-exports : name → transformer
```

同一个导出名指向两个不同 transformer → `conflicting macro exports` 错误；
同一个 transformer 重复导出没问题（`eq?` 相同）。

### 6.2 接口字段

`make-module-interface` 在展开期只填 `macro-exports`；`value-exports` / `type-exports` /
`label-exports` 用默认空 hash。后续 `analyze-program` 会：

- 对 rt：`declare-rt-module` + `resolve-rt-provides` 得到 value/type exports；
- 对 asm：`parse-asm-module` 得到 label exports；
- 用 `make-module-interface` 重建一个接口，保留原 macro/requires/provides/protocol。

因此，宏图只依赖“宏接口”；value/type 图依赖“语言接口”。两张图共享模块 path 和 DFS 形状，
但边和生命周期不同。

---

## 7. 宏图与运行期图

| 维度 | 宏图 | 运行期 value/type 图 |
|---|---|---|
| 建图位置 | `frontend/expand-program.rkt` | `driver/analyze-program.rkt` |
| 节点 | module path | module path |
| 边 | 可能导入宏的 require | 可能导入 value/type 的 require |
| 展开/分析顺序 | provider 先于宏 dependent | provider 先于 value/type dependent |
| 环错误 | `macro require cycle` | `runtime value/type cycle` |
| 结果 | `program-expansion.order` | `program-analysis.runtime-order` |
| 接口 | `module-interface.macro-exports` | `module-interface.value/type/label-exports` |
| 跨 profile | 宏-only 可以跨 profile（测试覆盖） | v1 运行期 require 同 profile，由语言层约束 |

两张图都用“白/灰/黑 + DFS 后序”的同一思想，但**不共享代码**，因为边的判定、副作用和错误信息
不同。这是有意的分离：宏展开不能等 value/type 解析，value/type 分析也不应该重新触发宏展开。

---

## 8. `common/graph.rkt` 是什么，不是什么

`compiler/common/graph.rkt` 是一个**通用无向图容器**：

```racket
(struct graph (adj order) #:transparent #:mutable)
;; adj   : hasheq vertex → hasheq neighbor → #t
;; order : 插入序，仅用于确定性遍历

(make-graph)
(graph-add-vertex! g v)
(graph-add-edge! g a b)        ; 无向；忽略自环
(graph-neighbors g v)
(graph-vertices g)
(graph-degree g v)
(graph-adjacent? g a b)
(graph-reachable entry successors)   ; 不依赖 graph 结构，只做 DFS
(graph-unreachable order reachable)
```

它**不用于模块图**。原因：

- 模块图是隐式有向图，节点是 path，边带“是否宏边”的语义；
- 展开时需要副作用（展开 provider、装宏、建 interface），不是纯图遍历；
- 环错误需要 DFS 路径 `stack`，而不是简单的 visited 集；
- value/type 边要延迟到另一个阶段。

它在别处被使用：

| 使用点 | 用途 |
|---|---|
| `lang/rt/flow-cfg.rkt` | `core-reachable` / `core-unreachable`，CFG 可达性 |
| `core/bir-cfg.rkt` | BIR 块可达性、不可达块 |
| `regalloc/node.rkt` | 干涉图：节点 + 无向边 |
| `regalloc/color.rkt` | `degree-order` / `greedy-color` / `explain-color` |

所以“图算法”在这个编译器里至少有四层：

```text
宏前端      : 模块依赖 DFS（隐式有向图，宏边）
CFG         : 基本块可达性（graph-reachable + successors）
liveness    : CFG 上的数据流定点（IN/OUT，不是图容器）
regalloc    : 干涉图 + 度排序 + 贪心/Chaitin 着色
```

不要因为 `common/graph.rkt` 存在，就以为模块图也用了它。

### 8.1 其他“图状”结构

- `types/label-chain.rkt` 的 label chain 是**树/链**身份，不是图；
- `types` 的 label index 是嵌套 hash/trie，用于按 path 查类型/绑定；
- `layout` 的 region/section/symbol 是布局图，不是前端依赖图。

---

## 9. 确定性与复杂度

### 9.1 确定性

- `modules` / `source-order` 来自输入顺序；
- `order-rev` 只在模块完成时 `cons`，最后 `reverse`；
- `interfaces` / `expansions` 的 hash 只做 lookup，不用于生成输出顺序；
- `resolve-provide-macros` 遍历 local/imported hash 生成 `all-defined-out` / `all-from-out` 时，
  当前实现没有显式排序；如果需要稳定 listing，应在调用方排序或改成有序结构（S10 注意点）。
- `require-spec` / `provide-spec` 的 spec 顺序按源码列表，不按 hash。

### 9.2 复杂度

设模块数 `V`，宏 require 边数 `E`，每个模块的 provide/require spec 数为 `S`：

- 每个模块最多展开一次（state memo）：`O(V)` 次 `expand-module`；
- 每条宏边触发一次 `expand-one!`（已展开则 O(1) 查表）；
- require/provide spec 解析与筛选与 `S` 和导出表大小相关；
- `stack` 深度最多 `V`，环错误路径长度最多 `V`；
- 没有重复展开，因此不会出现指数级递归。

模块图的 DFS 本身是 `O(V + E)`；真正的成本在宏展开和 scope flip（见 03 的复杂度说明）。

---

## 10. 失败模式速查

| 现象 | 位置 | 含义 |
|---|---|---|
| `duplicate module path` | `expand-program` | 两个 module form 用了同一 path |
| `requires unknown module` | `handle-require!` | require 的 path 不在输入模块表里 |
| `macro require cycle: (...)` | `expand-one!` | 宏边成环；`stack` 给出路径 |
| `macro import ~a comes from two different bindings` | `install-macro-imports` | 两个 require 给同一名字不同宏 |
| `provide (macro ~a): not a macro` | `resolve-provide-macros` | 显式导出宏但名字不是宏 |
| `conflicting macro exports for ~a` | `resolve-provide-macros` | 两个 provide spec 导出同名不同宏 |
| `bad require spec` / `bad provide spec` | spec 解析 | 语法形状不支持 |
| `runtime value/type cycle` | `analyze-program` | 宏图之后的 value/type 图成环 |

调试时优先看：

1. `(program-expansion-order pe)`：宏拓扑序；
2. `(program-expansion-interfaces pe)`：每个模块的宏导出；
3. `(module-expansion-provides exp)` / `requires`：原始协议形式；
4. 错误里的 `stack`：环路径。
