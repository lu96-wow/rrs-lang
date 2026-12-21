# 前端读取层：Source / 复合读取器 / rt reader

本层负责把源文本翻译为“模块 + 语法树 + 协议路径 + 源依赖”。它不决定语言值/类型/标签语义，也不执行宏展开。

## 1. 职责与入口

```text
SourceUnit
  -> 顶层 form 分块（复合读取器）
  -> 按模块 header/首词选择 rt reader 或 scheme reader
  -> 语言归一化：module/shorthand、默认语法模块、require/provide 路径解析
  -> ModuleDraft + SyntaxTree + ProtocolForms + SourceDeps + Diagnostics
```

两套后端 reader 保持完整独立：

- `frontend/reader/`：rt reader；
- `scheme` reader 未来独立实现；
- 复合/混合读取器只扫描顶层 chunk、判定语言并分派，不实现第三套 datum reader 或语言策略。

## 2. 输入信息

### 2.1 SourceUnit

使用 [info-model.md](info-model.md) 的 `source-unit`：

```racket
(struct source-unit
  (id          ; source-id
   language    ; unknown | rt | scheme
   text        ; string
   name)       ; path/string 显示名
  ...)
```

`language` 在 reader 选定后可写回；文件扩展名不决定语言，语言由内容 header 或显式调用参数决定。

### 2.2 ReaderPolicy

reader 策略属于配置，不属于语法数据：

```racket
(struct reader-policy
  (language            ; rt | scheme
   default-syntax-file ; path 或 source-id，可为 #f
   allow-quote?        ; rt #f, scheme #t
   literal-normalizers ; 语言特定字面量归一化规则
   ...)
```

## 3. Reader 输出实体与 facet

### 3.1 ModuleDraft

```racket
(struct module-id
  (path         ; symbol | (symbol ...) 规范化模块路径
   lang)        ; rt | scheme
  ...)

(struct module-header
  (module-id
   source-id           ; 定义该模块的 SourceUnit
   header-srcloc       ; module/简写 form 的 srcloc
   default-less?       ; 是否源码显式写了完整 module header
   ...)

(struct module-draft
  (module-id
   header
   tree-id             ; syntax-tree-id，reader 初始语法树
   form-ids            ; (listof syntax-node-id)，顶层 form 顺序
   ...)
```

Facet：

| Facet | Value | 作用 |
|---|---|---|
| `(module, module/header)` | `module-header` | 模块身份、语言、源单元、header 位置 |
| `(module, module/draft)` | `module-draft` | 顶层 form 索引，供宏前端消费 |
| `(module, module/protocol-forms)` | `protocol-forms` | 归一化后的 require/provide form 及路径 |
| `(module, module/deps)` | `source-deps` | reader 发现的文件/模块依赖 |
| `(module, syntax/tree)` | `syntax-tree` | 语法节点根集合与索引 |
| `(source, source/unit)` | `source-unit` | 源文本与语言 |

### 3.2 SyntaxNode

不再把 `stx` 作为嵌套列表直接跨层传递。语法是一棵以 ID 引用的实体图/树：

```racket
;; syntax-tree-id / syntax-node-id 定义见 info-model.md；node-id 带 tree-id，
;; 防止 reader 树与宏展开树/不同模块的节点序号碰撞。

(struct syntax-tree
  (id            ; syntax-tree-id
   root-ids      ; (listof syntax-node-id)，按源码顺序
   nodes)        ; hash[syntax-node-id -> syntax-node]，只读索引
  ...)

(struct syntax-node
  (id
   kind          ; atom | list | module-form | protocol-form | literal-form
   srcloc        ; srcloc，必须存在（除纯合成内部节点外）
   origin        ; origin；reader 节点为 source origin
   props         ; 属性记录/alist，包含 origin/宏属性等
   scopes        ; scope-set；reader 初始为空，宏前端建立模块 scope
   payload       ; kind 特定的强类型 payload
   child-ids     ; list 的 children，或 #f
   tail-id)      ; 点对 tail syntax-node-id | #f
  ...)
```

Payload 变体：

```racket
(struct atom-syntax
  (value         ; symbol | exact-integer | boolean | ...
   ) ...)

(struct list-syntax
  () ...)          ; children 在 syntax-node 的 child-ids/tail-id

(struct literal-syntax
  (kind          ; char | string | bytes | vector
   payload       ; 强类型字面量数据
   ) ...)
```

说明：

- reader 的单字符/字符串/字节/向量在语法阶段保留为规范化字面量节点：
  - char 记为 `char-syntax(spec)`，求值留到语言前端 literal translator；
  - string/bytes 保留字节序列，不把宿主 Racket string/bytes 作为跨层对象；
  - vector 保留元素 syntax-node-id 列表。
- `#%utf8` / `#%string` / `#%bytes` / `#%vector` 只作为语法节点 kind（或 head 标记），不需要作为可打印 s-exp 传给下游。
- `props` 和 `scopes` 在语法节点上保存，语言前端/宏前端通过 ID 访问；
- `syntax-tree` 一旦由 reader 产出即不可变；宏前端添加 scope 或展开宏时产生新的语法节点/新树（可共享未变更子树），不原地修改旧节点；
- `syntax/tree` facet 的值是 `syntax-tree`（根 ID 列表 + 节点索引），不是散落在 store 外的 mutable 列表。

### 3.3 模块形式归一化

reader 完成以下规范化，但仍保持为 syntax node 结构：

1. 简写 `(rt ...)` / `(scheme ...)` 包装为 `(module <path> <lang> ...)`；
2. 源码顶部完整 `(module <path> <lang> ...)` 校验语言匹配；
3. 同一编译程序中规范化 module path 必须唯一（lang 是模块属性，不参与路径唯一性判定；同路径多语言/重复定义报诊断）；
4. `require` / `provide` 中的相对路径解析为规范化绝对 `module-path`；
5. 自动注入默认语法模块 require（同一语言分区）；
6. `begin` / `replace` 中的协议 form 递归归一化路径；
7. 记录 reader 发现的源依赖，供 loader/宏前端按需加载。

### 3.4 ProtocolForms

```racket
(struct protocol-form
  (kind          ; require | provide
   form-id       ; syntax-node-id
   srcloc        ; 该 form 的位置
   raw-head      ; 原始协议 head symbol
   resolved-paths ; (listof module-path)，已绝对化
   ...)

(struct source-deps
  (deps          ; (listof module-path)，按首次发现顺序去重
   entry?        ; 哪个依赖/模块是入口）
  ...)
```

真正的 require/provide 投影由宏前端和语言前端各自的 translator 消费；reader 只保证路径已归一化、源依赖已记录。

## 4. 复合读取器的分块规则

复合读取器需要：

1. 扫描顶层平衡 form 边界（识别字符串、字符、块注释、行注释、quote 语法、括号族、`#u8(`/`#vu8(` 等）；
2. 对每个 chunk 判断语言：
   - 首词 shorthand `rt` / `scheme`；
   - 或 `(module <path> <lang> ...)` 中的 `<lang>`；
3. 将 chunk 连同源偏移位置交给对应独立 reader；reader 在原始 source 文本上解析，保持绝对 `srcloc`；
4. 去重默认语法模块，合并多语言模块结果；
5. 文件模式下递归依赖按目标文件的 header/声明语言选择 reader。

复合读取器不创建自己的 `syntax` 对象；它只输出合并后的 `module-draft` 列表和入口模块标识。

## 5. 输出给下一层的最小契约

宏前端需要：

- 模块身份：`module-id`、`module-header`；
- 语言：`lang`；
- 语法节点图：`syntax/tree` + `module-draft.form-ids`；
- 每个语法节点的 `srcloc`、`origin`、`props`、初始 scope；
- 归一化后的协议 form 与解析路径；
- 源依赖列表（按需加载 provider）。

宏前端**不需要**：

- reader 内部 token/lexer 状态；
- 宿主 Racket 的 syntax object；
- reader 的临时 mutable cursor；
- 语言求值后字面量值（由语言层 literal translator 处理）。

## 6. 诊断与可打印

- reader 诊断使用 `diagnostic`，必须带 `srcloc`（源文本位置）和 `kind='reader'`；
- 复合读取器扫描错误、括号不匹配、未终止字符串等都在本层形成诊断数据；
- 可打印视图至少提供：
  - `module/header` 摘要；
  - `syntax/tree` 的 sexp-ish 树（由 view 注册表派生，字段含 kind/srcloc/children，不保证可回读）；
  - `module/protocol-forms` 和 `module/deps` 列表；
- `srcloc` 在 view 中应可直接显示 source + [start,end)。

## 7. 不变量

| ID | 不变量 |
|---|---|
| FR1 | 两套后端 reader 完整独立，不共享 lexer/datum/模块策略核心；复合读取器只分派 |
| FR2 | 文件扩展名不决定语言；语言由内容 header/显式输入决定 |
| FR3 | 每个源码 syntax node 必须带 `srcloc`；合成节点带 `origin` |
| FR4 | reader 只归一化路径/默认模块/字面量语法形式，不解释值/类型/标签/宏语义 |
| FR5 | `SyntaxNode` 通过 ID 引用 children，不把宿主对象和可变 reader 状态跨层带出 |
| FR6 | 输出模块/依赖/语法顺序确定，按源码顺序保存 |
