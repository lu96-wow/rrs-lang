# 宏前端 Racket 对齐与修复清单

本文是宏前端（`compiler/common` 的 scope/syntax 部分、`compiler/macro/`、相关 reader/module 边界）
的后续实现基线。目标是在清理上下文后可以直接按本文继续实现，不依赖之前的对话。

范围：

- 对照 Racket expander 的宏/卫生/phase 实现，修复已确认的语义 bug；
- 补齐当前缺失的 phase 1 API 和常用能力；
- 统一模块展开中宏生成表单的发现时机与 origin 传播；
- 保持已有测试和宏展开行为不回退。

明确不做：

- 不改 `compiler/backend/rv64` 对 `refs/racket-s-compiler` 的外部依赖（用户已明确忽略该 P0）；
- 不在本轮实现完整 scheme 语言核心/GC/continuation；
- 不以兼容旧内部 API 为目标，内部结构可以调整，但功能结果必须保持/更接近 Racket。

---

## 0. 当前状态（已完成的前置重构）

以下内容已经在代码中完成，后续不要重复实现：

- `module-expand.rkt` 已拆分为：
  - `module-state.rkt`：显式 `expansion-state`、prepared macro/phase 记录、binding key；
  - `module-plan.rkt`：显式 `form-plan`（skip/emit/walk/begin/replace）；
  - `module-forms.rkt`：form 分类、define-values 展开、emission 收集；
  - `module-require.rkt`：require/provide 处理、宏安装；
  - `module-env-pass.rkt`：letrec 环境收集、phase/macro 强制求值；
  - `module-body-pass.rkt`：body 展开、replace 处理；
  - `module-expand.rkt`：只负责 orchestration。
- 已移除 `module-expand` 中基于 syntax 对象 `eq?` 身份的 handled/normalized side table；
  env pass 与 body pass 通过显式 plan 树传递状态。
- `syntax-case` 已移除全局 `#%syntax-case-bindings` 可变态：
  - 新增内部 core form `#%syntax-bindings`；
  - `phase-expand.rkt` 将其展开为词法 lambda application；
  - pattern bindings 通过 `ectx-syntax-bindings-id` 词法传递；
  - `initial-env.rkt` / `phase-env.rkt` 已删除 `#%syntax-case-bindings`。
- `common/scope-set.rkt`：
  - scope-set 仍是不可变有序向量；
  - add/remove 已改为有序插入/二分删除，不再每次重新 sort；
- `common/scope.rkt`：
  - `resolve` 查询已改为只读，不再用 `hash-ref!` 创建空 table；
- `macro/phase-store.rkt`：
  - keys 改为 `keys-rev`，set 是 O(1) cons；
- `macro/language-tables.rkt`：
  - core form tags 和 phase primitive names 单一来源；
- `common/module-graph.rkt` / `module-spec.rkt`：
  - require-spec key 结构化，require-edge 缓存 key；
- `frontend/reader.rkt` / `reader/datum.rkt`：
  - 共享 datum reader 获取 top-level spans；
  - 通过 `#:start-offset` 传位置，不再构造 padded string；
- `lang/rt` 已拆为 `ast/parse/check/frontend`；
- `backend/rv64` 已拆为 `target/layout/asm/image/codegen`。

当前测试：

```sh
racket compiler/tests/run.rkt
# passed 2: abi/abi-test.rkt, backend/rt-slice-test.rkt
```

注意：测试 runner 目前只有 2 个测试文件，宏前端几乎没有直接测试，新增测试是本清单的前置任务。

---

## 1. Racket 参考实现位置

本机参考 checkout 路径（可能随环境变化，按实际 `refs/racket` 软链接解析）：

```text
refs/racket/racket/src/expander/common/scope-set.rkt
refs/racket/racket/src/expander/syntax/scope.rkt
refs/racket/racket/src/expander/syntax/binding-table.rkt
refs/racket/racket/src/expander/expand/apply-transformer.rkt
refs/racket/racket/src/expander/expand/local-expand.rkt
refs/racket/racket/src/expander/expand/syntax-local.rkt
refs/racket/racket/src/expander/expand/main.rkt
refs/racket/racket/src/expander/syntax/track.rkt
refs/racket/racket/collects/racket/private/stxcase.rkt
refs/racket/racket/collects/racket/private/stx.rkt
```

重点对照点：

1. `apply-transformer.rkt`：intro scope、use-site scope、input/output scope flip；
2. `local-expand.rkt`：flip-introduction-scopes、stop-ids、context；
3. `scope.rkt`：binding 解析、subset-of-union、resolve cache、multi-scope；
4. `track.rkt`：`syntax-track-origin` 的 props/origin list 合并；
5. `stxcase.rkt`：pattern/template 编译计划、ellipsis depth、generate-temporaries 行为。

---

## 2. 已确认的问题与目标行为

### 2.1 `syntax-rules` 连续嵌套 ellipsis：`x ... ...`

当前：

```racket
(define-syntax flat
  (syntax-rules ()
    [(_ ((x ...) ...)) (list x ... ...)]))
(flat ((1 2) (3 4)))
```

当前报错：

```text
syntax-rules: pattern variable used outside ellipsis
```

Racket 结果：

```racket
(1 2 3 4)
```

目标：

- 支持 pattern 变量深度 tracking；
- 支持 `x ... ...` 按层展平；
- 支持 `((x ...) ...)` 保留嵌套结构；
- 深度不匹配、ellipsis 位置错误在编译期报 `raise-syntax-error`；
- 建议用编译 plan 代替当前运行时 `repeat-binding` + 反复 `template-vars`。

### 2.2 `generate-temporaries`

当前 `compiler/macro/phase-prims.rkt` 两个 bug：

1. 只接受 syntax list（`stx->list`），普通 `(list (syntax x) (syntax y))` 会报错；
2. 同一批所有临时变量共用同一个 new scope，导致同名临时变量：

```racket
(bound-identifier? t1 t2) ; 当前 #t，Racket 为 #f
```

目标：

- 接受普通 list of syntax 和 syntax list；
- 每个临时标识符独立（唯一 symbol 或独立 scope，建议两者都用）；
- 输入非 identifier 报错；
- 测试：(bound-identifier? (car ts) (cadr ts)) 对同名输入也为 #f。

### 2.3 phase 1 primitives 不完整

当前 `phase-prims.rkt` 缺少常用函数，实测宏 transformer 中使用 `cadr` 会报：

```text
phase: unbound identifier: cadr
```

必须补齐的常规能力（至少）：

```text
caar cadr cdar cddr
caaar caadr cadar caddr
cdaar cdadr cddar cdddr
cadddr cddddr
add1 sub1 not
map filter apply
assq assv assoc memq memv member
list* append*
even? odd?
```

`for/list` / `for` / `andmap` / `ormap` 属于 phase syntax/macro，需要补到 `phase-prelude.rkt`，不是简单塞进 primitive table。

同时保持 `language-tables.rkt` 的 primitive names 与 `phase-prims.rkt` 安装表一致（已有 runtime 断言）。

### 2.4 `for-syntax` 宏导入被静默忽略

复现：

```racket
(module (lib) scheme
  (define-syntax helper (syntax-rules () [(_ x) (+ x 1)]))
  (provide helper))

(module (app) scheme
  (require (for-syntax (lib)))
  (define (f) (helper 1)))
```

当前 `helper` 不展开、无诊断。期望语义（Racket 风格）：

- `(require (for-syntax (lib)))` 把 lib 的导出在 phase-syntax 可见；
- 在 phase 1 transformer 代码中可使用 `helper`；
- 在 runtime phase 直接使用应未绑定/报错；
- 非法/不支持的 phase 请求必须有诊断，不能静默丢弃。

需要修改：

- `module-require.rkt::install-macro!` 使用 `(macro-binding-phase be)`，不能硬编码 `phase-runtime`；
- `protocol-projection.rkt` / `interface.rkt` 的 phase 过滤与 phase shift；
- 明确命名 phase 的 shift 规则（见 §3.2）。

### 2.5 宏生成嵌套 require/provide 的 origin 丢失

复现：

```racket
(module (lib) scheme (define (g) 1) (provide g))
(module (app) scheme
  (define-syntax req (syntax-rules () [(_) (begin (require (lib)))]))
  (req)
  (define (f) (g)))
```

当前 module-graph edge `(app) -> (lib)` 的 `origin=source`，应为 `macro`。

根因：

- `apply-transformer` 只在展开结果最外层 `stx-track-origin`；
- `begin` 子节点没有继承父级 `'origin`；
- `expand-program` 只看 `(syntax-property req-form 'origin)` 是否存在。

目标：

- origin 属性遵循 Racket 风格合并/继承；
- 宏展开输出 `begin` 内的 require/provide/replace 继承父 form 的 origin；
- 测试断言 module graph edge `origin=macro`。

### 2.6 template introduced identifier 丢失 srcloc/props

当前 `syntax-rules.rkt::expand-template` 使用：

```racket
(datum->syntax/context defctx sym)
```

其中 `defctx` 是整个 `(syntax-rules ...)` form，导致所有模板引入标识符 srcloc 指向整个 syntax-rules span。

实测 `scheme-default-syntax.scm` 的 `define` 展开，`#%define-values` loc 是整个 `(syntax-rules ...)` span `(256 524)`，实际模板节点位置约为 `316`。

同样问题存在于 `syntax-case.rkt::transformer-syntax`（用整个 `(syntax ...)` form 作为 context）。

目标：

- 模板中每个标识符和结构节点使用自身 syntax 对象作为 context；
- 保留模板节点的 scopes / srcloc / props；
- pattern 变量替换仍返回绑定值自身 syntax；
- 测试检查展开后引入标识符 srcloc 位于模板对应位置。

### 2.7 `cond` test-only 重复求值

`phase-prelude.rkt::transformer-cond`：

```racket
[(null? body)
 (if test test (cond rest ...))]
```

会求值 test 两次。`lang-lib/scheme-default-syntax.scm` 的 `cond` 同样如此。

目标：

- `(cond (test))` 只求值一次并返回 test 值；
- 用 `fresh-syntax-symbol` 或 hygienic 临时变量；
- 同时补 `=>` 子句支持（phase-prelude 与 default syntax 对齐 Racket/R7RS）。

### 2.8 `local-expand` 语义/签名不一致

Racket：

```racket
(local-expand stx context [stop-ids #f] [intdefs #f])
```

并在 expansion 前后 flip current introduction scopes。

当前 `phase-prims.rkt`：

- 只有 `(id [ctx* #f])`；
- 没有 stop-ids / intdefs；
- 没有 flip 输入/输出 introduction scopes；
- 创建 ectx 时未传播 `syntax-bindings-id`；
- `#:intro` 取 `(ectx-intro base)`，但该字段基本始终为 `'()`。

目标：

- 支持 Racket 签名（intdefs 第一版可明确 unsupported 报错）；
- 输入/输出使用 `(current-introduction-scopes)` 做 flip；
- 复制 base ectx 的 world/env/phase/phase-env/syntax-bindings-id；
- 支持基本 stop-ids（至少在当前 expander 中遇 stop id 不展开 head）；
- 加测试覆盖 transformer 内 local-expand 的 nested macro / syntax-local-introduce 场景。

### 2.9 `syntax-local-value` / `syntax-local-phase-level` / `syntax-track-origin`

对齐 Racket：

- `syntax-local-value` 签名应为 `(id [failure-thunk #f] [intdefs #f])`；
  - 当前第二参数被当 phase；
  - 解析前应 flip current introduction scopes；
  - 找不到时调用 failure-thunk（若提供），否则报错；
  - 当前只查 macro space，至少给非 transformer 明确错误。
- `syntax-local-phase-level`：
  - 内部命名 phase 保留，但 API 返回整数：runtime=0, syntax=1, meta-syntax=2。
- `syntax-track-origin`：
  - Racket 形态 `(syntax-track-origin new old [id])`；
  - 合并 old props；
  - origin 为 `(cons id old-origin)` 链，而不是 raw syntax 对象。
- 内部 `context.rkt::stx-track-origin` 可保留简单版本，但必须支持 origin 继承/合并。

### 2.10 module env pass 仅识别源码可见 head

当前 `module-env-pass.rkt::scan-form` 只按原始 head 分类：

```racket
(case head
  [(begin) ...]
  [(define-syntax) ...]
  [(require) ...]
  ...)
```

因此宏生成的 `define-syntax` / `begin-for-syntax` / `require` / `provide` 要等 body pass 动态处理，可能造成：

- 宏定义的可见性/强制求值时机与源码直接写出的 form 不同；
- 早期强制求值的 transformer 看不到宏生成的 phase 定义；
- 宏可能在 env pass/body pass 各展开一次。

目标（参考 Racket 部分展开思路）：

1. env pass 对顶层 form 先做一次 `expand-head`；
2. 将 head-expanded form 存入 `plan-walk`，body pass 不要重新触发同一宏；
3. 若展开结果是 `begin` / `require` / `provide` / `replace` / `#%define-syntaxes` / `begin-for-syntax`，
   env pass 递归发现并处理；
4. 其他结果保留为 `plan-walk`；
5. 父级 origin 传给子 form；
6. 保证宏 transformer 的调用次数/副作用顺序合理。

### 2.11 文档与实现不一致：前向宏使用顺序

`design/module-syntax.md:51` 写：

```text
宏定义顺序例外：#%define-syntaxes 按出现顺序安装，反向使用报未绑定
```

当前实现和 Racket 都支持源码中前向宏使用（`define (f) (m)` 在前，`define-syntax m` 在后可展开）。
需要确认期望并更新文档或实现；建议与 Racket 对齐并更新 `design/module-syntax.md`。

---

## 3. 目标设计

### 3.1 `syntax-rules` / `syntax-case` pattern/template plan

不要继续在运行时维护临时 `repeat-binding` 和每次扫描 template。改为编译期 plan：

```racket
;; phase 1 runtime binding 结果
;; depth 0 -> syntax
;; depth 1 -> (listof syntax)
;; depth 2 -> (listof (listof syntax))
;; ...
```

建议 struct：

```racket
(struct pvar (name depth scope-key) #:transparent)

(struct p-lit (syntax) #:transparent)
(struct p-wild () #:transparent)
(struct p-var (pvar) #:transparent)
(struct p-pair (head tail) #:transparent)
(struct p-ellipsis (sub) #:transparent)
(struct p-vector (plan) #:transparent)

(struct t-node (syntax node) #:transparent) ; 保留原 syntax 节点 loc/scopes/props
(struct t-var (pvar) #:transparent)
(struct t-spine (elems tail syntax) #:transparent)
(struct t-repeat (sub levels) #:transparent)
(struct t-vector (elems syntax) #:transparent)
```

关键点：

- pattern 编译阶段计算每个 pattern variable 的 depth；
- 校验 literal 必须是 identifier；
- duplicate pvar 用 `bound-identifier=?`；
- 校验 ellipsis 位置合法；
- 匹配返回 nested binding tree；
- template 根据 `t-repeat` 的 `levels` 展开：
  - 一重 `...`：保留一层 list；
  - 多连续 `...`：按层拼接/展平；
  - 变量 depth 不足/过量在编译期报错；
- template 节点使用自身 syntax 作为 datum->syntax context，不丢失 loc/props。

`syntax-case` 复用同一 pattern 匹配器和 template 展开器，但 pattern 变量环境通过现有 `#%syntax-bindings` 词法传递。

### 3.2 phase shift 规则

当前命名 phase：

```text
phase-runtime      ; 0
phase-syntax       ; 1
phase-meta-syntax  ; 2
```

先明确并文档化 `for-phase` / `for-syntax` 的语义：

- `for-syntax` 是 `(for-phase syntax ...)` 糖；
- 建议初始实现：
  - 模块源定义（`define-syntax` / `begin-for-syntax`）按其绑定 space/phase 导出；
  - `require (for-syntax lib)` 将 lib 中 runtime-phase transformer export 导入到 syntax phase；
  - 导入 binding 的 `phase` 字段必须是目标 phase，安装时 `add-binding!` / `install-macro!` 使用该 phase；
  - transformer 值在 `phase-store` 中仍能按 hname 查到（保证 hname/phase-store key 设计一致）；
  - 无匹配导出时给出诊断，不要静默丢弃；
- 后续如果支持 meta-syntax shift，按同样规则扩展。

需要明确的表：

```text
require item phase | export binding phase | result binding phase
runtime            | runtime              | runtime
syntax             | runtime              | syntax
syntax             | syntax               | syntax
meta-syntax        | runtime              | meta-syntax
...
```

若决定禁止某些 shift，必须发诊断。

### 3.3 origin / syntax properties

参考 Racket `syntax/track.rkt`：

- `'origin` 保存 id 或 origin list；
- `syntax-track-origin new old [id]`：
  - 合并 old props（不丢已有 props）；
  - append origin chain；
- 模块 walker 传播 inherited origin：
  - `walk-unplanned!` 展开 `begin` 时，把父 form 的 origin 传给子 form（若子节点没有自己的 origin）；
  - `handle-replace-inner!` / `expand-define-values!` 同样传播；
  - macro 自身展开结果获得新 origin 时，优先保留更具体的 origin；
- `expand-program` 的 `handle-require!` / `provide` / graph edge 使用合并后的 origin。

### 3.4 module env pass 部分展开

调整 `module-plan.rkt`：

```racket
;; 除了 kind/form/inner/children，可给 plan-walk/emit 保留 head-expanded form
(struct form-plan (kind form inner children) #:transparent)
```

env pass：

```racket
(define (scan-form st f replace? ...)
  (define h (expand-head f (expansion-state-mectx st)))
  ;; 对 h 分类，而不是对原始 f 分类；
  ;; plan 中保存 h，body pass 不再重复展开 head。
  ...)
```

注意：

- 对 `replace` 仍按现有规则展开 inner head；
- `begin` 递归 scan 子 form；
- macro 生成 `define-syntax` / `begin-for-syntax` / `require` / `provide` 时，env pass 立即可见；
- 需要测试宏 transformer 调用次数/副作用顺序，避免 env/body 双展开。

---

### 3.5 精简而强大的宏系统：来自 Chibi / Loko / Racket 的启发

本仓库同时有 Chibi Scheme 和 Loko（psyntax）参考实现，可以在保持 scope-set
卫生模型的同时，显著降低实现复杂度并补齐关键能力。

### 3.5.1 对比概览

| 系统 | 卫生模型 | pattern/template | 优点 | 注意事项 |
|---|---|---|---|---|
| Racket expander | scope-set + binding table + maximal subset + use-site scope | 编译为匹配计划 / 模板展开 | 语义最完整、定义上下文/phase 强 | 实现体量大 |
| Chibi `lib/chibi/syntax-case.scm` + `lib/init-7.scm` | 显式 renaming + syntactic closure + env cell + macro aux | `syntax-rules` 编译成运行时 matcher/template 代码；`syntax-case` 用 pattern-cell 绑定 | 仅 ~400 行 syntax-case；模板/匹配都编译；pattern var 有 depth 且是语法绑定 | 依赖 er/sc-macro 内核；TODO 里仍有 consecutive ellipsis / 唯一 temporary 问题 |
| Loko `psyntax/expander.ss` | marks + ribs（Dybvig/psyntax 算法） | `convert-pattern` 编译成 pattern vector；`syntax-dispatch` + `ellipsis-map`/`syntax-transpose` | 完整 R6RS；rib 可 seal/cache；输出 resolved core | 4500 行，主要为完整 scheme expander 服务 |
| 当前实现 | scope-set + binding table + lexical `#%syntax-bindings` | 运行时 `repeat-binding` + template 重遍历 | 结构清晰、scope 语义方向正确 | 缺 depth 编译、连续 ellipsis、phase API、resolved core |

参考文件：

```text
refs/chibi-scheme/lib/init-7.scm                     ; syntax-rules-transformer
refs/chibi-scheme/lib/chibi/syntax-case.scm          ; syntax-case / syntax / with-syntax
refs/chibi-scheme/eval.c                             ; macro/synclo/er-macro 内核模型
refs/loko/psyntax/expander.ss                        ; stx/marks/ribs、syntax-dispatch、library manager
refs/loko/psyntax/builders.ss                        ; resolved core builder 接口
refs/loko/psyntax/library-manager.ss                 ; library interface / import-export
```

### 3.5.2 可借鉴点 1：Chibi 的“按 depth 编译 template”

Chibi `syntax-rules-transformer` 的核心做法：

- pattern 变量记录为 `(identifier . depth)`；
- 模板编译时递归携带当前 `dim`；
- `ellipsis-depth` 统计连续 `...` 的层数；
- 对 `(x ... ...)` 计算 `ell-dim = dim + depth`，生成多层 `map` + `apply append`；
- `free-vars` 按 depth 检查模板中出现的变量是否合法：
  - 变量深度不够 → `too few ...'s`；
  - 没有变量可循环 → `too many ...'s`；
- `ellipsis-escape?` 处理 `(... ...)`；
- 模板中非 pattern 标识符通过 `(rename (quote id))` 保留定义点绑定身份。

对当前项目的启示：

1. **不需要运行时 `repeat-binding` 猜测层级**；
2. **pattern 变量必须显式记录 depth**，并在编译期检查模板使用是否匹配；
3. **连续 ellipsis 可以直接按 depth 展平**：
   - 一重：`(map ... )`
   - 二重：`(map ...)` 后再 `(apply append ...)`
   - 我们可以在 host 侧用 plan 解释器实现同样语义，不必生成 phase code；
4. 模板编译期即可给出错误位置，而不是运行到某个 pattern 才报错。

建议在 `design` 的实现里采用：

```racket
;; pattern variable descriptor
(struct pvar (id name depth))   ; depth = 0/1/2...

;; template plan
(struct t-repeat (sub levels))  ; levels = 连续 ellipsis 数
```

`t-repeat` 的展开逻辑对应 Chibi 的 `many`：

```text
levels=1: map (lambda (bindings) expand sub) binding-list
levels=2: apply append (map (lambda (outer) 
                              (map (lambda (inner) expand sub) outer))
                            outer-binding-list)
...
```

这样 `((x ...) ...)` 与 `x ... ...` 都由 `levels` 和变量 depth 决定，不再靠单层 `repeat-binding` 字面结构。

### 3.5.3 可借鉴点 2：Chibi 的 pattern variable 语法绑定 / pattern-cell

Chibi `syntax-case` 不把 pattern variable 当作运行时 alist 值：

- 匹配器生成的临时变量表达式和 pattern var 的 depth 被放进 `Pattern-Cell`；
- `let-syntax` 把 pattern 变量名绑定到带 aux 信息的宏绑定；
- `(syntax tmpl)` 编译模板时读取该 pattern variable 的 `Pattern-Cell`：
  - 取得其运行时表达式；
  - 取得其 ellipsis depth；
  - 直接生成建立 syntax 的代码；
- pattern variable 在模板外作为普通表达式使用会报错（`reference to pattern variable outside syntax`）。

对我们当前实现的意义：

当前 `#%syntax-bindings` 已经把全局可变 alist 改成词法传递，但仍是
运行时 `(append (list (cons 'x x) ...) outer)` + `assq` 查找。

更精简、也更接近 Chibi/Racket 的方案：

- 在 `syntax-case` expansion 时，pattern var 绑定就是普通 lexical phase binding，但给
  binding 增加编译期辅助信息（或挂在 expansion context 的 pvar map 中）：

  ```racket
  ;; compile-time pvar metadata
  (struct pvar-info (runtime-id depth) #:transparent)
  ;; ectx 可增加 syntax-pvars: hash[symbol/binding-key -> pvar-info]
  ```

- `transformer-syntax` 展开 `(syntax tmpl)` 时：
  - 直接根据模板中出现的 identifier 解析到 `pvar-info`；
  - 生成 phase code / template plan，直接引用 lexical `runtime-id` 和 `depth`；
  - 不再需要运行时 alist、不再需要 `syntax-case-ref` 的 `assq` 查找；
- 模板中的非 pvar 标识符保留原语法对象（`quote-syntax`/自身 syntax context），
  修复前面 2.6 的 srcloc/props 丢失；
- pattern var 在 `syntax` 模板外作为普通 phase 值使用可保留当前 permissive 行为，
  或收紧为 Racket 一样报错；先保持功能不变可继续允许，但 `syntax` 模板路径应走
  lexical pvar-info。

实现上不必完全照搬 Chibi 的 syntactic closure 内核，因为已有 scope-set/binding；
只需在 phase `ectx` 中维护 pvar 编译期 metadata，让 `syntax` 直接生成引用即可。

### 3.5.4 可借鉴点 3：Chibi / Loko 的固定尾长 ellipsis 匹配

Chibi `syntax-rules-transformer` 对 `p ... tail...` 的匹配方式：

```text
l = length(tail)
len = length(input)
len >= l -> split-at input (- len l)
对 split 出来的前段做 p 的重复匹配
```

Loko `convert-pattern` 使用 `each+` pattern tag 和 `match-each+`：

- 从输入尾部向固定尾 pattern 对齐；
- 尾 pattern 长度确定后，前段直接作为 ellipsis 重复部分；
- 空重复时用 `match-empty` 构造对应深度的空 binding 结构；
- 不需要对每个 n=0..len 回溯并重建 remaining spine。

我们的当前实现：

```racket
(let loop ([n 0] [prefix-rev '()])
  ... match-repeated ... match-list rest ...)
```

虽然一般 pattern 很短，但：

- 最坏情况 O(n²) 且每次重建 spine；
- 多个 ellipsis 时回溯更复杂；
- 对固定 tail 长度本可直接切分。

建议替换为：

1. pattern 编译阶段计算固定尾 pattern 所需长度 `tail-len`；
2. 匹配时一次性取得输入元素列表；
3. 长度不足直接失败；
4. 取 `prefix = take elems (- len tail-len)`，`tail = drop ...`；
5. 对 `prefix` 做单次重复匹配（Loko 的 `match-each`）；
6. 如果 prefix 为空，按 pattern 变量深度生成空 binding 结构（Loko `match-empty` 思路）；
7. 多个 ellipsis / 连续 ellipsis 由编译期 depth 检查与模板展开配合处理。

### 3.5.5 可借鉴点 4：Loko 的 resolved core AST / builders

Loko psyntax 在展开过程中：

- identifier 通过 marks + ribs 解析成唯一 `label` / `gen-lexical` gensym；
- 输出不是带 source scope 的原始 s-exp，而是已解析的核心表达式：
  - `lambda` 形参是唯一 lexical 变量；
  - 变量引用直接指向 label/key；
  - 全局引用/原语引用有明确结构；
- `psyntax/builders.ss` 提供统一核心构造器：`build-application`、
  `build-lambda`、`build-conditional`、`build-letrec`、`build-data` 等。

这对当前项目非常重要，因为当前：

- 宏前端输出仍是 language-facing syntax；
- `lang/rt/frontend.rkt` / `parse.rkt` 会 `stx->datum` 后按原始 symbol 名重新解析，
  直接丢失宏卫生信息；
- 未来 scheme 语言核心如果沿用该方式，会把整个宏系统的卫生成果丢掉。

建议后续新增一个“binding-resolved core IR”层（可以在 scheme 核心开始时做）：

```text
macro-expanded syntax
  ↓ resolve identifiers to binding keys/labels
core IR (struct AST + resolved local keys/global hnames)
  ↓ typecheck / lower
target IR
```

最小要求：

- 每个 binder 有唯一 key（不是原始 symbol）；
- 每个引用指向 binder key 或 module export hname；
- backend/frontend 不再按 symbol 名查作用域；
- core builders 集中构造节点，便于打印/诊断/测试。

对当前 macro frontend 可先做到：

- `macro-module` 输出允许携带 `binding-resolved` 或 `syntax-props`；但不要破坏现有 rt 切片；
- 等 scheme 核心落地时，rt frontend 也应改为消费 resolved core 或保留 syntax 解析。

### 3.5.6 可借鉴点 5：Loko rib 的 seal/cache 与 resolve 性能模型

Loko rib 在 contour 收集阶段是可变的：

```text
rib = sym* / mark** / label* / sealed/freq / cache
```

contour 完成后 `seal-rib!`：

- 列表转 vector；
- 建立 symbol -> entries 的 hash cache；
- 查找时先查 cache，再 fallback。

当前我们的 `scope-world`：

- 每个 scope 一个 mutable hash 表；
- resolve 每次遍历 identifier scope，枚举 binding table 中同名 entries；
- 没有 resolve cache。

短期可加（不改变语义）：

1. `scope-world` 增加 resolve cache：
   - key = `(phase, space, symbol, scope-set-key-ids)`
   - value = binding / #f / 'ambiguous
   - 注意 replace/add binding 时失效；
2. 每个 scope binding table 增加按 symbol 的 index（已有 nested hash，可缓存同 symbol 候选列表）；
3. 保留 scope-set 模型，不切换到 marks+ribs，因为 scope-set 对多 phase/定义上下文
   更直接，且当前已实现。

### 3.5.7 可借鉴点 6：Chibi 的小内核 + 库实现语法系统

Chibi 的宏系统分层：

```text
C eval.c:
  macro object + env renames + syntactic closures + er/sc-macro primitive
lib/chibi/syntax-case.scm (~400 行):
  syntax-case / syntax / with-syntax
lib/init-7.scm (~250 行 syntax-rules 部分):
  syntax-rules transformer
```

启发：

- **宏语言能力不必全部写死在 host Racket expander 内部**；
- 核心只需提供最小引用/作用域/phase 操作，`syntax-rules`/`syntax-case`/`with-syntax`
  可以由较小的编译/转换层构造；
- 当前我们的 `phase-eval` 解释器 + `phase-expand` 可以保留，但应该把
  `syntax-rules` / `syntax-case` 的 pattern/template 逻辑抽成
  `syntax-plan.rkt`（host 侧编译共享），不要在每个 transformer 里重复实现；
- 这样既保持当前 Racket 宿主交叉编译器的实现速度，又获得类似 Chibi 的小内核结构。

### 3.5.8 不建议照搬的部分

- **Chibi 的 TODO 不要继承**：
  - 连续 ellipsis in syntax templates；
  - `generate-temporaries`/synthetic identifier 唯一性。
  这两项正是我们当前确认的 bug，必须按我们的 `pvar depth + plan` 修复。
- **不建议把 scope-set 换成纯 marks+ribs**：
  - Loko psyntax 是完整 R6RS expander，ribs/marks 与它的 library/annotation 设计耦合；
  - 当前 scope-set 已支持 Racket maximal-subset 语义，更适合未来定义上下文/多 phase；
  - 可借鉴 rib 的 cache/seal 与 label 输出，而不是替换卫生模型。
- **不建议直接移植 4500 行 psyntax**：
  - 我们目标不是完整 R6RS expander；
  - 采用“Racket 语义 + Chibi 编译模板思路 + Loko resolved core/cache 思路”的混合架构。

# 4. 实施批次与检查清单

### 批次 A：测试基线与低风险正确性修复

任务顺序：

1. 新建 `compiler/tests/macro/` 测试文件：
   - `syntax-rules-test.rkt`
   - `syntax-case-test.rkt`
   - `phase-api-test.rkt`
   - `module-origin-test.rkt`
   - `phase-import-test.rkt`
2. 修 `phase-prims.rkt::generate-temporaries`：
   - 接受 list of syntax / syntax list；
   - 每个 id 独立临时身份；
   - 加 bound-id 测试。
3. 补 phase 1 常用 primitives：
   - `common/c*r`、`map`、`filter`、`apply`、`assq/assv/assoc`、`memq/memv/member`、`add1/sub1`、`not`、`even?/odd?`、`list*`、`append*`；
   - 同步 `language-tables.rkt` 的 name list；
   - 跑 `phase-prims` 安装一致性断言。
4. 修 `cond` test-only 重复求值：
   - `phase-prelude.rkt`；
   - `lang-lib/scheme-default-syntax.scm`；
   - 补 `=>`（如时间允许）。
5. 修模板 srcloc/props：
   - `syntax-rules.rkt::expand-template` 使用模板节点自身 context；
   - `syntax-case.rkt::transformer-syntax` 同理；
   - 测试定位到模板对应位置。
6. 修 origin 传播：
   - `module-body-pass.rkt::walk-unplanned!` 继承 origin；
   - `context.rkt::stx-track-origin` 或新增 helper 合并 origin；
   - `syntax-track-origin` primitive 对齐 Racket 参数/属性合并；
   - 测试宏生成 require edge origin=macro。

验收：

```sh
racket compiler/tests/run.rkt
```

所有新增测试 + 原有 abi/rt-slice 通过。

### 批次 B：phase API 与 for-syntax

1. 修 `phase-prims.rkt::local-expand`：
   - Racket 签名；
   - intro scope flip；
   - 传播 syntax-bindings-id；
   - 基本 stop-ids；
   - intdefs 不支持时明确报错。
2. 修 `phase-prims.rkt::syntax-local-value`：
   - failure-thunk 参数；
   - flip intro scopes；
   - 错误语义。
3. 修 `syntax-local-phase-level` 返回整数映射。
4. 修 `for-syntax` 导入：
   - `module-require.rkt::install-macro!` 使用 `(macro-binding-phase be)`；
   - `protocol-projection.rkt` / `interface.rkt` 实现/校验 phase shift；
   - 加 phase-value 导出/导入测试与 for-syntax transformer 测试。
5. 文档化 phase shift 规则（可补进 `design/module-syntax.md`）。

验收测试：

- phase 1 中使用 `(require (for-syntax lib))` 导入的 helper 宏；
- runtime 使用 shifted helper 报未绑定；
- phase value 仍可导出/导入；
- 不合法 phase 请求产生诊断而非静默。

### 批次 C：pattern/template plan 与 nested ellipsis

1. 在 `syntax-rules.rkt` / 新 `syntax-plan.rkt` 定义 pvar/pattern plan/template plan。
2. `make-syntax-rules-transformer` 编译时：
   - 计算 depth；
   - 校验 literal/duplicate/ellipsis；
   - 构建 plan；
   - 对 `p ... tail...` 预计算固定 tail 长度，采用 Chibi/Loko 式 split-at 匹配，不再回溯所有 n。
3. 匹配器改为返回 nested binding tree；空重复按变量 depth 生成空结构。
4. template 展开器按 Chibi `ellipsis-depth` 思路支持连续 ellipsis 与展平（一重 map，二重 map+apply append）。
5. `syntax-case` 复用匹配器；将 pattern var 的 `(runtime-ref, depth)` 作为编译期 pvar metadata 放进 phase ectx（参考 Chibi Pattern-Cell），`syntax` 直接生成引用，不再依赖运行时 `#%syntax-bindings` alist。
6. 移除运行时重复 `template-vars`、`assq` 扫描和旧 `repeat-binding`。
7. 新增测试：
   - `x ... ...`；
   - `((x ...) ...)`；
   - 嵌套 template 深度不匹配报错；
   - vector/improper list；
   - 自定义 ellipsis；
   - literal 非 identifier 报错。

### 批次 D：模块 env pass 部分展开

1. 修改 `module-env-pass.rkt::scan-form`：
   - 先 `expand-head`；
   - 保存 head-expanded form 到 plan；
   - 对生成 `begin`/protocol/define-syntax/begin-for-syntax 递归发现和处理；
   - 注意 origin 传播；
2. `module-plan.rkt` 确认 kind 信息足够 body pass 不重复展开；
3. 测试：
   - 宏生成 `require` / `provide` / `begin` / `define-syntax` / `begin-for-syntax`；
   - 前向宏使用；
   - 宏 transformer 调用次数（通过 phase state counter 或输出副作用验证）。

### 批次 E：卫生结构与性能（后续）

1. 评估/引入 use-site scope / definition context（在 scheme 语言核心需要 value 定义时优先）；
2. `resolve` 缓存（参考 Loko sealed rib + cache 思路）；
3. scope-set 前缀共享/list 或保留 vector 但加 cache；
4. multi-scope / phase-specific representative scope（若计划扩展 `for-phase` 多 phase）；
5. 规划 binding-resolved core IR / core builders（参考 Loko `psyntax/builders.ss`），避免 scheme/rt frontend 丢弃宏卫生信息；
6. 更新 `design/module-syntax.md` 的 phase/宏顺序说明。

---

## 5. 测试矩阵（最低要求）

### syntax-rules

- 0/1/多规则；
- literal 匹配；
- `_` wildcard；
- proper/improper list；
- vector；
- 一重 ellipsis；
- 嵌套 ellipsis `((x ...) ...)`；
- 连续 ellipsis `x ... ...`；
- 自定义 ellipsis；
- `(... ...)` escape；
- 重复 pattern var 报错；
- literal 非 identifier 报错；
- 无匹配报错；
- template srcloc/props 保留。

### syntax-case

- 多 clause；
- fender true/false；
- fender 内 `(syntax x)`；
- `with-syntax` 嵌套；
- 嵌套 `syntax-case` 共享外层 pvar；
- 无匹配报错；
- literal 非 identifier 报错。

### phase API

- `generate-temporaries` 两种输入形式 + 同名唯一性；
- `local-expand` 基本 + 嵌套宏 + `syntax-local-introduce`；
- `syntax-local-value` 成功/failure thunk/错误；
- `syntax-local-phase-level` = 0/1/2；
- `syntax-track-origin` 属性合并/origin list；
- 常用 primitives：`cadr`、`caddr`、`map`、`filter`、`apply` 等。

### module/phase/origin

- `require`/`provide`/`replace`；
- `(require (for-syntax ...))`；
- phase value 导出/导入；
- 宏生成嵌套 `require`/`provide` 的 `origin=macro`；
- 宏生成 `define-syntax` / `begin-for-syntax`；
- 前向宏使用；
- module graph/expansion order 确定性。

---

## 6. 常用验证命令

```sh
cd /home/lu96/work/lang

# 全量测试
racket compiler/tests/run.rkt

# 列出测试
racket compiler/tests/run.rkt --list

# 只跑某类测试
racket compiler/tests/run.rkt -c macro

# 预编译驱动依赖
raco make compiler/driver.rkt

# 快速编译单个测试
raco make compiler/tests/macro/<test>.rkt
```

注意：Racket 模块依赖 `struct` 字段变化后，最好先 `raco make` 或删除对应 `compiled/`，否则可能出现旧的 `.zo` 字段不匹配错误。测试 runner 的 precompile 只覆盖被发现的测试文件；改动 `common/`/`macro/` 结构体后建议额外：

```sh
raco make compiler/driver.rkt
```

---

## 7. 完成标准

一个批次完成需要满足：

1. 新增测试覆盖该项；
2. 原有 `abi`、`rt-slice` 测试通过；
3. 代表性宏展开 `macro-program->datum` 对比不回退（至少覆盖 rt cond、syntax-rules、phase macro、多模块 require/provide、replace）；
4. 错误输入产生结构化 `raise-syntax-error`/diagnostic，而不是静默跳过或裸 `error`；
5. 文档与实现一致（特别是 phase shift、宏定义顺序、origin 语义）。
