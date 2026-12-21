# rt 语言核心层：声明、类型、AST、存储计划与 lowering

rt 语言核心把展开后的 rt 语法翻译成共享 core IR 所需的语义信息。它是 rt 语言自己的 translator 集合；共享后端只消费 core IR，不理解 rt 语法。

## 1. 职责

```text
module/expanded-syntax + module/protocol + provider declarations
  -> 声明层（declare）
  -> 类型/布局/签名
  -> raw AST（parse）
  -> typed AST（check）
  -> optimized AST（optimize）
  -> storage plan（storage）
  -> module/core + function/core + global/core（lower）
```

各步骤可以按稳定顺序运行，但输出按实体/facet 存储，下一层按需查询。

## 2. 输入

从宏前端：

- `(module, module/expanded-syntax)`；
- `(module, module/protocol)` / `(module, module/graph)`；
- `scope-set`、`binding-def`、`hname` 身份投影；
- provider 的导入声明（按需触发 provider 编译/声明投影）。

从配置：

- 语言/目标 profile（类型宽度、指针/字节序、调用 ABI 等由后续 profile 消费）。

## 3. 声明与身份

### 3.1 声明实体

每个模块级定义（函数、全局、类型、结构）都对应稳定身份 `symbol-id`，其内部来源为卫生 hname：

```racket
(struct symbol-ref
  (symbol-id      ; symbol-id
   space          ; value | type | label
   srcloc          ; 定义/首次声明位置
   origin)
  ...)

(struct symbol-declaration
  (id             ; symbol-id
   name           ; 显示名/导出名（不参与身份）
   kind           ; function | global | type | import-reexport
   srcloc          ; 声明位置
   origin
   payload)        ; fun-decl | global-decl | type-decl 等声明变体记录
  ...)
```

Facet：

| Facet | Value | 作用 |
|---|---|---|
| `(module, module/declarations)` | `declaration-index` | 模块所有本地定义/导入索引，按声明顺序 |
| `(module, binding/language)` | `language-binding-index` | 语言层接收的语法绑定投影（scope-set/hname -> symbol-id/type/label），供 parse 解析引用 |
| `(symbol, symbol/declaration)` | `symbol-declaration` | 单个符号的声明信息 |
| `(type-id, type/definition)` | `type-definition` | 单个 nominal 类型的类型定义 |
| `(type-id, struct/layout)` | `struct-decl` | 单个 nominal struct 的大小/对齐/字段 |
| `(module, module/exports)` | `export-index` | value/type/label 导出投影 |
| `(module, module/imports)` | `import-index` | 导入绑定与本模块身份的映射 |
| `(module, module/entry)` | `module-entry` | 入口函数/入口模块信息 |
| `(module, module/declaration-diagnostics)` | `diagnostic` 列表 | 声明期诊断（或存 diagnostic store） |

`declaration-index` 仍保存**有序的 symbol-id 列表**，具体每条声明通过 `(symbol-id, symbol/declaration)` 查询。

### 3.2 函数/全局/类型声明记录

```racket
(struct fun-decl
  (symbol-id      ; symbol-id
   label          ; label；core code label
   ret-type       ; type
   param-types    ; (listof type)；形参名/局部 id 属于函数 AST，不在声明重复
   srcloc
   origin)
  ...)

(struct formal-param
  (index          ; 参数序号
   local-id       ; 函数形参的局部身份
   type           ; type
   name           ; 显示名
   srcloc)
  ...)

(struct global-decl
  (symbol-id
   label
   type
   srcloc
   origin)
  ...)

(struct type-decl
  (symbol-id      ; type 空间 symbol
   type-id        ; nominal type-id
   srcloc
   origin)
  ...)

(struct type-definition
  (id             ; type-id（nominal）
   type           ; 类型记录
   srcloc
   origin)
  ...)

(struct struct-decl
  (type-id        ; nominal type-id，作为实体身份
   size
   align
   fields         ; (listof struct-field)，按声明顺序
   srcloc
   origin)
  ...)

(struct struct-field
  (id             ; field-id
   type
   offset
   srcloc
   origin)
  ...)

(struct export-decl
  (name           ; 导出名 symbol
   space          ; value | type | label
   symbol-id      ; 本地/重导出身份
   origin)
  ...)

(struct import-decl
  (local-name     ; 导入后本地显示名
   space
   symbol-id      ; provider 身份
   source-module   ; module-id
   export-name
   srcloc
   origin)
  ...)
```

身份约束：

- 声明/查找/import/export 都用 `symbol-id`/`local-id`；
- 名字相同但 hname 不同是两个不同符号；
- 解析声明引用时先通过 scope 卫生规则解析出 `symbol-id`，再存到声明/索引中。

## 4. 类型系统记录

```racket
(struct bnum-type (width signed?) ...)
(struct ptr-type (pointee) ...)
(struct lambda-ptr-type (params ret) ...)
(struct struct-type (type-id) ...)
(struct array-type (elem n) ...)
(struct vector-type (elem n) ...)
```

原子类型：`bool`, `void`, `never`, `addr`, `val`, `char`, `string`, `bytes`。

类型记录必须支持：

- `type-equal?`：结构化相等（struct 用 `type-id`）；
- `type-size` / `type-align`：需要 `(type-id, struct/layout)` 查询（nominal struct）；
- `type-projection`：
  - `type->check-type`：保留 char/string/bytes 等语言区分；
  - `type->core-type`：投影到 core/backend 最小类型（char -> b32，string/bytes -> ptr b8，vector -> array 等）。

类型引用在 AST/声明中保存为类型记录或 ID；不允许在下游重新从显示名解析类型。

## 5. 语法（AST）记录

AST 节点是实体图，每个节点有稳定 `ast-id`、`srcloc`、`origin`、解析后的类型/引用 ID。

```racket
(struct ast-id (function-id index) ...)
(struct place-id (function-id index) ...)

(struct type-var
  (id)             ; 检查器分配的临时类型变量 id，只在 raw AST 阶段出现
  ...)

(struct ast-node
  (id             ; ast-id
   tag            ; literal | var | set | if | when | while | return | block |
                  ; let | call | call-ptr | lambda-ptr | prim | define-var |
                  ; make | zero | array-of | vector-literal | addr-of | read | asm
   srcloc         ; 每个语义节点保留
   origin
   type           ; type 或 type-var（raw AST）；check 后必须为具体 type
   payload)       ; tag 特定的强类型 payload 记录
  ...)

(struct place-node
  (id             ; place-id
   tag            ; var | field | index | deref
   srcloc
   origin
   type
   payload)       ; var -> local-id/symbol-id；field -> base + field-id；
                  ; index -> base + index ast-id；deref -> ptr ast-id + explicit type?
  ...)

(struct function-ast
  (function-id    ; function-id
   formals        ; (listof formal-param)
   ret-type       ; type
   body           ; ast-id
   nodes          ; hash[ast-id -> ast-node]，不可变只读索引
   places         ; hash[place-id -> place-node]，不可变只读索引
   srcloc
   origin)
  ...)
```

### 5.1 AST 变体 payload（概念形状）

```racket
(struct literal-ast (datum) ...)             ; datum 为 char-value/string-value/bytes-value/layout-ref-value 等强类型值
(struct var-ast (resolved-ref) ...)          ; symbol-ref | local-id
(struct set-ast (place value) ...)
(struct if-ast (test then else) ...)
(struct when-ast (test body) ...)
(struct while-ast (test body) ...)
(struct return-ast (value|#f) ...)
(struct block-ast (expr-ids) ...)
(struct let-binding (local-id type init srcloc) ...)
(struct let-ast (bindings body) ...)       ; bindings : (listof let-binding)
(struct call-ast (callee-symbol-id arg-ids) ...)
(struct call-ptr-ast (target arg-ids) ...)
(struct lambda-ptr-ast (target-symbol-id) ...)
(struct prim-ast (prim-name operand-ids) ...)
(struct define-var-ast (local-id type init|#f) ...)
(struct make-ast (struct-type-id field-pairs) ...)
(struct zero-ast (target-type) ...)
(struct array-ast (elem-type elem-ids) ...)
(struct vector-ast (elem-type elem-ids) ...)
(struct addr-of-ast (place-id) ...)
(struct read-ast (place-id) ...)

(struct asm-ast
  (bindings        ; (listof asm-binding)
   fixed           ; (listof (list name preg))
   effects         ; (listof effect-symbol)
   instrs)         ; (listof (list datum srcloc))
  ...)

(struct asm-binding
  (name            ; vreg asm 名
   mode            ; in | out | inout | temp
   ref             ; resolved-ref | #f
   type            ; type
   srcloc)
  ...)
```

字面量：

```racket
(struct char-value (codepoint) ...)
(struct string-value (bytes) ...)      ; UTF-8 字节序列
(struct bytes-value (bytes) ...)
(struct layout-ref-value (name kind) ...)
```

字面量不携带宿主 Racket string/bytes 对象作为跨层契约，内部字段为明确数据。

### 5.2 AST 阶段 facet

| Facet | Value | 说明 |
|---|---|---|
| `(function, function/raw-ast)` | `raw-function-ast` | parse 输出：局部键已解析，类型可为 type-var |
| `(global, global/raw-init)` | `raw-init-ast` | 全局初始化表达式 |
| `(function, function/typed-ast)` | `typed-function-ast` | check 输出：类型完全确定、literal range 校验完成 |
| `(function, function/optimized-ast)` | `optimized-function-ast` | optimize 输出：常量折叠、const-fun 调用折叠、let 常量传播 |
| `(function, function/constness)` | `constness-fact` | 常量函数/可折叠调用事实 |
| `(function, function/address-taken)` | `local-id 集合` | storage 需要的取地址事实 |

raw/typed/optimized 是同一 `function-id` 的不同 facet，而不是同一个 `rt-module` 类型靠阶段变量区分。

## 6. 存储计划

```racket
(struct storage-plan
  (vregs          ; (listof plan-vreg)
   slots          ; (listof plan-slot)
   params         ; (listof plan-param)
   sret           ; (listof slot-id)
   ...)

(struct plan-vreg
  (id             ; vreg-id
   ref            ; local-id | symbol-ref
   type
   kind           ; param | local（temp 由 lowering 在 core vreg 中创建）
   name)          ; 显示名
  ...)

(struct plan-slot
  (id             ; slot-id
   ref            ; local-id | symbol-ref | 'sret
   kind           ; param | local | aggregate | sret
   type
   name)
  ...)

(struct plan-param
  (index          ; 参数序号
   ref            ; param ref
   slot-id)       ; 参数槽
  ...)
```

Facet：`(function, function/storage)`。

分类规则语义：

- 聚合/向量 → `slot(aggregate)`；
- address-taken 标量 → `slot(local|param)`；
- 标量参数 → 参数槽 + entry vreg；
- 其他标量 → vreg；
- 聚合返回值 → hidden sret slot。

storage 输出按函数持有，不再有模块级大表；多模块需要时按 function-id 查询。

## 7. Lower 输出到 Core IR

Lower 读取：

- `(function, function/optimized-ast)`；
- `(function, function/storage)`；
- 相关 `symbol/declaration`、`(type-id, type/definition)`、`(type-id, struct/layout)`、`module/entry`、`module/exports`。

产生（core 记录详细定义见 [compile-core.md](compile-core.md)）：

| Facet | Value | 作用 |
|---|---|---|
| `(module, module/core)` | `core-module-index`（global-id/function-id 有序列表、入口、image-init） | 后端模块输入 |
| `(function, function/core)` | `core-function`（params/ret/vregs/slots/blocks/instrs/meta） | 后端函数输入 |
| `(global, global/core)` | `core-global`（label/type/init） | 全局数据输入 |
| `(function, function/core-deps)` | AST 节点 -> core 指令的 provenance（可选，或由 origin/deps 记录） | 调试/打印溯源 |

Lower 必须遵守：

- AST 中已解析的 `symbol-id`/`local-id`/`field-id` 映射为 core label/global/slot/vreg 引用；
- 每个 core instruction 保留原 AST/表达式 `srcloc`（源位置）或 `origin`（合成原因）；
- 构造常量/全局初始化不得丢失 `srcloc`；
- 聚合/返回值/ABI 细节通过声明/布局查询，不在 AST 中重复计算魔法数。

## 8. 多模块分析与 core 合并

旧的 `rt-program-analysis` 整体对象在新架构中拆为查询与派生索引：

1. 多模块顺序从 `(module, module/graph)` 按 `phase=runtime` 的 value/type require 边做 provider-first 拓扑排序；环/冲突形成诊断；
2. 每个 provider 模块按需产出自己的 `(module, module/declarations)`、`(module, module/exports)`、`(module, module/core)`；
3. 语言前端做 import 投影时，查 provider 的 `(module, module/exports)` 与对应 `(symbol, symbol/declaration)`，不复制 provider 的完整声明列表作为第二份真源；
4. 跨模块类型/结构布局通过 provider 的 `(type-id, type/definition)` / `(type-id, struct/layout)` 查询；跨模块常量函数信息通过 provider 的 `(function, function/constness)` 查询；
5. 需要给后端一个程序级 core 视图时，由 driver 产生 `(program, program/core-index)`（或等价程序实体 facet）：有序拼接各模块的 `function-id`/`global-id`，指向同一个 provider 模块的 core facet，不拷贝函数体；
6. 入口信息从入口模块的 `(module, module/entry)` 查询；入口函数/`#%image-init` 记录在 core 索引中。

这样旧 `analyze-rt-program` 的“顺序 + 多模块声明表 + 合并 core + entry”能力仍完整保留，但消费者只取需要的 facet。

## 9. 下一层需要什么

Backend 需要：

1. `(module, module/core)`：函数/全局集合、入口、image-init；
2. `(function, function/core)`：完整 core 函数；
3. `(global, global/core)`：全局类型/初始化；
4. 类型/layout/core 类型信息（供 frame/ABI/emit）；
5. 导出声明（供 world exports 生成）。

Backend 不需要 rt 语法树、AST、声明源语法或宏信息；调试/打印时可通过 deps 反查。

## 10. 诊断与可打印

诊断：

- declare/parse/check/optimize/storage/lower 都产生 `diagnostic`；
- 每条诊断带 `srcloc`（源位置）和 `kind`/`code`/`owner`；
- 类型歧义、重复绑定、literal 越界、storage 分类失败等是数据，不中途抛宿主异常。

打印视图：

- `symbol/declaration`：身份 hname/symbol-id + 类型/标签 + srcloc；
- `(type-id, type/definition)` / `(type-id, struct/layout)`：类型结构 + size/align/fields；
- `function/raw-ast` / `typed-ast` / `optimized-ast`：按 ast-id/字段打印，显示节点类型、引用 ID、srcloc；
- `function/storage`：vreg/slot/param/sret 表；
- `function/core`：按 block 打印指令和 operands，label/ID 使用规范身份。

## 11. 不变量

| ID | 不变量 |
|---|---|
| RL1 | 声明/引用/字段身份使用卫生解析后的 ID；spelling 仅显示 |
| RL2 | AST、place、asm 节点保留 srcloc；合成节点带 origin |
| RL3 | raw/typed/optimized 是同一 function-id 的不同 facet，不共用一个无阶段标记的容器 |
| RL4 | StoragePlan 按函数实体保存，vreg/slot/param 使用 dense ID + resolved ref |
| RL5 | 类型投影是单向显式步骤；core/backend 不重新解释语言类型名 |
| RL6 | Lower 输出 core 记录，不在 core 中携带 rt 语法/类型系统特有对象 |
| RL7 | 所有集合输出按源码/ID 顺序确定，诊断独立存储 |
