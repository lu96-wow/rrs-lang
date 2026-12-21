# 信息模型：Entity、Facet、Store、srcloc 与卫生身份

本文件定义全项目共享的数据基础。层文档只描述在此基础之上的具体记录；不得再自建 s-exp tagged-list 作为层间基本契约。

## 1. 基础类型

下面的 Racket `struct` 均为语义示意；实现使用不可变结构化记录，打印视图由 view 层提供。

### 1.1 源码位置：`srcloc`

`srcloc` 是全项目统一的报错与溯源信息。

```racket
(struct source-id (kind value) ...)
;; kind = path | virtual | builtin
;; value = path/string/symbol，用于定位 SourceUnit

(struct srcloc
  (source-id   ; source-id
   start       ; 非负整数，起始偏移，含
   end)        ; 非负整数，结束偏移，不含
  ...)

(struct origin
  (kind        ; source | synthetic
   srcloc      ; 用户源位置，若可用
   parent       ; #f | entity-id | info-key，合成来源
   reason)     ; #f | symbol，合成原因
  ...)
```

约定：

- `start <= end`，区间为源文本上的半开区间；
- 具体偏移单位由 `source` 模块统一解释（当前实现约定为 source 文本的字符偏移；所有行列转换集中在 source map）；
- 所有 reader 产生的 syntax node 必须带 `srcloc`；
- 宏/前端合成的节点使用 `origin(synthetic, parent, generated-from-srcloc)`，并保留触发 form 的 `srcloc`；确实无法获得位置时显式用 `#f` 表示缺失，不静默填假位置；
- diagnostic、AST node、place、asm、core instruction、frame/layout/export 等需要用户溯源的记录都携带 `origin` 或直接携带 `srcloc`；
- 诊断、错误文本、debug view 都从 `srcloc`/`origin` 派生位置，不解析字符串。

### 1.2 源码单元

```racket
(struct source-unit
  (id          ; source-id
   language    ; rt | scheme | unknown
   text        ; string，完整源文本
   name)       ; 显示名/路径
  ...)
```

一个 `SourceUnit` 只描述一个原始输入文件/字符串。解析器的依赖读取以 `source-id` 记录，不把文本重复复制进语法节点。

## 2. 卫生身份与作用域

### 2.1 Scope / ScopeSet

```racket
(struct scope
  (id          ; 单调递增整数，编译会话内唯一
   key         ; 稳定 hash 贡献值
   kind        ; module | local | syntax | ...（显示/调试）
   interned?)  ; 是否 interned scope
  ...)

(struct scope-set
  (scopes      ; 按 id 降序的 scope 列表
   ids         ; 按 id 降序的 id 列表，binding table key
   count
   code)       ; xor hash，用于快速拒绝不等集合
  ...)
```

语义：

- `scope-set` 是不可变集合；
- binding 挂在 scope-set 上，查找 identifier 时选最大合法子集；
- 多个最大绑定产生歧义诊断，不静默选一个；
- `bound-free-identifier` 相等判断：
  - bound identifier：同 spelling + 同 scope-set；
  - free identifier：解析到相同 binding identity，或都未绑定且 spelling 相同；
- `scope-world` 是编译会话内的可变表（id 分配 + binding table），不跨层传递；跨层只传递可打印/可比较的 `scope`/`scope-set`/`hname` 数据。

### 2.2 BindingKey 与 Hname

```racket
(struct module-key
  (path         ; module-path
   phase        ; 命名 phase 符号
   defined-sym) ; symbol，模块内定义符号（经卫生规则消歧）
  ...)

(struct local-key
  (name         ; symbol，原始拼写
   id)          ; 会话内唯一整数
  ...)

(struct hname
  (space        ; macro | phase | value | type | label
   key          ; module-key | local-key
   spelling)    ; 仅用于展示/导出/诊断
  ...)
```

身份规则：

- **`hname` 的相等只看 `(space, key)`，忽略 `spelling`**；
- 模块级 `defined-sym` 的分配必须基于 scope 比较（plain 用原名，否则生成 `x.1` 等唯一符号）；
- 局部绑定 key 每次绑定新分配 `local-key`，同名不同绑定不会相等；
- 后续语言层的 `symbol-id` / `local-id` 由这里解析得到，不等价于显示名。

解析后的稳定引用：

```racket
(struct symbol-id
  (module       ; module-id
   space        ; value | type | label | ...
   phase        ; phase
   defined-sym) ; 已消歧的模块内定义符号
  ...)

(struct local-id
  (owner        ; function-id / module-id
   key          ; local-key
   name)        ; 展示名
  ...)

(struct field-key
  (name         ; symbol
   scope-ids)   ; scope-set ids；字段身份带声明卫生作用域
  ...)

(struct field-id
  (struct-type-id ; type-id，kind=nominal
   key)         ; field-key
  ...)
```

跨模块/字段解析：

- 模块内标识符引用解析为 `symbol-id` 或 `local-id`；
- import 绑定把本地引用映射到 provider 的 `symbol-id`；
- struct 字段引用解析为 `field-id`（通过字段名 + scope 最大子集，跨模块无法子集匹配时仅允许唯一名称匹配）；
- 任何下游记录都保存解析后的 ID，不保存原始 spelling 作为身份。

## 3. Entity 与 EntityId

Entity 是编译器中的稳定对象/单元。EntityId 是强类型记录；它直接作为 `info-key` 的 entity 字段使用，不再包一层冗余 wrapper。实现中所有 EntityId 构成一个明确的 variant 联合：

```text
EntityId =
  source-id | module-id | symbol-id | local-id | type-id |
  function-id | global-id | ast-id | program-id | world-id | image-id
```

`ast-id`、`syntax-tree-id`、`syntax-node-id` 等是 owner-scoped 的结构 ID
（内嵌于其 owner 的 facet value 中），只有在需要单独挂 facet 时才提升为
store 的顶层 EntityId；它们必须带 owner/tree 信息，不能只用一个裸整数。

基础定义：

```racket
(struct module-id
  (path         ; symbol 或符号列表，规范化模块路径
   lang)        ; rt | scheme | ...；模块语言
  ...)

(struct function-id
  (module       ; module-id
   symbol)      ; symbol-id（value 空间函数）
  ...)

(struct global-id
  (module       ; module-id
   symbol)      ; symbol-id（value 空间全局）
  ...)

(struct type-id
  (kind         ; builtin | nominal
   symbol-id    ; #f | symbol-id（nominal 类型必有，space=type）
   name)        ; symbol；builtin 类型用规范名，nominal 类型可为显示名
  ...)

(struct ast-id
  (function     ; function-id
   index)       ; 函数内 AST 节点序号
  ...)

(struct syntax-tree-id
  (module       ; module-id
   generation)  ; reader=0 / 宏展开/重写代次
  ...)

(struct syntax-node-id
  (tree         ; syntax-tree-id
   index)       ; 该树内节点序号
  ...)

(struct program-id
  (key)         ; 一次编译程序的稳定标识（模块图入口/驱动提供）
  ...)

(struct world-id
  (name)        ; rt | scheme | ...
  ...)

(struct image-id
  (name)        ; 一次 image 组合的稳定标识
  ...)
```

说明：

- 具名 struct/type 的身份由 `type-id(kind=nominal, symbol-id=...)` 确定，`symbol-id` 来自卫生 hname，不能用显示名或模块路径+字符串拼接代替；
- 内建类型用 `type-id(kind=builtin, name=...)` 比较，或直接使用规范 type 常量；
- 结构类型（ptr/array/vector/lambda-ptr 组合）不是 nominal entity，由类型记录本身结构化比较，不需要 `type-id`；
- `field-id` 的 `struct-type-id` 指向 nominal `type-id`；

相同实体在不同层反复使用同一个 ID；例如一个函数在 `function/raw-ast`、`function/core`、`function/frame`、`function/asm` 中的 entity 都是同一个 `function-id`。

## 4. Facet 与 InfoKey

### 4.1 Facet

Facet 是实体上的信息类别 token。建议按命名空间写：

```text
source/*, module/*, syntax/*, binding/*, macro/*, phase/*,
symbol/*, type/*, struct/*, function/*, global/*, core/*,
world/*, image/*, diagnostic/*
```

Facet 是注册表中的 descriptor，不是任意字符串。每个 facet schema 声明：

```racket
(struct facet-schema
  (facet                  ; symbol
   owner-entity-kind      ; module | symbol | function | ... | any
   cardinality            ; one | collection
   value-kind             ; 语义类型 tag / validator
   producer-id            ; translator-id
   dependencies           ; 允许的 info-key 依赖说明
   validators             ; (listof (value -> (listof diagnostic)))
   view-ids)              ; (listof view-id)
  ...)
```

### 4.2 InfoKey / InfoEntry

```racket
(struct info-key
  (entity      ; entity-id
   facet)      ; facet symbol
  ...)

(struct info-entry
  (key         ; info-key
   value       ; 强类型记录，见各层文档
   producer    ; translator-id
   deps        ; (listof info-key)
   origin      ; origin | srcloc | #f
   status      ; complete | partial | failed
   revision)   ; 编译会话内版本/序号
  ...)
```

集合 facet 的约定：

- `value` 是明确的记录（例如 `declaration-index`、`module-core`），不是散落的 alist；
- 集合成员要确定性排序，通常按 `canonical-id` 排序或按源码顺序（如果语义要求顺序则显式保存顺序）；
- 如果集合项本身也是实体，value 中存 ID 列表，成员信息放在对应实体的 facet 中。

## 5. CompileStore

```racket
(struct compile-store
  (entries        ; hash[info-key -> info-entry]
   by-facet       ; hash[facet -> index]
   producers      ; hash[facet -> translator]
   schemas        ; hash[facet -> facet-schema]
   diagnostics    ; hash[diagnostic-id -> diagnostic]
   source-map     ; source-id -> source-unit
   next-revision)
  ...)
```

### 5.1 查询

```racket
(store-get store entity facet)           ; value | #f
(store-has? store entity facet)          ; boolean
(store-require store entity facet)       ; value，缺失/失败则按 producer 解析
(store-list store facet)                 ; (listof (cons entity-id value)) 有序
(store-deps store entity facet)          ; (listof info-key)
(store-diagnostics store)                ; (listof diagnostic)，确定顺序
```

### 5.2 生产

```racket
(struct translation-result
  (produced       ; (listof (list info-key value origin deps))
   diagnostics)   ; (listof diagnostic)
  ...)
```

translator 只提交自己声明的 facet；store 负责：

- 检查 facet 归属/唯一生产者；
- 检查 value 的 schema；
- 记录 deps/revision；
- 保存诊断并做 owner 关联。

### 5.3 依赖与按需

- 查询某 facet 时若缺失且注册了 producer，可按依赖解析生成；
- 逻辑依赖图必须无环（module require 的环由 module graph 诊断）；
- 物理实现可以先按固定阶段顺序运行，但每个产生的 facet 仍必须记录真实依赖，以保证后续增量/调试/打印一致。

## 6. 诊断与溯源

### 6.1 Diagnostic

```racket
(struct diagnostic
  (id          ; diagnostic-id
   kind        ; reader | declare | parse | typecheck | alloc | backend | link | ...
   severity    ; error | warning | note
   owner       ; info-key | entity-id | translator-id
   srcloc      ; srcloc | #f
   origin      ; origin | #f
   code        ; symbol，稳定错误码
   message     ; string
   data        ; 诊断附加数据（记录，不是嵌套 s-exp 契约）
   compiler-site) ; #f | 编译实现自身位置，仅 debug 展示
  ...)
```

规则：

- 默认面向用户的错误信息由 `kind`/`code`/`message` + `srcloc` 构成；
- 诊断数据不包含宿主异常对象、过程或可变对象；
- pass/translator 不 `raise` 诊断；在 driver/CLI 边界统一转异常或输出；
- `srcloc` 缺失时显式标为 `#f`，不伪造位置；合成节点用 `origin` 指向上游。

### 6.2 Provenance

`info-entry.deps` 是主要的 provenance 图。另外可选：

```racket
(struct provenance
  (key          ; info-key
   inputs       ; (listof info-key)
   origin       ; origin
   translator)  ; translator-id
  ...)
```

任何可打印视图都可以输出依赖树，用于回答“这个指令/布局/ABI 是从哪来的”。

## 7. 视图（View）与打印

View 是**派生**的只读投影：

```racket
(struct view-spec
  (id           ; view-id，如 sexp / summary / deps
   facet        ; 适用 facet
   run          ; value + store -> printable tree（不参与语义输入）
   deterministic?)
  ...)
```

约束：

- `view/sexp` 输出的树只用于打印/调试/测试快照；
- 不保证所有 view 可逆；
- 若某个 artifact 需要持久化/交换（如 world-artifact、image），另行定义正式的 encode/decode，不以调试 view 代替；
- view 必须对同一输入产生确定输出，不能依赖 hash 迭代顺序或宿主对象地址。

## 8. 通用不变量

| ID | 不变量 |
|---|---|
| IM1 | 跨层信息寻址使用 `(entity, facet)`；s-exp 只出现在 view 层 |
| IM2 | `srcloc` 是唯一源码位置/报错溯源类型；合成节点通过 origin 指向父级/触发位置 |
| IM3 | 名称身份由 scope/hname/解析后 ID 决定；spelling 仅用于显示 |
| IM4 | 跨实体只引用 ID；facet value 不内联其他实体的完整内容 |
| IM5 | 每个 facet 单一生产者、不可变 value，deps 可追踪 |
| IM6 | 诊断独立存储，是数据；异常只在 driver 边界 |
| IM7 | 所有集合 facet 输出确定顺序 |
