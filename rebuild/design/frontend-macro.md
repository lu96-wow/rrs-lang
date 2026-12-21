# 宏前端层：作用域、phase、模块图与展开结果

共享宏前端负责宏/phase 空间的卫生展开和语言无关的模块依赖图。它不读写语言 value/type/label 语义；这些语义由各语言前端从展开后语法自行投影。

## 1. 输入

来自 [frontend-reader.md](frontend-reader.md)：

- `module-id` / `module-header`；
- `module-draft`（顶层 form ID 顺序）；
- `syntax/tree`（语法节点，含 `srcloc`、`origin`、`props`、`scopes`）；
- `module/protocol-forms`（已解析路径的 require/provide）；
- `module/deps`。

运行时需要的宏依赖 provider 的：

- `(module, module/expanded-syntax)`；
- `(module, macro/interface)`、`(module, macro/definitions)`；
- `(module, module/protocol)` 或 `module/graph`。

## 2. 作用域与绑定身份

### 2.1 ScopeWorld（编译会话态）

```racket
(struct scope-world
  (tables         ; binding 表：phase -> space -> symbol -> scope-set -> binding
   next-scope-id
   next-key-id
   next-symbol-id
   defined-tables) ; 模块 defined-sym 消歧表
  ...)
```

`scope-world` 属于编译会话可变状态，**不跨层输出**；本层输出的是其中的稳定投影：`scope`、`scope-set`、`hname`、`binding-id`。编译会话提供一个共享的 scope/fresh-id 分配服务，宏前端和语言前端使用同一个 id 空间以避免局部 scope id 冲突；但各自只写自己的 binding 投影。

### 2.2 Binding

```racket
(struct binding-id (index) ...)

(struct binding-def
  (id             ; binding-id
   space          ; macro | phase | value | type | label
   hname          ; hname，身份 = (space, key)
   scope-set      ; 绑定的作用域集合
   kind           ; macro-def | phase-value | local | module | import | ...
   payload-id      ; 指向具体定义实体（宏定义、phase 值、语言声明等）
   source-srcloc   ; 定义位置
   origin)         ; origin
  ...)
```

规则：

- `binding-def.hname` 的身份比较忽略 spelling；
- 宏解析使用 `scope-set` 最大子集规则；冲突产生 `ambiguous` 诊断；
- 语言前端沿用同一卫生身份模型和同一 scope id 分配会话，但只写自己的 language binding index facet，不修改宏层的 `binding/scope`；
- 宏前端不读取 value/type/label 空间，语言前端不覆盖 macro/phase 空间；
- `scope-world` 不跨层输出；本层输出 `(module, binding/scope)` facet，值为 `module-binding-index`（模块 scope + 有序 `binding-def` + hname/scope-set 索引），语言前端通过它解析引用。

## 3. 宏定义、接口与 phase 值

```racket
(struct macro-def
  (hname          ; hname
   phase          ; 命名 phase
   kind           ; transformer | phase-def | syntax-rule | host-transformer
   scope-set      ; 定义处作用域
   srcloc         ; 定义位置
   origin
   transformer-id) ; #f | phase-value-id（宿主过程只存在 phase/values，不进入目标代码）
  ...)

(struct macro-export
  (name           ; symbol，导出 spelling
   hname          ; 精确身份
   space          ; macro 等
   phase
   origin)        ; source | macro
  ...)

(struct macro-import
  (local-name     ; importer 中的本地名
   hname          ; 目标身份
   space
   phase
   source-module  ; module-id
   origin)
  ...)

(struct macro-interface
  (module-id
   exports        ; (listof macro-export)
   imports)       ; (listof macro-import)
  ...)
```

Phase 值：

```racket
(struct phase-value-id (hname) ...)
(struct phase-value
  (id             ; phase-value-id
   hname
   phase
   value          ; 宿主 Racket 过程/box 等不透明值，仅在宏阶段存在
   opaque-datum)  ; 可打印占位（opaque procedure / phase-value）
  ...)
```

`phase-value.value` 是显式定义的不透明叶子，不进入语言前端/后端/镜像。需要打印时只能用 `opaque-datum` 摘要，不能序列化过程本身。

## 4. 语言无关 ModuleGraph

模块图是本层的共享核心数据结构，语言前端/跨世界分析都使用它做投影。

```racket
(struct module-node
  (module-id
   lang
   source-srcloc
   require-form-ids     ; (listof syntax-node-id)
   provide-form-ids)    ; (listof syntax-node-id)
  ...)

(struct require-spec
  (kind           ; path | rename | prefix | only | except | for-phase
   paths          ; (listof module-path)
   raw            ; 结构化 spec 数据（记录，不是 s-exp 契约）
   ...)
  ...

(struct require-edge
  (from            ; module-id
   to              ; module-id
   form-id         ; 原始 require form 的 syntax-node-id（诊断/溯源）
   spec            ; require-spec
   phase           ; runtime | syntax | 其他命名 phase
   origin          ; source | macro
   replace?        ; 是否 replace
   form-index       ; 同一模块内第几项 require
   srcloc)         ; require form 位置
  ...)

(struct module-graph
  (source-order    ; (listof module-id)
   nodes          ; (listof module-node)，按 source-order
   require-edges) ; (listof require-edge)，按记录顺序确定
  ...)
```

`module-graph` 保留完整依赖边，不做空间过滤。消费者：

- 宏前端：按 `phase=syntax` 及可能导入宏的 spec 做展开调度；
- rt/scheme 语言前端：按 `phase=runtime` 投影 value/type 导入导出与 provider-first 顺序；
- 跨世界：scheme -> rt require 保留为 boundary 依赖，rt 不向 scheme 投影 value/type。

### 宏相关投影

不再必需单独把 `macro-graph` 作为一个阶段大对象；可作为从 `module-graph` 派生的索引 facet：

```racket
(struct macro-edge
  (from module-id
   to module-id
   phase
   form-index
   srcloc)
  ...)
```

用于宏展开顺序与环检测；它必须是 `module-graph` 的可重算投影，不重复存原始协议 form 的完整副本。

## 5. 展开结果

### 5.1 ExpandedModule

宏展开的核心输出是**面向语言前端的展开后语法**，而不是旧 `macro-program` 大包裹：

```racket
(struct module-binding-index
  (module-scope          ; 模块作用域
   bindings              ; (listof binding-def)，按发现/定义顺序
   binding-by-hname)     ; hname -> binding-def 索引
  ...)

(struct expanded-module
  (module-id
   form-ids              ; (listof syntax-node-id)，宏展开后的顶层 form 顺序
   syntax-tree)          ; expanded syntax-tree（带新的 generation tree-id，节点图保留/继承 srcloc 与 origin）
  ...)
```

注意：`form-ids` 保留语言可见的顶层结构及 `replace`/`begin` 等语言/协议 form，不在宏层提前按 value/type 空间删除或归并；语言前端根据自己的空间规则计算有效 form。

对应 facet：

| Facet | Value | 作用 |
|---|---|---|
| `(module, module/expanded-syntax)` | `expanded-module` | 语言前端读取展开后语法 |
| `(module, binding/scope)` | `module-binding-index` | 模块 scope + 绑定身份索引，供语言层解析 |
| `(module, macro/definitions)` | `macro-def` 列表 | 宏定义信息/宏接口 |
| `(module, macro/interface)` | `macro-interface` | 宏导出/导入投影 |
| `(module, module/protocol)` | `module-protocol` | require/provide 投影结果 |
| `(module, module/graph)` | `module-graph` | 共享模块图 |
| `(module, expansion/order)` | `(listof module-id)` | 实际展开顺序 |
| `(module, phase/values)` | `phase-value` 索引 | 宏阶段值引用（不进入目标代码） |

### 5.2 ModuleProtocol

```racket
(struct module-protocol
  (module-id
   requires      ; (listof protocol-require-result)
   provides      ; (listof protocol-provide-result)
   ...)

(struct protocol-require-result
  (form-id       ; syntax-node-id
   paths         ; (listof module-id)
   origin        ; source | macro
   replace?
   imports)      ; (listof import-entry)，按空间/phase 精确投影
  ...)

(struct protocol-provide-result
  (form-id
   origin
   replace?
   exports)      ; (listof export-entry)
  ...)
```

宏层只填充/检查 macro/phase 空间；value/type/label 的 import/export 由语言前端基于同一份 protocol form 投影到自己的声明。

## 6. 下一层真正需要什么

语言前端需要的 facet：

1. `(module, module/expanded-syntax)`：展开后语言语法树与顶层 form 顺序；
2. `(module, binding/scope)`：模块作用域、binding-def/hname/scope-set 索引（用于把标识符解析为 `symbol-id`/`local-id`）；
3. `(module, module/protocol)` 与/或 `(module, module/graph)`：require/provide 投影和 provider-first 顺序；
4. provider 的语言声明 facet（按需触发 provider 模块语言层编译）。

语言前端不需要：

- `phase-value.value` 中的宿主过程/box；
- 宏 transformer 的执行状态；
- 旧的 `macro-program` 整体列表；
- scope-world 的 mutable binding tables（只使用其稳定投影）。

## 7. 诊断与可打印

诊断要求：

- 宏解析错误、歧义、phase mismatch、缺失导出、require 冲突、宏环等均为 `diagnostic`；
- 必须带触发 form 的 `srcloc`，如有宏生成链则带 `origin`；
- 诊断内容不包含宿主 procedure/box 对象。

可打印视图：

- `module/expanded-syntax`：按有效 form 顺序打印语法树；
- `module/graph`：按 source-order 和 edge 顺序打印节点/边；`srcloc`/`form-id` 可定位原 form；
- `macro/interface`：按导出/导入身份（hname）打印，spelling 仅注释/展示；
- `phase/values`：不透明值显示稳定占位。

## 8. 不变量

| ID | 不变量 |
|---|---|
| FM1 | 宏前端只处理 macro/phase 空间和共享 module-graph；不读写 value/type/label 语义 |
| FM2 | 绑定/解析身份使用 scope-set + hname；spelling 不参与身份相等 |
| FM3 | phase 1 值只在宏阶段存在；不进入后续语言/core/image |
| FM4 | `module-graph` 保留完整 require/provide 信息；宏图是它的派生投影 |
| FM5 | 展开产生的语法节点保留/继承 `srcloc` 与 `origin` |
| FM6 | 诊断是数据；歧义、环、冲突在宏层形成诊断而不是宿主异常 |
