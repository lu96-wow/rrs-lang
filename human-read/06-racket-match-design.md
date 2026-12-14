# 06 · Racket `match` 设计（源码阅读笔记）

> 范围：`refs/racket/racket/collects/racket/match/` 下的完整实现。
>
> 结论先行：Racket 的 `match` 不是运行时模式匹配解释器，而是一个
> **编译型模式 DSL**。它在宏展开期把模式语法解析成小的 `Pat` IR，再把
> “模式矩阵（rows × columns）”编译成普通 Racket 核心代码；匹配失败通过
> continuation 链传递。运行时只保留极薄的辅助函数（错误、相等性参数、
> hash 状态机、mutable list 等）。

---

## 1. 源码地图与总体流水线

### 1.1 文件职责

| 文件 | 作用 |
|---|---|
| `match.rkt` | 对外的 `racket/match` 入口 |
| `match/match.rkt` | 组织实现并导出 `match` 等 API |
| `match/define-forms.rkt` | 把 `match`、`match*`、`match-lambda`、`match-let`、`match-define` 等派生成核心形式 |
| `match/gen-match.rkt` | 处理 clause、`=>`、`#:when`、`#:do`，生成 `Row` 矩阵并调用编译器 |
| `match/patterns.rkt` | 模式 IR：`Pat`、`Row`、`bound-vars`、`pat-key` 等 |
| `match/parse.rkt` | 现代模式语法 → `Pat` |
| `match/parse-legacy.rkt` | 旧版模式语法 → `Pat` |
| `match/parse-quasi.rkt` | `quasiquote` 模式解析 |
| `match/parse-helper.rkt` | 解析公共工具：字面量、`ddk?`、`struct`、`?`、`app`、match-expander |
| `match/struct.rkt` | 用 match-expander 实现的 `struct*`、`==` |
| `match/compiler.rkt` | 核心：模式矩阵编译器 |
| `match/split-rows.rkt` | 按首列模式种类切分矩阵 |
| `match/reorder.rkt` | 列重排启发式 |
| `match/runtime.rkt` | 运行时支持：错误、相等性、hash 状态、mlist |
| `match/match-expander.rkt` | `define-match-expander` 与双用途宏协议 |
| `match/stxtime.rkt` | `prop:match-expander`、`prop:legacy-match-expander` 等编译期属性 |
| `match/syntax-local-match-introduce.rkt` | `syntax-local-introduce` 的包装 |

### 1.2 流水线

```text
match / match* / match-let / match-define / ...
        │  define-forms.rkt：desugar
        ▼
   clauses（模式 + rhs + options）
        │  gen-match.rkt：go / go/one
        ▼
   Row*  ── 每行：[Pat ...] + rhs + unmatch + vars-seen
        │  parse.rkt：模式语法 → Pat AST
        ▼
   Pat AST
        │  compiler.rkt：compile* / compile** / compile-one
        ▼
普通 Racket 核心代码
(let / let-values / if / cond / case / letrec + unsafe 操作)
```

---

## 2. 对外形式如何 desugar：`define-forms.rkt`

`define-forms.rkt` 是一个生成器宏，同时给新、旧两套 `match` 生成相同 API。
核心入口只有两个：

- `go/one`：单值匹配，把 `(match e [p rhs] ...)` 包装成
  `(match* (e) ...)`；
- `go`：多值/多 scrutinee 匹配，`match*`。

其余形式基本都是语法糖：

- `match` → `go/one`
- `match/values` → 先 `let-values` 解出临时变量，再 `match*/derived`
- `match-lambda` → `(lambda (tmp) (match/derived tmp ...))`
- `match-lambda*` → `(lambda args (match*/derived args ...))`
- `match-lambda**` → 用第一 clause 的参数个数生成 vars，再 `match*/derived`
- `match-let` / `match-let*` / `match-let-values` / `match-letrec`
  → 归约到 `match*` 或 `match-define-values`
- `match-define` → `match-define-values`
- `define/match` → 用 `syntax/parse/lib/function-header` 拆函数头，再变成 `match*`

两个重要设计点：

1. **`match/derived` / `match*/derived` 保留原始 `stx`**  
   错误信息和源码位置因此能指向用户写的 `match-let`、`match-lambda` 等，
   而不是 desugar 后的内部形式。

2. **`match-define-values` 在展开期算绑定变量**  
   它用 `pats->bound-vars` 得到模式会定义的变量，然后包成：
   ```racket
   (define-values (pb-ids ...)
     (let-values ([(tmp ...) rhs])
       (match*/derived (tmp ...) orig-stx
         [(pats ...) (values pb-ids ...)])))
   ```
   模式绑定哪些变量是纯编译期分析，不依赖运行时反射。

---

## 3. Clause 与 `Row`：`gen-match.rkt`

`go` 做以下事情：

1. 检查每个 clause 的模式个数与 scrutinee 个数一致；
2. 对每个模式调用 `parse` 得到 `Pat`；
3. 解析 clause 选项：
   - `#:when e rest ...` → `(if e rest ... (fail))`
   - `#:do [body ...] rest ...` → `(let () body ... rest ...)`
   - `=> id` → 记录该行的 `unmatch` 失败过程；
4. 生成 `Row`：

```racket
(struct Row (pats rhs unmatch vars-seen))
```

| 字段 | 含义 |
|---|---|
| `pats` | 当前行各列尚未匹配的模式 |
| `rhs` | 匹配成功后执行的表达式 |
| `unmatch` | `=> id` 绑定的失败过程；没有则为 `#f` |
| `vars-seen` | 当前行已经出现过的变量，用于非线性检查和 ellipsis 深度检查 |

5. 最外层生成 `outer-fail`，失败时调用 `match:error` 抛
   `exn:misc:match`，附带被匹配的值与 `srclocs`。

于是匹配问题被规约成：

> 给定一组 `Row`，按顺序尝试；某行所有列模式都匹配则执行该行 rhs，
> 否则跳到下一行。

---

## 4. 模式 IR：`patterns.rkt` + `parse.rkt`

### 4.1 `Pat` 类型

所有模式最终变成 `Pat` 的子类型：

```racket
Pat
├─ Var(v)                 ; 绑定变量
│  └─ Dummy               ; 通配符 _
├─ Exact(v)               ; 字面量，用 equal? 比较
├─ CPat                    ; 构造器模式
│  ├─ Pair(a, d)
│  ├─ MPair(a, d)         ; mutable pair
│  ├─ Null(p)             ; '()
│  ├─ Box(p)
│  ├─ Vector(ps)
│  └─ Struct(id, pred, super, complete?, accessors, ps)
├─ Pred(pred)             ; (? p)，或由 regexp/pregexp 降级而来
├─ App(expr, ps)          ; (app f p ...)，也用于多值绑定/状态传递
├─ Or(ps)                 ; (or p ...)
├─ And(ps)                ; (and p ...)
│  └─ OrderedAnd(ps)      ; 必须保序的 and
├─ Not(p)                 ; (not p ...)
├─ GSeq(...)              ; 广义序列/重复：...、..k、list-no-order 等
└─ Exact(v)
```

`Row` 也在 `patterns.rkt` 中定义。

### 4.2 `OrderedAnd`：把顺序语义放进 IR

逻辑上的合取允许重排，但很多模式有副作用或依赖固定求值顺序：

- `(and p1 p2)`；
- `(? pred q1 q2)`；
- `hash` / `hash*` 的逐步检查；
- vector 里带 `...` 的特殊形状。

解析器把它们都生成 `OrderedAnd`。编译器看到 `OrderedAnd` 就关闭后续列重排。
这样既保留优化空间，也对用户保证某些模式的顺序语义。

### 4.3 `pat-key`：构造器按绑定身份分组

```racket
(define (pat-key p)
  (cond [(Struct? p) (get-key (Struct-id p))]
        [(Box? p) 'box]
        [(Vector? p) 'vector]
        [(Pair? p) 'pair]
        [(MPair? p) 'mpair]
        [(Null? p) 'null]
        [else #f]))
```

结构体不是按名字字符串比较，而是用 `free-identifier-mapping` 按标识符的
绑定身份生成 key；别名、重命名、不同作用域下的结构体可以正确区分。

### 4.4 `vars-seen`、非线性模式与 ellipsis 深度

同一个变量在模式里出现多次不是重新绑定，而是相等性检查：

```racket
(match x
  [(list a a) ...])   ; 要求两个元素相等
```

`vars-seen` 记录当前行之前绑过的变量。第二次出现时编译成：

```racket
(if ((match-equality-test) new-value old-value)
    ...
    (fail))
```

相等性用的是运行时参数 `match-equality-test`（默认 `equal?`），而不是硬编码。

如果同名变量出现在不同的 `...` 深度下，`vars-seen` 里记录的深度信息会在
展开期报错 `"non-linear pattern used in match with ..."`。

### 4.5 解析：关键字按符号识别

`parse.rkt` 顶层使用：

```racket
(syntax-case* disarmed-stx (not var struct box cons list vector ? and or quote app
                            regexp pregexp list-rest list-no-order hash-table
                            quasiquote mcons list* mlist
                            hash hash*)
            (lambda (x y) (eq? (syntax-e x) (syntax-e y)))
  ...)
```

先用 `syntax-disarm`，再用 `eq?` 比较 `syntax-e`，意味着：

- 这些模式关键字按符号识别，不会被普通词法绑定遮蔽；
- 非关键字标识符走 `parse-id`，成为 `Var` 或 `Dummy`。

`rearm` / `rearm+parse` 用来恢复原始语法上下文和源位置，保证解析过程中
生成的子语法保留 hygiene 和 srcloc。

### 4.6 match-expander 优先展开

解析的第一个分支：

```racket
[(expander . args)
 (and (identifier? #'expander)
      (syntax-local-value/record #'expander match-expander?))
 (match-expander-transform ...)]
```

通过 `define-match-expander` 绑定的标识符，在模式位置调用时会先展开成
另一个模式，再递归 `parse`。用户模式宏与内置模式共享同一套 IR。

`struct*` 和 `==` 就是用这个机制实现的。

### 4.7 字面量、quote、quasiquote

- 字面量（number、string、symbol、keyword、bytes、boolean、char、regexp）
  → `Exact`；
- `(quote datum)` 不直接对整个值做 `equal?`，而是解析成递归结构模式：
  - `'(1 2)` → `Pair(Exact 1, Pair(Exact 2, Null))`
  - `'#(1 2)` → `Vector`
  - `'#&x` → `Box`
- `quasiquote` 支持 `unquote`、`unquote-splicing`、prefab struct、vector，
  见 `parse-quasi.rkt`；复杂硬情况会退化为 `vector->list` / `struct->vector`
  后用列表模式匹配。

### 4.8 列表、vector、mlist

- `(list ...)` → `Pair` / `Null` / `GSeq`
- `(list* ...)` → 归约到 `list-rest`
- `(list-rest ...)` → `Pair` 链
- `(mlist ...)` / `(mcons ...)` → `MPair`，并带 `mutable? #t`
- vector 正常是 `Vector`；带 `...` 时通常退化为 `vector?` +
  `vector->list` + 列表 `GSeq`。
  另有 `one-wildcard-ddk?` 优化：像 `#(a _ ... b)` 这种“单个通配符重复”
  可以不构造列表，直接按长度和索引访问首尾。

### 4.9 `list-no-order`

`list-no-order` 复用 `GSeq`，不是单独算法：

- 每个无序子模式成为一个 head 组；
- min = 1、max = 1、`onces? = #t`（该组最多匹配一次，绑定成单值而非列表）；
- 可选的尾部 `...` 模式成为另一个 head 组，绑定成列表，min/max 由 `..k` 决定；
- 跨子模式重复变量用 `check-list-no-order-duplicates` 在解析期报错；
  同一个子模式内部重复仍按非线性处理。

### 4.10 `hash` / `hash*`

- `hash` 是交替 key/pattern 对，默认 `#:closed`；
- `hash*` 是 `[key pat #:default expr]` 组，默认 `#:open`；
- `#:rest pat` 匹配剩余键值组成的 hash；
- `hash-table` 是旧版语法，归约到 `list-no-order` 加 hash 处理。

hash 模式编译成两种路径：

1. **open + 优化路径**：用 `hash-shortcut-step` 快速检查 key 是否存在并取值；
2. **一般路径**：用 `hash-state` 状态机把“当前 hash 表 + 已消费的 key/value”
   沿嵌套 `App` 往下传，最后检查：
   - closed：所有键是否都被消费；
   - residue：剩下的 hash 是否匹配 `#:rest` 模式；
   - `#:default` 惰性求值，只有 key 不存在时才求值；失败路径不允许调用默认 thunk。

`App` 的多值绑定被当作“状态传递”的载体，是典型的编译期 CPS 技巧。

### 4.11 `struct` 与结构体信息

- `(struct s pats ...)` 明确写结构体模式；
- `(s pats ...)` 如果 `s` 在 `syntax-local-value` 中返回 `struct-info?`，
  也按结构体模式解析；
- 解析时读取 `extract-struct-info`：predicate、accessors、super/lineage、
  是否 `complete?`；
- 字段数不匹配、没有 predicate、不是结构体定义都在展开期报错；
- `(struct* s ((field pat) ...))` 按字段名补全为位置模式，未写字段补 `_`。

### 4.12 绑定分析

`parse-helper.rkt`：

- `bound-vars`：计算模式绑定的变量（只取第一个 `Or` 分支；`Not` 不绑定变量）；
- `all-vars`：要求 `or` 的每个分支绑定完全相同的变量集合；
- `pats->bound-vars`：给 `match-define-values` 用，按 `bound-identifier=?` 去重。

---

## 5. 编译器核心：`compiler.rkt`

### 5.1 矩阵模型

输入：

- 每一行是一个 `Row`（一个 clause）；
- 每一列是某个模式位置；
- `esc` 是失败 continuation，代表“当前块失败时跳到哪”。

入口：

- `compile*`：顶层入口，尝试 `case` 优化，然后调用 `compile**`；
- `compile**`：真正的矩阵编译器。

### 5.2 失败 continuation 链

`compile**` 的结构：

1. **`rows` 为空**：直接 `(# esc)`，失败。
2. **`vars` 为空**：所有模式已匹配完，按行顺序执行 rhs：
   ```text
   let* ([fail_row3 (λ () <row3>)]
         [fail_row2 (λ () <row2>)])
     <row1 的 rhs，失败时调用 fail_row2>
   ```
   每行失败目标指向下一行，最后一行指向最外层 `esc`。第一个块直接内联为
   `let*` 的 body，因此少一层 thunk。
3. **否则**：
   - 必要时重排列（`reorder-columns`）；
   - 用 `split-rows` 把矩阵切成“首列模式种类一致”的块；
   - 每块用 `compile-one` 编译，块内失败跳到下一块；
   - 块之间同样组成 continuation 链：
     ```racket
     (let* ([failB (λ () <block B ...>)]
            [failC (λ () <block C ...>)])
       <block A，失败时调用 failB>)
     ```

这保证：

- clause 顺序严格保持；
- 模式子结构失败可以自动回退到下一 clause；
- 生成的是普通尾调用友好的 Racket 代码。

### 5.3 `generate-block`、`fail` 与 `=> unmatch`

每个块的 rhs 被包一层：

```racket
(syntax-parameterize
  ([fail (make-rename-transformer (quote-syntax esc))])
  rhs)
```

因此 clause body 里的 `(fail)`、`(failure-cont)` 以及 `#:when` 展开出的
`(fail)` 都能跳回失败 continuation。

如果某行有 `=> id`，还会包：

```racket
(call-with-continuation-prompt
  (lambda ()
    (let ([id (lambda ()
                (abort-current-continuation match-prompt-tag))])
      rhs))
  match-prompt-tag
  (lambda () (esc)))
```

也就是说：

- `(fail)` 是直接调用失败 continuation；
- `=> id` 给出的 `id` 是零参失败过程，通过 continuation prompt 从任意深的
  调用栈逃逸回匹配器，然后继续尝试下一 clause。

### 5.4 `split-rows`：先切块，再编译

`split-rows` 按首列模式类型分组：

- `Var`（含 `Dummy`）连续行归一组；
- `Exact` 连续行归一组；
- `Pred` 且 predicate 相等（`Pred` 自定义 `equal+hash`，相同语法或
  `free-identifier=?` 算相等）归一组；
- `CPat` 归一组（结构体按 `pat-key` 分）；
- 有 `unmatch` 的行单独成块；
- `Or`、`App`、`And`、`Not`、`GSeq` 等单行成块。

这样每个块都能交给 `compile-one` 的某一条规则处理，不会出现不同模式种类
混在一起临时分派的情况。

### 5.5 `compile-one` 各条规则

#### Var / Dummy

- `_`：不绑定，直接继续；
- 第一次出现的变量：生成 `(let ([v x]) ...)`，记入 `vars-seen`；
- 重复出现：生成 `match-equality-test` 比较；
- 跨 ellipsis 深度重复：展开期报错。

#### Exact

同一列的字面量行按值 hash 分组，生成：

```racket
(cond
  [(equal? x 'k1) ...]
  [(equal? x 'k2) ...]
  [else (esc)])
```

注意这里直接用 `equal?`；重复变量才用 `match-equality-test`。

#### CPat：构造器模式

`gen-clause`：

1. 生成类型检查：`(pair? x)`、`(vector? x)`、`(struct-pred x)` 等；
2. 用访问器把子模式展开成临时变量；
3. **跳过所有行都是 `Dummy` 的列**，不生成无意义的 `car` / `cdr` 或字段读取；
4. `Pair`、`Box`、`MPair` 用 `unsafe-car` / `unsafe-cdr` 等；
5. 结构体：如果 predicate 和 accessor 是常量绑定，用 `unsafe-struct-ref`
   内联字段访问；如果可能被 `set!` 修改，退回安全访问器；
6. vector 按长度用 `case` 分派，再取对应元素；长度不匹配走 `esc`。

#### Pred

按谓词相等性分组，生成 `(if (pred x) ...)`；同一谓词的多个子模式共享一次
谓词调用。

#### Or

`split-rows` 保证 `Or` 块只有一行。编译方式：

- 每个分支用同一个失败 `esc*` 独立编译；
- 成功分支返回 `(values #t v1 ... vn)`；
- 所有分支绑定相同变量（解析期 `all-vars` 已检查）；
- 外层 `let-values` 接收结果，成功则继续匹配剩余模式，失败则调用外部 `esc`。

这保证 `or` 分支之间不互相污染绑定，并实现从左到右尝试。

#### And / OrderedAnd

把 `And` 的多个子模式展开成多列，每列都匹配同一个 `x`：

```racket
(compile** (append (map (λ _ x) qs) xs) ...)
```

即 `(and p1 p2)` 变成同时匹配 `p1(x), p2(x)` 的多列矩阵。

如果是 `OrderedAnd`，向 `compile**` 传入 `reorder? = #f`，禁止后续列重排。

#### App

```racket
(match x
  [(app f p1 p2) ...])
```

编译成：

```racket
(let-values ([(t1 t2) (f x)])
  <继续匹配 p1/t1, p2/t2>)
```

只有一个子模式时也走 `let-values` 单值绑定。
hash 编译里 `hash-state-step` 返回三个值，就是靠这个规则一次绑定
`[失败标志, 值 thunk, 下一状态]`。

#### Not

`Not` 用 CPS 式的“双重否定”：

- 把 `q` 编译成“如果 `q` 失败就跳到 `f`”；
- 如果 `q` 成功，则执行 `(esc)`，让整个 `not` 失败；
- 如果 `q` 失败，则调用 `f`，继续匹配剩余模式。

不需要单独的运行时逻辑，只需把 continuation 反过来接。

#### GSeq：`...`、`..k`、`list-no-order`

字段：

```racket
GSeq(headss mins maxs onces? tail mutable?)
```

- `headss`：重复头模式组，可以有多组（`list-no-order` 用多组）；
- `mins` / `maxs`：每组的 `..k` 下界/上界；
- `onces?`：该组变量是否只绑定一次（单值而非列表）；
- `tail`：重复结束后的尾部模式；
- `mutable?`：是否用于 mutable list（`mpair`）。

编译成命名 `let parse-loop`：

```racket
(let parse-loop ([x var0]
                 [hid-arg null] ...
                 [rep 0] ...
                 [failkv esc])
  ...)
```

每轮：

1. 尝试把 `heads` 与当前 `x` 匹配，得到本轮绑定和剩余尾部；
2. 成功则把绑定 accumulate 到列表里（`cons`），`rep` 加一，递归 `parse-loop`；
3. 失败则落到 `tail` 模式，检查 `min`/`max`，再反转累加列表并继续外层剩余模式；
4. `once?` 为真时取单值而不是列表；
5. 每轮保留 `failkv`，失败时能回到外层 continuation；
6. 用 `current-renaming` 把 ellipsis 内变量映射到新生成标识符，保证不同深度的
   同名变量在 hygiene 和深度检查上正确。

标准 `(list a b ...)` 里，`a` 是 `Pair` 的一列，`b ...` 是 `GSeq`，尾部是 `Null`。

另有优化 `simple-var-gseq?`：`(list x ...)` 且 `x` 不是重复变量时，直接编译成：

```racket
(if (list? v)
    (let ([x v]) ...)
    (esc))
```

因为把整个列表绑给 `x` 与逐个收集每个元素等价，避免真的跑循环。

### 5.6 列重排：`reorder.rkt`

当以下条件都成立时调用 `reorder-columns`：

- 至少有一个变量列；
- `can-reorder?` 为真；
- 当前矩阵里没有 `Or` 模式（注释说移动 `Or` 会破坏 Typed Racket 行为）。

`score` 按首列模式的判别力打分：

- 全是 `Var` / `Pair` / `Null` / `Exact` 的列分数最高；
- 全是 `CPat` 的列次之；
- 否则按连续相同种类长度计分。

目的：尽量把能快速失败/能分派构造器的列提前。但受控：

- `OrderedAnd` 之后禁止重排；
- `?`、`hash` 等有顺序语义的模式解析时被包成 `OrderedAnd`；
- `Or` 存在时整块不重排；
- `can-reorder?` 参数允许上层或派生语言关闭。

之所以谨慎，是因为 `Pred`、`App` 和访问器可能有副作用，重排会改变这些
副作用的求值顺序。

### 5.7 顶层 `case` 优化：`compile*`

如果只有一个 scrutinee，`compile*` 尝试把字面量 clause 编译成 `case`：

```racket
(match v
  [1 'one]
  [2 'two]
  [x x])
```

变成：

```racket
(let ([next (λ () (match v [x x]))])
  (case v
    [(1) 'one]
    [(2) 'two]
    [else (next)]))
```

关键点：

- 只对 `Exact` / `flatten-Or-Exact` 做；
- 用 `seen` 记录字面量是否已出现过，因为 `case` 要求各 clause 互斥。
  例如前面已有 `1`，后面的 `(or 1 2)` 不能放进 `case`，因为 `case` 会直接
  匹配第一个重复分支，跳过中间 clause；一旦某 clause 被放进 else，后续相关
  clause 也必须留在 else 保持顺序；
- 遇到非 `Exact` 模式停止优化，因为非 `Exact` 模式（如谓词）可能有副作用，
  不能随便挪进 `case` 后面；
- `case` 分支里的 `fail` 被 `syntax-parameterize` 成 `next`，`(failure-cont)`
  也能正确跳到下一 clause。

---

## 6. 运行时支持：`runtime.rkt`

运行时很薄，主要是：

- `match:error`：抛 `exn:misc:match`，保存匹配值与源位置；
  `prop:exn:srclocs` 让 DrRacket 等能定位；
- `exn:misc:match?`：匹配失败异常谓词；
- `fail` syntax-parameter：默认在 match 外使用时报语法错误；match 内被绑定到
  失败 continuation；
- `match-equality-test`：重复变量匹配的相等性参数，默认 `equal?`；
- `matchable?` / `pregexp-matcher`：`regexp` / `pregexp` 模式支持；
- `mlist?` / `mlist->list`：mutable list 支持（含环检测）；
- hash 支持：
  - `hash-state`、`hash-state-step`、`hash-shortcut-step`；
  - `user-def` / `undef` 标记；
  - `hash-state-closed?`、`hash-state-residue`；
  - `hash-pattern-optimized?` 语法参数；
- `syntax-local-match-introduce`：对 `syntax-local-introduce` 的薄包装。

设计选择：**核心匹配逻辑不在运行时**，运行时只提供谓词、访问器、hash 状态、
错误和少量参数，让 Racket 编译器能继续优化生成的代码。

---

## 7. `define-match-expander`：模式语言的扩展点

`match-expander.rkt` 用带属性的结构体统一三种用途：

```racket
(match-expander match-xform legacy-xform macro-xform)
```

- `prop:match-expander`：现代 `match` 里的模式展开器；
- `prop:legacy-match-expander`：旧版 `match` 里的模式展开器；
- `prop:set!-transformer`：作为普通表达式使用时也能工作。

`define-match-expander` 支持：

```racket
(define-match-expander id
  #:expression expr        ; 作为普通表达式使用时
  #:plt-match  match-xform ; 作为现代模式使用时
  #:match      legacy-xform ; 作为旧版模式使用时
  ...)
```

也支持旧的位置参数写法。默认 `#:expression` 未提供时会报
`"this match expander must be used inside match"`。

解析器在 `parse.rkt` 里通过：

```racket
(syntax-local-value/record #'expander match-expander?)
```

识别它，然后用 `syntax-local-apply-transformer` 在 expression 上下文展开，
再递归 `parse` 结果。`struct*`、`==` 是这种机制的实例。

---

## 8. 设计上的关键取舍

1. **模式语言不是运行时解释器，而是编译期 IR**  
   所有匹配最终变成普通 Racket 代码，没有 pattern-bytecode VM，性能接近手写
   `cond` + 解构。

2. **矩阵 + continuation 链**  
   clause 顺序和模式子结构回退统一成“失败时调用 `esc` 闭包”，因此 `or`、
   `not`、`and`、`...`、`#:when`、`(fail)`、`=>` 都能用同一套语义组合。

3. **解析与编译分离**  
   `parse.rkt` 只负责把语法降低为 `Pat`，`compiler.rkt` 不关心 surface syntax。
   新旧两套模式语法可以共享同一个编译器。

4. **顺序与优化的平衡**  
   `OrderedAnd` 显式标记必须保序的模式；`can-reorder?`、`reorder-columns`
   做受控重排；`case` 优化只在无副作用的字面量链上做。

5. **编译期绑定分析 + hygiene**  
   `bound-vars`、`current-renaming`、`syntax-disarm/rearm`、`free-identifier=?`、
   `syntax-local-introduce` 保证：
   - `or` 分支绑定一致；
   - 结构体/谓词按绑定身份识别；
   - ellipsis 不同深度的变量正确区分；
   - 展开出的用户可见绑定与源位置正确。

6. **扩展性通过协议而不是硬编码**  
   `prop:match-expander`、`struct-info?`、`match-equality-test`、
   `hash-pattern-optimized?` 让用户扩展模式语言而不破坏核心编译器。

7. **hash 模式的状态机式编译**  
   把“检查多个键 + 支持默认值 + open/closed/rest/residue”全部编译成带
   continuation 状态传递的嵌套 `App`，同时保持默认表达式惰性和失败时合法性检查。

---

## 9. 推荐阅读顺序

1. `define-forms.rkt`：所有形式如何归约到 `match*`；
2. `gen-match.rkt`：clause 如何变成 `Row`；
3. `patterns.rkt` + `parse.rkt`：模式如何变成 `Pat`；
4. `compiler.rkt`：`compile**` 的 continuation 链和 `compile-one` 各规则；
5. `split-rows.rkt` / `reorder.rkt`：矩阵如何切块和重排；
6. `runtime.rkt`：哪些东西被留到运行时；
7. `match-expander.rkt` / `struct.rkt`：模式语言如何扩展。
