# 03 · Scope 与 Binding：结构、算法、卫生

## 1. 设计目标

宏系统的核心问题不是“文本替换”，而是：

> 一个标识符到底绑定到哪个定义？

这个项目不用“改名”，也不用 `original?` 标记，而是用 **scope set + binding table +
最大子集解析**：

- 每个标识符携带一个不可变 scope 集；
- 每个绑定挂在它 scope 集的“最大 scope”上；
- 解析时，在标识符携带的 scope 中找“绑定 scope 集是标识符 scope 集子集”的候选；
- 取极大候选；唯一则成功，多个不同极大则 ambiguous。

遮蔽、卫生、宏引入、局部作用域，全部由同一套算法表达。

---

## 2. 数据结构

```racket
(struct scope (id kind [table #:mutable]))
;; id    : 单调递增、永不复用
;; kind  : 'module | 'local | 'macro | 'prelude（只用于诊断/结构）
;; table : phase → space → symbol → hash[scope-key → binding]

(struct scope-set (scopes key) #:transparent)
;; scopes : 按 scope id 降序排列的 scope 列表
;; key    : 对应的 id 列表，也是 hash key

(struct binding (kind payload hname) #:transparent)
;; kind    : 'variable | 'transformer | 'type | 'core-form | 'primitive
;; payload : 依 kind 而定
;; hname   : 绑定身份；value/type binder 应显式给
```

`scope-key` 是**降序的 id 列表**，例如：

```text
module scope id = 1, prelude scope id = 0
→ scope-set key = (1 0)       ; 降序
```

`add-binding!` 实际挂载点：

```text
sc = scope-set-max(scopes)    ; 最大 id，即列表头
sc.table[phase][space][sym][scopes.key] = binding
```

### 2.1 为什么降序 + max 挂载

三个性质一起工作：

1. **降序**：`scope-set-max` 就是列表头，O(1)。
2. **max 挂载**：绑定只存在“它自己的 scope 集的 max scope”里。
3. **子集解析**：如果一个绑定的 key 是标识符 key 的子集，那么这个绑定的 max scope
   一定在标识符携带的 scope 列表里。因此解析只需要访问标识符自己的少数几个 scope，
   不需要扫描全局所有 scope。

这也是“新绑定遮蔽旧绑定”的来源：

```text
旧绑定 key = (1)           ; 在 module scope
新绑定 key = (2 1)         ; 在 local scope，包含旧 scope
标识符 key = (2 1)
候选: (1), (2 1)
(1) 是 (2 1) 的 proper subset
极大候选只有 (2 1) → 新绑定胜出
```

没有删除旧绑定，也没有“最近 scope 优先”的启发式。

---

## 3. scope-set 操作

`common/scope.rkt` 提供：

| 操作 | 语义 | 复杂度 |
|---|---|---|
| `scope-set-add s sc` | 加入 scope；已存在则原样返回 | O(k log k)（重新排序） |
| `scope-set-remove s sc` | 移除 scope | O(k log k)（重新排序） |
| `scope-set-flip s sc` | 有则删、无则加 | O(k log k) |
| `scope-set-member? s sc` | 是否包含 | O(k) |
| `scope-set-subset? a b` | `a.key ⊆ b.key` | O(k_a + k_b) |
| `scope-set=? a b` | key 相等 | O(k) |
| `scope-set-max s` | id 最大的 scope | O(1) |
| `scope-set-max-id s` | 最大 id | O(1) |
| `scope-set-empty? s` | 空集 | O(1) |

`k` 是 scope set 大小，通常很小（几个到几十个）。

`scope-set-subset?` 的实现就是两个降序列表的归并：

```racket
(define (scope-set-subset? a b)
  (let loop ([a (scope-set-key a)] [b (scope-set-key b)])
    (cond
      [(null? a) #t]
      [(null? b) #f]
      [(= (car a) (car b)) (loop (cdr a) (cdr b))]
      [(< (car a) (car b)) (loop a (cdr b))]
      [else #f])))
```

因为 id 唯一且降序，不需要 set 结构；列表归并已经足够。

---

## 4. 添加绑定

```racket
(add-binding! scopes space sym b [phase 0] [override? #f])
```

算法：

```text
1. scopes 必须是 scope-set，且非空
2. space ∈ {value, type, macro}
3. sc = scope-set-max(scopes)
4. key = scopes.key
5. sym-tbl = sc.table[phase][space][sym]
6. 如果 key 已存在:
      override? = #t → 替换
      override? = #f → 报 duplicate definition
   否则写入
```

几个关键点：

- **不能往空 scope set 加绑定**。定义必须至少有一个 scope。
- 同一个 `{phase, space, sym, scopes}` 重复定义是错误，不能静默覆盖。
- 唯一允许覆盖的是显式 `override`，由模块协议形式 `override` 传入 `override? = #t`。
  语言内部的重复定义由语言 consumer 自己检查。
- `make-binding` 可以自动生成一个 hname；但 value/type binder 应显式给 hname，
  这样下游不用从 payload 猜身份。

示例：

```text
模块作用域 id=1，prelude id=0
install-macro! 用 (scope-set-add empty module-scope)
  → 绑定 key = (1)

body 里的标识符带 (1 0)
  → 候选 key (1) 是 (1 0) 的子集
```

---

## 5. 解析算法

### 5.1 入口

```racket
(resolve id phase space initial-lookup)
;; → binding | #f | 'ambiguous
```

`id` 必须是 identifier（syntax 且 `e` 是 symbol）。`space` 是 `'value` / `'type` / `'macro`。
`initial-lookup` 是 `(phase space symbol → binding | #f)`，通常是 initial-env 的查表函数。

### 5.2 候选收集

伪代码：

```text
id-key = id.scopes.key
sym    = id.e
candidates = []

for sc in id.scopes (降序):
  sym-tbl = sc.table[phase][space][sym]
  if sym-tbl:
    for (key . binding) in sym-tbl:
      if key ⊆ id-key:
        candidates += (key . binding)

if candidates is empty:
  return initial-lookup(phase, space, sym)   ; 可能 #f
```

为什么只访问 `id.scopes` 里的 scope？

> 如果绑定 key 是 id-key 的子集，那么绑定 key 的 max id 一定在 id-key 中；
> 而绑定挂在它的 max scope 上，所以那个 scope 一定在 `id.scopes` 里。

这是整个算法能高效工作的关键。

### 5.3 最大子集（maximal subset）

```text
maximal = candidates 中，key 不被任何其他候选 key proper subset 的那些项
```

然后：

| 情况 | 结果 |
|---|---|
| 空 | `initial-lookup` 的结果，可能 `#f` |
| 唯一 key | 对应 binding |
| 多个极大，但 key 全部相同 | 取第一个（同 key 不应有多个 binding） |
| 多个极大，key 不同 | `'ambiguous` |

“proper subset” 排除自己；`key` 相同不算 proper subset，所以同 key 的重复候选不会互相淘汰。

### 5.4 例子

假设：

```text
prelude id = 0
module  id = 1
local   id = 2
intro   id = 3

prelude 宏 cond      key = (0)
模块定义 cond        key = (1)
用户局部 x           key = (2 1 0)
宏引入局部 x         key = (3 2 1 0)
```

场景 A：模块体里的 `cond`，id key `(1 0)`

```text
候选: (0) prelude, (1) module
(0) ⊂ (1)
极大: (1)  → 模块定义胜出
```

场景 B：用户引用的 `x`，id key `(2 1 0)`

```text
候选: (2 1 0) 用户 local
极大: (2 1 0) → 用户 local
```

场景 C：宏引入的 `x`，id key `(3 2 1 0)`

```text
候选: (2 1 0) 用户 local, (3 2 1 0) 宏 local
(2 1 0) ⊂ (3 2 1 0)
极大: (3 2 1 0) → 宏 local
```

场景 D：两个 sibling scope（为了突出 sibling，这里省略共同的 module/prelude id）：

```text
绑定 A key = (2 0)
绑定 B key = (3 0)
标识符 key = (3 2 0)

A 和 B 互不包含
极大: A, B → ambiguous
```

把 module/prelude 加回来，实际 key 会类似 `(2 1 0)` 和 `(3 1 0)`，结论不变。
这就是为什么“同一层两个 scope 都定义了同名”不会按“谁后加谁赢”处理，而是直接 ambiguous。
要消除歧义，需要把其中一个绑定放进更具体的 scope，或用 `override`/改名。

### 5.5 initial-env 的 fallback

`initial-env` 不是 scope 表，而是最后的 fallback：

```text
scope 候选为空 → initial-lookup(phase, space, sym)
```

它保存：

- phase-0 core forms；
- phase-1 core forms；
- P1 原语；
- boot/prelude 宏（`boot-prelude.rkt`）。

用户模块定义和导入绑定通过 scope 子集关系遮蔽它们；`require` / `provide` /
`layout-bind` / `bind-rt-entry` 是保留协议名，不应被同名定义遮蔽。

### 5.6 三个 space

| space | 内容 | 典型查询 |
|---|---|---|
| `value` | 变量、函数、core form、primitive | 表达式头/变量位置 |
| `type` | 类型名 | 类型位置 |
| `macro` | transformer | 宏头/宏标识符 |

phase-0 head 解析顺序：

```racket
(resolve-head-binding id ctx)
  = resolve macro space
    if transformer → 宏
    else resolve value space
```

即：**head 位置先宏后值**。类型位置由语言消费者用 `'type` 查，不在通用展开器里。

---

## 6. 标识符相等与绑定身份

### 6.1 hname

```racket
(struct hname (space id spelling))
```

- `space`：身份空间，如 `'value` / `'type` / `'macro` / `'field` / `'vreg`；
- `id`：真正身份（局部 key、module-symbol、label-chain、field 描述等）；
- `spelling`：原始 symbol，仅用于诊断/显示。

`binding-identity=?` 比较 hname：

```racket
(define (binding-identity=? a b)
  (and (binding? a) (binding? b)
       (hname=? (binding-hname a) (binding-hname b))))
```

### 6.2 free-identifier=?

```text
resolve(a) and resolve(b)
  两边都未绑定 → 比较符号拼写
  一边绑定一边未绑定 → #f
  两边都绑定 → 比较 hname
```

`space = 'all` 时对 `value` / `type` / `macro` 三个 space 都做，并且要求匹配的绑定对
全部身份相等。`free-identifier=?` 是宏 literal 匹配的唯一依据，ambiguous 会报错；`space` 参数默认是
`'value`，宏匹配通常显式传 `'all`。

### 6.3 bound-identifier=?

```text
(eq? (stx-e a) (stx-e b))
and
(scope-set=? (stx-scopes a) (stx-scopes b))
```

只用于“同名同 scope 集”的重复检查，不做绑定解析。

### 6.4 局部 key

局部绑定用 `key`：

```racket
(struct key (name id))
```

`make-key` 递增 id。`key` 只用于局部变量；模块级身份是 `module-symbol`，
类型身份是 label chain，字段有 field hname。所有绑定敏感比较最终都走 hname。

---

## 7. 卫生宏：双重 flip

### 7.1 算法

```text
输入 syntax S
  │
  ├─ flip(S, intro)        ; 给 S 的每个节点加 intro（已有则删）
  │
  ▼
S⁺
  │
  ├─ transformer(S⁺)       ; 宏代码运行，返回 output
  │
  ▼
O
  │
  ├─ flip(O, intro)        ; 再 flip 一次
  │
  ▼
O⁺ = 展开结果
```

净效果：

| 节点来源 | transformer 看到前 | 输出 flip 后 | 最终 |
|---|---|---|---|
| 输入 S 的节点 | 有 intro（第一次 flip 加的） | 去掉 intro | **不变** |
| transformer 新造、无 intro 的节点 | 尚未产生 / 无 intro | 加上 intro | **有 intro** |

因此：

- 使用点输入的标识符保持使用点 scope；
- 宏模板引入的标识符获得一个全新的 `intro` scope；
- 两者 scope 集不同，解析到不同 binding。

这不是文本替换后改名，而是给“宏这次展开”一个唯一 scope。嵌套宏展开会叠加多个 intro scope，
所以不同宏、不同展开点的引入物也不会互相串。

### 7.2 `syntax-rules` 的定义点上下文

`syntax-rules` 的模板不是用使用点上下文构造的，而是用规则定义时的 syntax 作为 `defctx`：

```racket
(expand-template tmpl bindings defctx)
  ...
  (datum->syntax defctx sym)     ; 引入的自由标识符带定义点 scope
```

所以：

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

`m` 展开出的 `helper` 带定义点 scope（lib 的 module/prelude + intro），
不会解析到 app 里同名 `helper`。`hygiene-test.rkt` 的第 3 个测试就是检查这一点：
`call-expr` 的 target 是 lib 的 helper key。

### 7.3 宏引入的绑定

`hygiene-test.rkt` 第 1、2 个测试：

```scheme
(module m rt
  (define-syntax wow (syntax-rules () ((_ ) (define (s64 a) 0))))
  (define-fun (fn ()) s64
    (define (s64 a) 1)
    (wow)
    (return a))
  (provide fn))
```

- 用户 `a` 的定义和引用：key 相同；
- 宏 `wow` 引入的 `a` 定义：key 不同；
- 用户 `(return a)` 仍然解析到用户的 `a`。

另一个方向：

```scheme
(define-syntax wow
  (syntax-rules () ((_ ) (begin (define (s64 a) 0) (return a)))))
...
(wow)
```

宏引入的 `define a` 和 `return a` 都带同一个 intro scope，所以宏内部引用解析到宏自己的 binder，
而不是用户的 `a`。

### 7.4 模块级同名与 provide

宏引入的模块级定义也带 intro scope。`declare-rt-module` 用声明 id 的 `stx-scopes` 安装绑定，
`resolve-rt-provides` 用 provide id 的 `stx-scopes` 解析。因此：

- 源码里的 `(provide a)` 解析到源码定义的 `a`；
- 宏引入的同名 `a` 不会被误导出。

`hygiene-test.rkt` 第 4 个测试覆盖这一点。

### 7.5 相关 phase-1 原语

| 原语 | 作用 |
|---|---|
| `syntax-local-introduce(s)` | 对当前所有 introduction scope 做 flip |
| `generate-temporaries(ids)` | 新 `macro` scope + 新临时符号，生成新鲜标识符 |
| `syntax-local-context()` | 当前上下文 `'expression` / `'module` / `'top-level` |
| `syntax-local-phase-level()` | 当前 phase |
| `syntax-local-value(id, phase)` | 取宏的编译期值（transformer） |
| `local-expand(id, ctx)` | 只展开 head，直到 core form 或非宏变量 |

`apply-transformer` 会把当前 `intro` 压入 `current-introduction-scopes`，所以宏代码里调用
`syntax-local-introduce` 能操作正确的引入 scope。

---

## 8. Scope 拓扑

### 8.1 整体

```text
initial-env（不是 scope；最后 fallback）
  ├─ phase-0 core forms
  ├─ phase-1 core forms
  ├─ P1 primitives
  └─ boot/prelude macros
        ▲
        │  只有 scope 无候选时才查
        │
prelude scope（可选，语言 prelude 宏）
        ▲
        │
module scope（整个模块体）
        ▲
        │
local scopes（语言 binder 后续添加）
        ▲
        │
嵌套 local scopes
```

### 8.2 各层谁负责

| 层 | 谁创建 | 谁往里加绑定 |
|---|---|---|
| prelude | `expand-module-syntax` | `expand-program` 安装语言 prelude 宏 |
| module | `expand-module-syntax` | `expand-module` 装宏定义/require 宏；`lang/rt/declare` 装 value/type |
| local | `lang/rt/binders` / phase-1 `expand-lambda` | 语言 binder 或 phase-1 lambda |
| initial-env | `make-initial-env` | 静态表，不随模块变化 |

注意：通用宏展开器**不**建立语言级 module value/type 绑定。它只装宏。`define-fun` 等
语言定义留在 syntax stream，由 `declare` 用同一套 scope 表建立模块级绑定。

### 8.3 prelude 遮蔽

body 的每个 form 同时带 prelude scope 和 module scope。假设：

```text
prelude id=0，module id=1
prelude 宏 cond key=(0)
模块 define-syntax cond key=(1)
body 中 cond 的 id key=(1 0)
```

`(0) ⊂ (1)`，所以模块定义胜出。`rt-cond-test.rkt` 的 “Module definitions shadow the rt
prelude macro through the prelude scope” 就是验证这条。

语言 prelude 的宏通常用空 scope set 构造引入标识符（如 `rt/prelude.rkt` 的 `intro-id`），
输出 flip 后只带 intro，不带 module scope。这样：

- 引入的语言形式（`let`/`if`/`bool` 等）不会被误解析成用户同名绑定；
- 引入的临时变量（如 `cond-tmp`）带唯一 intro，不会和用户变量冲突；
- 真正需要解析到 core form/primitive 的名字走 initial-env fallback。

### 8.4 phase 1 的 scope

scope table 的第一维是 phase，所以同一个 scope 可以同时有 phase-0 和 phase-1 绑定：

```text
scope.table[0]['value'][sym]  ; 运行期变量
scope.table[1]['value'][sym]  ; 宏语言变量
scope.table[0]['macro'][sym]  ; transformer
```

`#%define-syntaxes` 在 phase 1 求值 RHS 时，`ectx.phase = 1`，所以 phase-1 局部 `lambda`/
`begin-for-syntax` 用 phase-1 的 local scope 和 bindings。它们不会污染 phase-0 value space。

`begin-for-syntax` 的定义：

1. 收集 body 里的 `#%define-values`；
2. 先为所有名字建立 phase-1 绑定（letrec 风格）；
3. 按顺序展开/求值 RHS，把值写进 phase-1 frame 的 box；
4. 不产生运行期 syntax。

---

## 9. 与语言消费者的交接

宏展开完成后，syntax 上的 scope 还在。语言消费者：

```text
lang/rt/declare.rkt
  - 从 forms 的 stx-scopes 取 module scope 集
  - 用 add-binding! 安装模块级 value/type 绑定
  - 用 hname 作为模块级身份

lang/rt/binders.rkt
  - 给 define-fun formals、let、block define-var、lambda formals 新建 local scope
  - 把 scope 加到 formals/body
  - 用 add-binding! 安装局部 value binding（key + hname）

lang/rt/parse.rkt
  - resolve(id, 0, space, no-initial-env)
  - 把 identifier 换成 key / hname
  - 此后 scope 不再出现在 core-expr 里
```

几个细节：

- `declare-rt-module` 用 `(stx-scopes (car forms*))` 作为 module scope 集；
  如果 forms 为空，就是空集。
- 模块级函数名先预绑定（letrec），再解析类型/签名；这样互递归函数可以前向引用。
- 宏引入的模块级定义带 intro scope，因此它的 key 是 `(intro module prelude)` 这种更具体的
  scope set，不会和源码定义冲突。
- `field-hname` 把字段声明的 scope key 编进 identity，字段引用用“最大子集”在类型的字段表里
  匹配；这是 scope 算法在字段解析上的复用。
- `parse` 之后 scope 消失；后续只认 key / hname / module-symbol。

---

## 10. 复杂度与实现注意点

### 10.1 复杂度

- `scope-set-add/remove/flip`：O(k log k)，k 是 scope 数；
- `scope-set-subset?`：O(k)；
- `resolve`：访问 id 的 scope 数 × 每个 scope 中该符号的绑定数，再做候选极大过滤
  （实现里是候选两两比较，候选通常很少）；
- 宏应用的双重 flip：整棵树复制，O(树大小) 每个宏应用；
  嵌套宏深度 d 时，总成本约 O(树大小 × d)。这是当前实现的显式取舍，没有做 Racket 的
  lazy scope propagation。

### 10.2 常见坑

1. **不要把 `initial-env` 当成 scope**。它只在 scope 无候选时 fallback；它不参与
   “最大子集”竞争，也不会被 scope 集包含。
2. **不要用“最近 scope 优先”理解解析**。多个 sibling scope 同时命中是 ambiguous，
   不是后加者胜。
3. **不要往空 scope set 加绑定**。`add-binding!` 会报错。
4. **不要静默覆盖绑定**。重复 `{phase, space, sym, scopes}` 是错误；只有 `override` 可以替换。
5. **不要用 symbol 拼写做绑定比较**。用 `resolve` / `hname` / `free-identifier=?`。
6. **不要把 hash 遍历顺序当输出顺序**。scope table 的 hash 只用于查表；输出顺序来自源码序、
   拓扑序或显式排序。
7. **`scope kind` 不决定解析**。`'module` / `'local` / `'macro` / `'prelude` 只是结构标签；
   真正决定胜负的是 id 和子集关系。
8. **`ectx-scopes` 当前不是 binder 状态**。模块 scope 直接加在 syntax 上；不要从这里找
   当前局部作用域。
9. **宏引入的标识符不一定都“新鲜”**。如果宏用 `datum->syntax` 显式使用使用点上下文，
   它可以选择捕获使用点绑定；`syntax-rules` 的默认模板上下文是定义点。
10. **`free-identifier=?` 对 ambiguous 会报错**，不会猜一个。

---

## 11. 一页总结

```text
标识符 = 符号 + scope 集
绑定   = 挂在 max scope 上，key 是整个 scope 集
解析   = 只访问标识符的 scope
         → 收集 key ⊆ id-key 的绑定
         → 取极大 key
         → 唯一则命中，多个不同极大则 ambiguous
         → 无候选则 initial-env fallback
遮蔽   = 新 scope 让新 key 成为旧 key 的超集
卫生   = 宏应用双重 flip，给引入物一个唯一 intro scope
phase  = scope table 的第一维
```

记住这五句话，基本就把握了宏前端的 scope 核心。
