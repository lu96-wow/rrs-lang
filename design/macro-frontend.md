# 宏前端边界：只做宏、卫生性与模块宏协议

> 状态：M1–M6.6 已实现（`compiler-rebuild/macro/`，原 `frontend/`），
> M7 部分完成：rt `declare` 已消费 `macro-module` 建立 value/type/label 环境；
> `module-graph` 的自动 value/type 投影与多模块 runtime graph 尚未接入。
> 语言核心（rt）的数据形状见 `rt-overall.md` 与 `rt-frontend.md`。

---

## 0. 结论

原有 `compiler-rebuild/frontend/` 同时承担了：

- reader / syntax / scope / hygiene；
- 宏展开、phase store；
- value/type/label 的 namespace、binding identity、module interface、export/import；
- `layout-bind` / `bind-rt-entry` 协议；
- 运行时 value/type 依赖图、profile 检查。

后四项不属于宏前端。宏前端只应回答：

```text
哪些名字是宏？
宏展开成什么？
宏依赖谁、展开顺序是什么？
展开后的 syntax 是什么？
```

它不应回答：

```text
这个值是什么类型？
这个模块导出哪些 value/type/label？
value/type 的 hname 是什么？
运行时模块顺序是什么？
layout-bind / bind-rt-entry 是什么意思？
语言属性/attribute 是什么？
```

目标数据流：

```text
text
  -> 宏前端 reader/expander/hygiene
       -> macro-program
            syntax       完整展开后的 language-facing syntax
            macro-env    只有宏/phase 绑定
            macro-iface  只有宏导出
            macro-graph  宏展开相关性投影
  -> 语言核心 rt
       自己建立 value/type/label 环境、接口、运行时图、类型、属性
```

---

## 1. 职责边界

| 宏前端拥有 | 宏前端不拥有 |
|---|---|
| reader / tokenizer / syntax object | value/type/label 的命名空间 |
| scope set / srcloc / hygiene | value/type/label 的 binding identity |
| 宏展开 / introduction scope | 语言 module interface / 导出类型 |
| macro define / phase store | 运行时 value/type 依赖图 |
| 宏 require/provide / 宏图 | `layout-bind` / `bind-rt-entry` |
| 保留未知语言形式 | 核心类型、函数签名、storage |
| 传递 opaque syntax-property | 定义/解释语言属性 |

一句话：**宏前端是 syntax 级前端，不是语言语义前端。**

---

## 2. target 数据形状

所有数据都是 s-exp；下面用 tagged list 表示。`H(...)` 表示 module hname，
`L(...)` 表示局部 key；实际 datum 用 `hname->datum` 的 `(module-ref ...)` /
`(local-ref ...)` 形式。

### 2.1 `macro-program`

```scheme
(macro-program
  (source-order (app lib ...))       ; input/registration order
  (expansion-order (lib app ...))    ; actual DFS completion order
  (modules ((app . <macro-module>) ...))
  (module-graph <module-graph>)      ; full syntax-level require/provide graph
  (macro-graph <macro-graph>)        ; conservative expansion-relevance projection
  (phase-store <phase-store>))
```

没有 `layout-module`、没有 runtime order、没有 value/type interface。

### 2.2 `macro-module`

```scheme
(macro-module
  (path app)
  (lang rt)
  (scope <module-scope-set>)
  (syntax (<stx> ...))              ; language-facing expanded body
  (definitions (<macro-def> ...))   ; macro/phase 定义，source order
  (bindings (<macro-binding> ...))  ; 本地 + 导入的 macro/phase 绑定
  (protocol <macro-protocol>)       ; 本模块的宏投影，不包含其它 space
  (interface <macro-interface>)
  (source-form <module-stx>))
```

`syntax` 是**给语言核心看的**模块体：

- 宏已经展开；
- 语言形式仍是 opaque syntax；
- `require` / `provide` / `replace` 保留原形式（混合形式，语言核心自己处理自己的 space）；
- `layout-bind` / `bind-rt-entry` 保留原形式（宏前端视为 opaque）；
- `#%define-values` 保留（value 定义属于语言核心），但 RHS 里的宏已经展开；
- `#%define-syntaxes` / `define-syntax` / `begin-for-syntax` 这类**纯宏定义**不进入
  language-facing syntax；
- 宏生成的 `require` / `provide` 原样保留，带 introduction scope；
- `module` 外壳不需要保留，`path` / `lang` / `syntax` 已在 `macro-module` 里。

### 2.3 `macro-def`

```scheme
(macro-def
  (kind transformer | phase-value)
  (phase runtime | syntax | named-symbol)
  (hname H)
  (name x)
  (scope-ids (...))
  (form-index n)
  (origin source | macro | prelude))
```

- 没有 `space` 字段。宏前端只有两种定义：transformer 和 phase-language value。
- `phase-language value` 是宏语言的 `begin-for-syntax` 定义，不是语言 value。

### 2.4 `macro-binding`

```scheme
(macro-binding
  (kind transformer | phase-value)
  (phase runtime | syntax | named-symbol)
  (hname H)
  (name x)
  (scope-ids (...))
  (form-index n)
  (origin source | macro | prelude | imported)
  (source-path app | #f))
```

定义和导入共用这个形状；`source-path` 区分来源。没有 `space` 字段，
避免有人把语言 value 塞进宏绑定。

### 2.5 `macro-import`

```scheme
(macro-import
  (name x)
  (kind transformer | phase-value)
  (hname H)
  (phase runtime | syntax | named-symbol)
  (source-path lib))
```

### 2.6 `macro-protocol`、`macro-require`、`macro-provide`

`require` / `provide` 在 surface 上是混合的；宏前端只产出自己的**宏投影**：

```scheme
(macro-protocol
  (requires (<macro-require> ...))
  (provides (<macro-provide> ...)))

(macro-require
  (form <require-stx>)
  (paths (lib ...))
  (phase runtime | syntax | named-symbol)
  (origin source | macro)
  (replace? #t | #f)
  (imports (<macro-import> ...)))

(macro-provide
  (form <provide-stx>)
  (phase runtime | syntax | named-symbol)
  (origin source | macro)
  (replace? #t | #f)
  (exports (<macro-export> ...)))
```

每个 `macro-import` / `macro-export` 自己带精确 phase，所以协议 form
不需要再存一个“最高 phase”。phase 是命名 symbol：没有全局顺序，也没有
`phase-max`。

关键：`macro-require` 的 `imports` 和 `macro-provide` 的 `exports`
**只包含实际存在的宏**。不在宏 space 的名字不进入这些列表，也不产生
`deferred` 记录。

### 2.7 `macro-interface`

```scheme
(macro-interface
  (path app)
  (lang rt)
  (exports (<macro-export> ...))
  (imports (<macro-import> ...)))

(macro-export
  (name x)
  (kind transformer | phase-value)
  (hname H)
  (phase runtime | syntax | named-symbol)
  (origin defined | imported))
```

没有 `export-event` 的 `kind : 'variable|'procedure|'type`，
也没有 `type` 字段。宏导出只有 transformer / phase-language value。

### 2.8 `module-graph`

共享的 syntax-level 模块图。`require` 产生边，`provide` 是节点数据。

```scheme
(module-graph
  (source-order (app lib ...))
  (nodes
    ((app (module-node app rt <require-forms> <provide-forms>))
     ...))
  (require-edges
    ((require-edge app lib <require-form> <require-spec>
                   0 source #f <form-index>)
     ...)))
```

边保留原始 form 和 parsed spec，所以宏前端和语言核心都能从同一张图投影：

```scheme
module-graph -> macro-relevance subgraph
module-graph -> future value/type/label subgraph
```

不删除整图里的宏信息；宏子图是只读投影。图的不变量是边两端都必须是节点：
program module、按需加载的 value-only 依赖、host module 都会在加边前登记为
`module-node`（host module 不属于 `macro-program` 的 `source-order`）。

### 2.9 `macro-graph`

```scheme
(macro-graph
  ((macro-edge (from app) (to lib) (phase runtime) (form-index 3)) ...))
```

`macro-graph` 是 `module-graph` 的**展开相关性**投影：只有语法上“可能引入宏”
的 require-edge 才进入这个子图（例如裸 `require` 和 `except-in` 保守地算可能，
显式 `(only-in lib (value x))` 不算）。它用于决定 provider 是否必须先展开以及
排展开依赖；**精确的实际宏导入**记录在各 `macro-module` 的 protocol/interface
中。`expansion-order` 记录实际按需 DFS 的完成顺序，不等同于对 `macro-graph`
事后重排的结果。语言核心的 value/type 依赖图不在宏前端。

### 2.9 `phase-store`

形状不变：

```scheme
(phase-store (entries ((hname . opaque-value) ...)))
```

只存宏 transformer 和 phase opaque value；不存语言 value/type。

---

## 3. 混合 `require` / `provide`：宏投影，不是猜测

### 3.1 超集与独立投影

surface `require` / `provide` 是一个**超集**；每个消费者只从它产生自己的投影：

```text
surface require/provide
  ├─ macro projection   宏前端产出，精确
  ├─ value projection   未来 value 消费者产出
  ├─ type projection    未来 type 消费者产出
  └─ label projection   未来 label 消费者产出
```

组合后的形状可以是一个 s-exp：

```scheme
(module-protocol
  (macro <macro-protocol>)
  (value <value-protocol>)   ; 未来
  (type <type-protocol>)     ; 未来
  (label <label-protocol>))  ; 未来
```

宏前端只写 `macro` 这一项，不填其它项，也不需要知道其它项是否存在。

### 3.2 宏投影是精确的

宏前端在解析 require/provide 投影时已经有 provider 的 `macro-interface`，
所以绑定投影不需要猜：

```text
某个名字在 provider 的 macro-interface 里 -> 是宏
不在                                      -> 不是宏
```

注意：`macro-graph` 作为展开调度图是语法保守近似；精确性体现在解析后的
`macro-import` / `macro-export` 数据里，而不是用于排序的 edge 集合里。

`require` 的宏投影规则：

- 解析 spec，按 `only-in` / `rename-in` / `prefix-in` / `except-in` 组合；
- 只保留解析结果为宏的条目；
- 显式 `(macro x)`：必须在 provider macro-interface 里存在，否则报错；
- 裸名字 `x`：若存在宏导出，进入宏投影；若不存在，**不进入宏投影**，也不报错；
- `(for-phase syntax ...)`：显式选择 syntax phase 的宏投影。
- `(for-syntax ...)`：`(for-phase syntax ...)` 的糖，不是隐式 phase+1。

`provide` 的宏投影规则：

- 只处理本模块的宏定义和宏导入；
- 显式 `(macro x)`：必须解析到宏，否则报错；
- 裸名字 `x`：若是宏，进入宏投影；若不是，**不进入宏投影**，也不报错；
- `all-defined-out`：只导出宏定义；
- `all-from-out`：只导出宏导入。

关键：宏投影没有 `deferred`。名字不是宏就是不是宏，宏前端不对它做任何声明。

### 3.3 不破坏其他信息

宏前端只产生自己的投影，不消费/改写其他投影：

- `require` / `provide` / `replace` 原形式保留在 language-facing syntax；
- 宏前端不删除 value/type/label 的 clause；
- `replace` 只对宏投影生效：
  - `(replace (define-syntax ...))` / `(replace (begin-for-syntax ...))` 由宏前端消费；
  - `(replace (require ...))` / `(replace (provide ...))` 宏前端只替换宏投影，
    `replace` 包装保留；
  - `(replace (define-var ...))` 宏前端只展开其中的宏，不处理 replace 语义，
    整个形式留给语言核心。

语言核心稍后从**同一份 syntax** 产生自己的 value/type/label 投影。
未实现的投影不会影响宏投影的精确性。

如果以后需要统一的“这个名字是否在任何 space 存在”诊断，那是另一个
**投影合并 pass**，不属于宏前端；它读取已经存在的 projections，不需要宏前端
产生 deferred 数据，也不需要宏前端猜。

### 3.4 示例

```scheme
(require (only-in lib inc))
```

- `inc` 是宏：宏投影 `imports = ((inc transformer ...))`；
- `inc` 不是宏：宏投影 `imports = ()`；宏前端不报错；
- `inc` 是宏又是 value：宏投影只拿宏，value 投影以后只拿 value；两者 hname 不同。

```scheme
(provide inc)
```

- `inc` 是宏：宏投影 `exports = ((inc transformer ...))`；
- `inc` 不是宏：宏投影 `exports = ()`；宏前端不报错；
- 最终有没有“undefined export”由拥有相应 space 的消费者判断。

```scheme
(provide (all-defined-out))
```

- 宏投影导出所有宏定义；
- value/type/label 投影以后导出它们自己的定义；
- 宏前端不把 value 定义算进宏导出。

```scheme
(require (for-phase syntax lib))
```

- 只进入 syntax phase 的宏投影；
- 其它投影按自己的 phase 选择；
- phase 是显式名字，不依赖数字顺序。

```scheme
(replace (require lib))
```

- 宏投影替换宏导入；
- `replace` 包装保留在 syntax，value/type/label 投影以后处理自己的替换。

---

## 4. 代码落点与已落地改法

### 4.1 文件映射（已落地）

| 目标文件 | 状态/作用 |
|---|---|
| `spec/legacy/spec.rkt` | 旧文件在 `spec/legacy/`；生产解析在 `common/module-spec.rkt` |
| `macro/model.rkt` | 宏模型：`macro-program` / `macro-module` / `macro-protocol` / `macro-graph`；不含 value/type/label |
| `macro/binding.rkt` | `macro-def-req` / `macro-binding` / `assign-macro-identities` / `lookup-macro-binding` |
| `macro/interface.rkt` | `macro-export` / `macro-interface`；`resolve-macro-imports` / `resolve-macro-provides` |
| `macro/expand.rkt` | 只保留 macro/phase env；`#%define-values` 不再装 value binding；协议 form 保留 |
| `macro/expand-program.rkt` | 维护共享 `module-graph`，投影 `macro-graph`，决定宏展开顺序 |
| `macro/head.rkt` | `protocol-heads` 只保留 `require provide replace`；`layout-bind` / `bind-rt-entry` 归 opaque |
| `macro/initial-env.rkt` / `macro/initial-binding.rkt` | 宏语言初始环境；不含语言 value/type |
| `macro/host-module.rkt` | 只产出 `macro-interface` |
| `macro/context.rkt` / `phase-*` / `syntax-*` | 宏语言实现 |
| `common/scope.rkt` | 增加通用 `allocate-defined-sym` / hname 规则，供宏前端和 rt 共用 |
| 新增 `common/module-spec.rkt` | 通用 require/provide 语法解析；不含类型/绑定信息 |

### 4.2 `expand.rkt` 的关键拆分

当前 `expand-module` 同时做：

```text
value 定义安装
macro 定义安装
phase 安装
require 宏导入
provide 宏导出
protocol 提取
export 请求记录
value/macro syntax 输出
```

改成两个纯阶段：

```text
env 阶段（只做宏环境）
  - 收集 #%define-syntaxes / define-syntax
  - 收集 begin-for-syntax
  - 处理 require/provide/replace 的 macro view
  - 安装宏 binding / phase binding
  - force macro transformers

emit 阶段（只输出 language-facing syntax）
  - 对每个 body form：
      * 纯宏定义 -> 丢弃
      * require/provide/replace -> 保留原形式
      * #%define-values -> 保留，RHS 已展开
      * layout-bind/bind-rt-entry -> 保留（opaque）
      * 其它语言形式 -> 递归展开宏后保留
```

`#%define-values` 在 module body 里不再安装 value binding。它只是一个
language-facing syntax form；value hname 由 rt `declare` 分配。
phase 里的 `#%define-values` 仍然由宏语言处理，但记录为
`macro-binding kind = phase-value`，不是语言 value。

### 4.3 `expand-program.rkt` 的关键拆分

当前 `expand-program` 同时：

- 建宏图；
- 建 value/type 图；
- 解析宏 import；
- 做 profile/layout/rt-entry 检查；
- 产出 runtime order。

改成：

```text
expand-macro-program
  - 按宏 require 递归展开 provider 的宏
  - 只建 macro graph
  - 只产出 macro-program
```

以下全部移到 rt/driver：

- module profile 检查；
- layout module 检测；
- `bind-rt-entry` 唯一性；
- runtime value/type 依赖图；
- runtime order；
- value/type/label interface 解析。

### 4.4 `spec.rkt` 的拆分

通用 spec 解析移到 `common/module-spec.rkt`：

```scheme
(require-spec ...)
(provide-spec ...)
(name-spec space|#f name)
```

它只回答“surface 写了哪些路径、名字、space 选择器”，不回答“谁能导入/导出”。
宏前端和 rt 各自用自己的 binding/interface 数据做解析。

宏前端只使用：

```scheme
(macro-require-projection spec exports phase source)
(macro-provide-projection specs phase defs imports)
```

语言核心以后使用：

```scheme
(require-spec-language-projection spec) ; value/type/label
(provide-spec-language-projection spec)
```

---

## 5. 迁移顺序

| 阶段 | 内容 | 验收 |
|---|---|---|
| M1 | 新增 `macro-program` / `macro-module` / `macro-*` 数据形状和 `->datum` | 新 golden 只含宏数据 |
| M2 | `spec.rkt` -> `common/module-spec.rkt`；加 macro projection | 同一 form 可被不同 consumer 投影 |
| M3 | `binding.rkt` / `interface.rkt` 改成宏 only | 宏 golden 不含 value/type/label |
| M4 | `expand.rkt` env/emit 分离；value 定义不再装 binding | 宏展开结果不变；value 定义保留 |
| M5 | `expand-program.rkt` 只建 macro graph | runtime order 测试移走 |
| M6 | 删除 `namespace` / `binding-entry` / `protocol-request` / `export-event.type` | grep 无残留 |
| M7 | rt `declare` 消费 `macro-program` / `macro-module`，建立自己的 value/type/label 环境（部分完成） | rt 端到端 |

M1–M3 可以先加新形状、旧路径保留；M4–M6 再做硬切换。

---

## 6. 不变量

| ID | 不变量 |
|---|---|
| MF1 | 宏前端输出不含 value/type/label 的 binding identity |
| MF2 | 宏前端输出不含 language module interface / 导出类型 |
| MF3 | `macro-binding` 没有 `space` 字段；只有 transformer / phase-value |
| MF4 | `require` / `provide` / `replace` 从同一 surface form 做独立投影；不重写 surface form |
| MF5 | 宏投影只包含实际存在的宏；不存在“deferred”记录 |
| MF6 | 裸名字不在宏 space 不是错误；显式 `(macro x)` 缺失才是错误 |
| MF7 | 宏图只含宏依赖；runtime graph 在 rt |
| MF8 | `layout-bind` / `bind-rt-entry` 对宏前端是 opaque syntax |
| MF9 | syntax-property 对宏前端 opaque；语言属性由 rt 定义 |
| MF10 | 宏前端不安装 module-level value binding；value hname 由 rt 分配 |
| MF11 | `module-graph` 的每条 require-edge 两端都有 node；host / 按需加载模块也登记为 node |
| MF12 | `macro-program.expansion-order` 是实际 DFS 完成顺序；`macro-graph` 只是展开相关性投影 |

---

## 7. 已定决定

1. **混合协议 form 保留**：`require`/`provide`/`replace`/`#%define-values`/
   `layout-bind`/`bind-rt-entry` 保留在 language-facing syntax，删除纯宏定义；
   rt 自己处理 value/type/label space（已实现）。
2. **显式 space selector**：`(macro x)` 由宏前端精确校验；`(value x)` /
   `(type x)` / `(label x)` 不进入宏投影，也不由宏前端报错；裸名字只投影
   实际存在的宏（已实现）。
3. **`common/module-spec.rkt`**：采用为通用 require/provide 语法解析，不决定
   value/type 语义（已实现）。
4. **目录名**：生产目录是 `compiler-rebuild/macro/`；旧 binding/interface/spec
   移到 `compiler-rebuild/spec/legacy/`（已实现）。

---

## 8. 当前进度

| 阶段 | 状态 | 产物 |
|---|---|---|
| M1 | ✔ | `macro/model.rkt`：`macro-program` / `macro-module` / `macro-*` + datum |
| M2 | ✔ | `common/module-spec.rkt` + `macro/protocol-projection.rkt` + `tests/macro/projection-test.rkt` |
| M3 | ✔ | `macro/binding.rkt` + `macro/interface.rkt`；scope-aware 宏身份/导入/导出 + golden |
| M4 | ✔ | `expand.rkt` 不再安装 module-level value binding；`#%define-values` 展开 RHS 后保留；require/provide/replace/layout-bind/bind-rt-entry 保留在 language-facing syntax |
| M5 | ✔ | `expand-program.rkt` 只建 macro graph；删除 value/type 图、runtime order、profile/layout/rt-entry 检查 |
| M6 | ✔ | 内部改用 `macro-binding` / `macro-interface`；删除旧 `macro-convert`；保留 `model.rkt` 作为 `macro-program` 数据形状；host module 直接产 `macro-interface` |
| M6.5 | ✔ | `common/module-graph.rkt` + `macro/module-graph-view.rkt`；`macro-program` 同时携带完整 module-graph 和 macro 子图 |
| M6.6 | ✔ | `macro/expand.rkt` 拆为 `expand-basic` / `module-expand` / `phase-expand` + facade |
| M6.7 | ✔ | 命名 phase；`(for-phase ...)` require/provide；`for-syntax` 糖；phase-language value 跨模块导入/导出 |
| M7 | 部分完成 | rt `declare` 已消费 `macro-module`，建立 value/type/label 环境；`module-graph` 自动 value/type 投影、runtime graph 仍待接入 |

M1–M6 已完成：production `expand-program` 直接产出 `macro-program`；module env、
require/provide、macro graph、host module 都使用 `macro-binding` /
`macro-interface`。旧 `macro-convert` 已删除；`model.rkt` 保留为
`macro-program` 数据形状。旧 `binding.rkt` / `interface.rkt` / `spec.rkt` 只保留给
`spec/` 数据页，不再从 `macro/api.rkt` 导出。


---

## 9. 当前文件结构

```text
compiler-rebuild/
  common/
    api.rkt              syntax + scope 基础门面
    syntax.rkt           syntax object / srcloc / nil spine
    scope.rkt            scope / hname / key / module-id
    phase.rkt            named phase symbols / phase-name? / phase=?
    diagnostic.rkt       diagnostic 数据
    error.rkt            syntax-exn / raise-diagnostics!
    module-spec.rkt      require/provide 语法解析
    module-graph.rkt     共享 syntax-level require/provide 图

  macro/
    api.rkt                  宏前端门面
    model.rkt                macro-program / macro-module / macro-* 数据
    graph.rkt                macro-graph / macro-edge / 依赖顺序
    binding.rkt              macro-def-req / macro-binding / 身份分配
    interface.rkt            macro import/export 解析
    protocol-projection.rkt  macro require/provide 投影
    module-graph-view.rkt    module-graph -> macro-graph 投影
    accessors.rkt            macro-program / macro-module 访问器
    expand.rkt               展开 facade
    expand-basic.rkt         通用宏展开 / head / transformer 应用
    expand-program.rkt       按需展开模块，维护 module-graph，产出 macro-program
    module-expand.rkt        module macro env 编排 / letrec / require / provide
    module-env.rkt           宏环境 pure key/identity helpers
    module-phase.rkt         begin-for-syntax 定义解析
    module-output.rkt        macro-module / protocol / interface 装配
    context.rkt              expansion context
    head.rkt                 head 分类
    initial-binding.rkt      宏语言初始 binding 数据
    initial-env.rkt          宏语言初始环境
    host-module.rkt          Racket 宿主宏模块
    phase-store.rkt          transformer / phase-language value opaque store
    phase-env.rkt            phase 词法环境
    phase-eval.rkt           phase 求值
    phase-expand.rkt         phase 宏语言展开
    phase-prelude.rkt        phase prelude
    phase-prims.rkt          phase primitives
    syntax-pattern.rkt       pattern helpers
    syntax-rules.rkt         syntax-rules
    syntax-case.rkt          syntax-case / with-syntax
    quasiquote.rkt           quasiquote

  spec/
    legacy/              旧 binding/interface/spec 参考数据页
    binding/ phase/ head/ reader/   旧参考页

  tests/
    run.rkt              并行 runner（自动发现、最大线程、30s timeout）
    macro/               宏展开 / 宏投影测试
    graph/               module-graph 投影测试
    legacy/              旧参考页 golden
```
