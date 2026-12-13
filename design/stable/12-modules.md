# 12 · 模块系统：符号、provide/require、命名空间

> **已确定。** 本文定义 module 的符号表示、导出/导入、命名空间隔离，以及 `layout-bind` 在模块系统中的特殊位置。
> 前端见 `01`，全局槽见 `05`，`rt`/`scheme` 见 `07`/`08`，映像布局见 `11`，宿主待定项见 `T3`。

---

## 1. 目标

模块系统只做四件事，且全部在**编译期**完成：

1. 给每个模块级绑定一个**纯数据、带类型描述**的身份：module symbol。
2. 用 `provide` / `require` 显式导出/导入；没有隐式导出。
3. 把 **value / type / macro** 三个命名空间分开；宏不与编译期类型混在一起。
4. 用 `layout-bind` 把**当前模块**的名字对象钉到 layout 的布局符号上。

运行期没有模块注册表、没有动态加载、没有跨模块查找；`require` 只是编译期别名，链接期按 module symbol 解析（**R2** 不变）。

### 1.1 boot/prelude 与用户 module 的边界

`01 §7` 的 boot-0 / boot-1 / prelude 是**语言初始环境**（initial-env），不是用户 module：

- 每个用户 module 展开前，core form、P1、boot/prelude 宏已经就绪；用户 module 不需要 `require` 它们。
- 它们不参与 module graph、module-symbol、label index、provide/require；§1 的“没有隐式导出”只约束**用户 module**。
- 它们是 **S3** 的 fallback 层：用户 module 自己定义或导入的同名绑定按 scope 子集关系遮蔽 initial-env。
- 例外：`require` / `provide` / `layout-bind` / `bind-rt-entry` 是 module 顶层保留形式，不得被同名宏/定义遮蔽。
- in-language boot-0/boot-1 的加载机制属于实现/`T1`/`T3`，不改变上述边界。

---

## 2. 模块形式与处理顺序

```scheme
(module <path> <lang> <form> ...)
```

`<lang>` ∈ `scheme | rt | asm | layout`。`<form>` 中属于模块协议的形式：

| 形式 | 作用域 | 处理时机 |
|---|---|---|
| `require` | module 顶层 | 展开过程中遇到时安装导入并展开 provider |
| `provide` | module 顶层 | 展开过程中处理；生成导出签名 |
| `layout-bind` | module 顶层 | 展开过程中记录到 link |
| `bind-rt-entry` | module 顶层 | 展开过程中记录；为 boot asm 提供 `rt-entry` 别名 |
| `override` | module 顶层 | 展开过程中包住并处理内层形式；显式替换冲突项 |
| `#%define-values` / `#%define-syntaxes` / `begin-for-syntax` | 模块体 | 同 `01` |
| `struct` / `layout-struct` / `define-var` / `define-fun` | `rt` 模块体 | 生成类型/值符号 |

规则：

- `require` / `provide` / `layout-bind` / `bind-rt-entry` / `override` 可以在展开后的顶层出现，**允许由宏生成**；它们必须出现在 module 顶层（`begin` 可展开到同层），不得嵌套在表达式里。依赖图与导出签名按实际展开结果确定；boot asm 属于固定 runtime 文件列表，不依赖展开结果。
- `bind-rt-entry` 是**编译期标记**，不是运行期代码；可以由宏生成，但全程序恰好一个，重复即错误。
- `provide` / `require` / `layout-bind` / `bind-rt-entry` / `override` 在 module 顶层是保留形式；不得用同名宏/定义遮蔽。
- `layout` module 不允许 `provide` / `require`；它不是运行期模块，不参与依赖图。运行期 module 也不能 `require` layout。
- `asm` module 只导出/导入 label 与 code entry；label 用 label chain 表示，不进入 §4.1 的 value/type/macro 空间（§2.3）。
- 一个程序**恰好一个** layout module；所有 module（含 layout）的 `path` 必须唯一。

### 2.1 依赖图与展开顺序

1. 读取所有 module，建 path → form 表；分离出 layout module。
2. 从源模块展开运行期 module；遇到 `require` 时解析 provider，provider 尚未展开则先展开。未知 path、重复 path、环 ⇒ 编译错误。
3. `require` 可以由宏生成，因此依赖图是**展开过程的一部分**，不是静态 header scan。provider 先于 dependent，同一层按源码顺序。
4. 展开一个 module 时：
   - 先确认 initial-env（core form、P1、boot/prelude）已就绪，再安装它 `require` 进来的 value/type/macro 绑定；`override` 包住的 `require` 允许替换冲突导入；
   - 再展开模块体，建立定义与 module symbol；
   - 再处理 `provide`，生成导出签名；`override` 包住的 `provide` 允许替换冲突导出；
   - 最后记录 `layout-bind` 与 `bind-rt-entry`；`override` 包住的 `layout-bind` / `bind-rt-entry` 允许替换冲突项。
5. layout module 单独展开/elaborate；在 link 时与所有 module 的 `layout-bind` 合并。
6. `runtime/rt/boot.asm` 属于 runtime 固定源文件列表，始终随程序展开；driver 只检查 `bind-rt-entry` 的唯一性。

因为 provider 已展开，dependent 导入的宏在展开期可用，导入的类型在 `rt` 类型检查时可用。

### 2.2 profile 边界

v1 的 `require` 只允许**同 profile**：

- `scheme` module 只能 `require` `scheme` module；
- `rt` module 只能 `require` `rt` module；
- `asm` module 可以 `require` `rt` module 的 code entry，或 `asm` label；它不导入 value/type/macro；
- layout module 不参与 require。

理由：两边的 value type 不同（`value` vs `rt` 的 `τ`），跨 profile 调用需要 closure/primitive 包装，属于原语/跨界设计，不在模块系统 v1 内。将来若要放开，应新增显式的跨 profile 导入形式，不得靠类型文本兼容。

### 2.3 `asm` profile

`asm` 是独立的 module profile：

```scheme
(module rt.boot asm
  (label start)
  (la s7 (layout-label arena))
  (j rt-entry))
```

- `label` 定义本地 code label；label chain = module path + label name。
- `(layout-label <name>)` 引用编译器生成的 boot data 标签；`<name>` 是固定集合
  （`arena` / `arena-end` / `heap` / `heap-end`）。内部 `d.*` label chain 由编译器
  单点定义，asm 源码不直接书写。
- `provide` 导出 label；`require` 可以导入其他 asm 模块的 label，或 rt module 的 code entry。
- asm 不产生 code-desc、layout、data 或 bss；只产生 `text` section。
- asm 指令是扁平直线流；控制转移只允许 `j` 等模块级入口，不进入 BIR。
- `bind-rt-entry` 为 asm 提供程序级别名 `rt-entry`。
- `asm` 的 label 以 label chain 导出/导入，不进入 module-symbol 的 value/type/macro 空间；§5 的 name-spec 不适用于 asm label。

---

## 3. 模块符号与类型

### 3.1 label chain 与 label index

```
label       := symbol
label-chain := (listof label)        ; 从根到叶；binding 非空，type 可为空

;; 规范化/驻留后的 label chain
(struct label-chain (labels id))     ; labels: 上面的列表；id: 驻留 id
```

- **binding label chain**：模块级绑定用 `(path name)`，非空；嵌套 module 将来可扩展为 `(root ... name)`。
- **type label chain**：用户类型用 `(path TypeName)`；内置类型用 `(builtin s64)`；结构类型（array/procedure）用 `()`。空的 type label chain 只表示结构相等类型，不进入 label index。
- `type.labels` / `module-symbol.labels` 保存的是 `label-chain` struct；`labels` 列表用于遍历/序列化，`id` 用于 O(1) 相等与 hash key。`id` 不序列化；读入纯数据时重新驻留。
- label chain 记录**定义 origin**，不记录 import/export 别名；本地名/导出名由 binding table / export signature 映射到 module-symbol。
- `rename-in` / `prefix-in` / `rename-out` / `prefix-out` **只改本地名/导出名**，不改 label chain。因此绑定/类型身份稳定。

#### label index：嵌套 hash / trie

为了按 `(path a b ...)` 快速查类型/绑定，编译期维护一个全局 **label index**：

```racket
(struct label-node
  (children   ; hash: label -> label-node
   bindings   ; hash: space -> module-symbol；可为空 hash
   type))     ; type struct 或 #f；type label chain 的叶子

(struct label-index
  (root       ; 按 label 分层的 trie
   by-id))    ; hash: label-chain-id -> label-node
```

- `label-index` 有两级查询：
  - `root`：按 label 分层的嵌套 hash（trie），支持 `(path a b ...)` 前缀/路径查询；
  - `by-id`：`label-chain-id -> label-node`，完整 chain 的 O(1) 查询（大多数情况走这条）。

- `(path a b ...)` 对应 `root[path][a][b]...`。
- 叶子同时可存 `bindings`（value/type/macro 空间）与 `type`（类型信息）。`type` 字段只表示**该 chain 作为类型名**时的 type；值绑定的类型在 `bindings` 的 module-symbol 里。一个 label chain 可以既是叶子又是前缀，`children` 与叶子数据不互斥。
- 查询 API：
  ```racket
  (label-index-lookup-binding idx chain space) -> module-symbol | #f   ; 走 by-id
  (label-index-lookup-type    idx chain)       -> type | #f            ; 走 by-id
  (label-index-lookup-path    idx labels)      -> label-node | #f      ; 走 root trie
  (label-index-insert-binding! idx chain space sym)
  (label-index-insert-type!    idx chain type)
  ```
- 插入只发生在模块展开期；provider 先写入，dependent 后查询。link 之后可冻结为只读。
- **规范身份仍是 `label-chain`，不是 hash**：hash 只是查询加速器。`type`/`module-symbol` 里不存 hash；`layout` 也不序列化 hash。
- **不得遍历 hash 生成输出**：嵌套 hash 的迭代顺序不确定。`provide`/`require`/link/调试 listing 的顺序一律来自声明顺序、module 拓扑序或显式排序；hash 只做 lookup（**S10/L3**）。
- `label-index` 只索引非空 label chain；结构类型（`labels = ()`）按结构相等，不进 hash。
- `label-index` 可从 module 声明重建；不进入纯数据契约。

### 3.2 type 是结构体

类型不是标签，而是携带完整信息的 struct：

```racket
(struct type
  (labels      ; type label chain；nominal/内置身份
   kind        ; 'scalar | 'ptr | 'value | 'lambda-ptr | 'void | 'never
               ; | 'struct | 'array | 'procedure | 'macro；'ptr 是 typed pointer
               ; bool 是 kind 'scalar + info (scalar bool)；val 是 kind 'value
   size        ; 存储字节数；procedure/macro 可为 #f
   align       ; 对齐；procedure/macro 可为 #f
   gc          ; 'raw | 'value；procedure/macro 可为 #f
   info))      ; kind-specific struct

(struct scalar-info (name))
(struct bnum-info  (width signed?))
(struct struct-info (fields))
(struct field       (name offset type))       ; offset 相对对象/存储起点
(struct array-info  (elem count))
(struct proc-info   (params result))          ; params = (listof type)
(struct macro-info  (phase))
```

- `labels` 是类型身份；`kind` + `info` 是结构/语义信息；`size`/`align`/`gc` 是存储信息。
- 内置类型也是 `type` struct，例如：
  ```scheme
  s64   = (type (builtin s64) 'scalar 8 8 'raw (bnum-info 64 #t))
  value = (type (builtin value) 'value 8 8 'value (value))
  addr  = (type (builtin addr) 'scalar 8 8 'raw (addr))
  (ptr Point) = (type () 'ptr 8 8 'raw (ptr Point)) ; info 指向 pointee
  ```
- 用户 struct：
  ```scheme
  Point = (type (base Point) 'struct 16 8 'raw
                (struct-info ((x 0 s64) (y 8 s64))))
  ```
- `struct`/`array` 的 `gc` 恒为 `raw`（**R4**：聚合内不得有 GC 指针）；`val`/`value` 为 `value`；`addr`/`(ptr τ)`/标量为 `raw`。
- `procedure` 的 `params`/`result` 是 type；`scheme` 的动态函数用 `params = 'dynamic`、`result = value`。

**类型相等**：

| kind | 相等判定 |
|---|---|
| bnum（`kind = 'scalar`） | `width` 与 `signed?` 相等（`labels` 同源） |
| 其他 scalar / addr / val / value / bool / void / never | `labels` 相等 |
| typed ptr | pointee type 相等（`(ptr S)` ≠ `(ptr T)`） |
| struct | `labels` 相等（nominal）；`info` 布局必须与定义一致 |
| array | `elem` 与 `count` 相等（结构相等） |
| lambda-ptr | 目标函数身份 + `params` / `result` 相等 |
| procedure | `params` / `result` 相等（`rt`）；`scheme` 动态签名统一 |
| macro | `phase` 相等 |

**纯数据形式**（用于 `layout`、调试 listing、测试）：

```scheme
type-datum := (type <labels> <kind> <size> <align> <gc> <info-datum>)
info-datum := (scalar <name>)
            | (bnum <width> <signed?>)
            | (addr)
            | (value)
            | (void)
            | (never)
            | (struct (<field-datum> ...))
            | (array <type-datum> <count>)
            | (ptr <type-datum>)
            | (lambda-ptr <label-chain>)
            | (procedure (<type-datum> ...) <result-datum>)
            | (procedure dynamic <result-datum>)   ; scheme 动态签名
            | (macro <phase>)
field-datum := (<name> <offset> <type-datum>)
```

`module-symbol` 的序列化形式：

```scheme
(module-symbol <labels> <space> <kind> <type-datum>)
```

### 3.3 module symbol 是结构体

module symbol 把 **binding label chain** 和 **type struct** 嵌在一起：

```racket
(struct module-symbol
  (labels      ; binding label chain，例如 (base answer)
   space       ; 'value | 'type | 'macro
   kind        ; 'variable | 'procedure | 'type | 'macro
   type))      ; type struct；存储类型或声明类型
```

- `<module>.answer` 是 `(module-symbol (base answer) value variable <s64-type>)`。
- `scheme` 变量：`kind = variable`，`type = value`。
- `scheme` lambda：`kind = procedure`，`type = value`（全局槽里是 closure；code 入口由 kind 标识）。
- `rt` 变量：`kind = variable`，`type = τ`。
- `rt` `define-fun`：`kind = procedure`，`type = procedure` struct（含 params/result）。
- 类型名 `Point`：`kind = type`，`type = Point-type`；`Point-type.labels = (base Point)`。
- 宏 `m`：`kind = macro`，`type = macro-type`。
- `module-symbol-name` = `labels`；`module-symbol-space` = `space`；`module-symbol-kind` = `kind`；`module-symbol-type` = `type`。
- `space` 是命名空间（provide/require 选择用）；`kind` 是绑定形态（layout-bind/global-desc 用）。一致性：`value` 空间只允许 `variable`/`procedure`，`type` 空间只允许 `type`，`macro` 空间只允许 `macro`。
- `module-symbol->datum` / `datum->module-symbol` 用于纯数据序列化（`11 §4.4`）。

**全局槽 / BIR / 链接器**：

- `global-desc` 的键是 `module-symbol`；`size`/`align`/`kind` 从 `type` 读取。
- BIR 的 `global-sym` 是 `module-symbol`；模块级函数的 `code-sym` 是 `module-symbol`；嵌套 lambda 的 code symbol 仍由编译器生成。
- 链接器按 **binding label chain** 建表，并校验同名 label chain 的 `type` 一致。

### 3.4 type 与 module symbol 的产生

| 定义形态 | profile | module-symbol |
|---|---|---|
| `(define x e)`，`e` 不是 `lambda` | `scheme` | `(module-symbol (path x) value variable <value-type>)` |
| `(define (f ...) ...)` / `(define f (lambda ...))` | `scheme` | `(module-symbol (path f) value procedure <value-type>)` |
| `define-syntax` | 任一 | `(module-symbol (path m) macro macro <macro-type>)` |
| `(define (τ x) ...)` / `define-var (τ x)` | `rt` | `(module-symbol (path x) value variable <τ>)` |
| `(define (f ...) τ ...)` / `define-fun f (...) τ` | `rt` | `(module-symbol (path f) value procedure <procedure-type>)` |
| `struct S` / `layout-struct S` | `rt` | `(module-symbol (path S) type type <struct-type>)` |

- `scheme` 的 procedure 绑定是 `kind = procedure`、`type = value`；`layout-bind` 只钉这个 lambda 的 code 入口。定义形态不是 lambda 时 `kind = variable`，只能钉存储。
- `rt` 的 type 必须与类型检查结果一致；不一致是内部错误。
- 同一个名字不能同时有 value/procedure（同一 value 空间）；也不能有两条 type 或两条 macro。

---

## 4. 命名空间与阶段

### 4.1 三个空间

| 空间 | 阶段 | 内容 | type |
|---|---|---|---|
| `value` | 0 | 变量、函数/过程 | `type.kind`：scalar/ptr/value/lambda-ptr/struct/array/procedure |
| `type` | 0 | 用户类型名（struct 等） | `(type type-decl)` |
| `macro` | 1 | transformer | `(macro 1)` |

- 同一 `<name>` 可以同时有 value 和 macro，或 type 和 macro；value 与 procedure 互斥（同一空间只能一个绑定）。
- `resolve` 增加 `space` 参数：`resolve(id, phase, space)`。
- 展开器在 head 位置先查 `macro` 空间，再查 `value` 空间；值位置查 `value`；类型位置（`(τ name)`、`S`、`(array τ n)`）查 `type`。
- 宏和编译期类型**不共享绑定表**：一个名字可以是宏也可以是类型，互不遮蔽；`provide`/`require` 也必须能分别选择。

### 4.2 命名空间选择器

```
name-spec := <id>              ; 该名字存在的所有空间
           | (value <id>)      ; value 空间；变量或函数
           | (type <id>)       ; type 空间
           | (macro <id>)      ; macro 空间
```

- 裸 `<id>` 在 `provide`/`require` 中表示“该名字存在的所有空间”；导入时按空间分别建立绑定。
- `(value id)` 覆盖 value 空间中的变量与 procedure；同一个名字不会同时有两者。
- 选择器只影响导入/导出，不改变 module symbol 的 `labels` / `type`。

---

## 5. provide / require

### 5.1 语法

```scheme
(provide <provide-spec> ...)
(require <require-spec> ...)
```

**name-spec**：见 §4.2。

**provide-spec**：

```
provide-spec :=
    <name-spec>
  | (rename-out <rename-pair> ...)
  | (prefix-out <prefix> <provide-spec> ...)
  | (except-out <provide-spec> <name-spec> ...)
  | (all-defined-out)
  | (all-from-out <module-path> ...)

rename-pair := [<name-spec> <new-id>]
```

**require-spec**：

```
require-spec :=
    <module-path>
  | (rename-in <module-path> <rename-pair> ...)
  | (prefix-in <prefix> <require-spec>)
  | (only-in <module-path> <name-spec> ...)
  | (except-in <module-path> <name-spec> ...)
```

`<module-path>` 是模块符号中的 path，不是文件路径。`<prefix>` 是符号；改名/加前缀按符号文本拼接，module symbol 本身不变。

`asm` module 的 `provide`/`require` 直接使用 label 名，不使用上面的 name-spec 空间选择器（§2.3）。

### 5.2 provide 语义

- `id`：导出当前 module 中该名字存在的所有空间。
- `(value id)` / `(type id)` / `(macro id)`：只导出指定空间。
- `rename-out [old new]`：导出名字改成 `new`；module symbol 不变。
- `prefix-out p spec`：`spec` 导出的每个名字前加 `p`。
- `except-out spec name ...`：从 `spec` 的导出集合中删除。
- `all-defined-out`：导出当前 module **自己定义**的所有绑定（不含 import），所有空间。
- `all-from-out path`：导出从 `path` 导入的绑定（re-export），所有空间。
- 同一导出名在同一空间指向不同 module symbol ⇒ 错误；指向同一符号重复导出可合并。
- 未定义/未导入的名字被 provide ⇒ 错误。

### 5.3 require 语义

- `<module-path>`：导入该 module 的全部导出。
- `rename-in path [old new] ...`：导入全部导出，列出的 old 改名为 new；未列出的保持原名。
- `prefix-in p spec`：`spec` 导入的每个名字前加 `p`。
- `only-in path name ...`：只导入列出的名字（按 name-spec 的空间）。
- `except-in path name ...`：导入全部，去掉列出的名字。
- 导入绑定是**别名**：payload 是原始 `module-symbol`；不产生新全局槽、不复制 code。
- 同一本地名 + 同一空间来自不同 module symbol ⇒ 歧义错误；不同空间可同名。
- 导入名与本地定义同名同空间 ⇒ 重复定义错误；用 `rename-in` / `prefix-in` 避免。
- `rename-in` / `only-in` / `except-in` 中未匹配到导出的 name-spec ⇒ 错误（尽早发现拼写错误）。
- 导入的绑定不能再被 `layout-bind` 当作“当前模块的名字对象”（§6）。

### 5.4 导出签名与纯数据

`provide` 处理完后，module 产生导出签名：

```scheme
(module-signature <path>
  (export <exported-name> <space> <module-symbol>)
  ...)
```

- 导出签名在编译器内使用 `module-symbol` struct；跨阶段/测试/文件输出时用 `module-symbol->datum` 序列化。
- 顺序：provide spec 的源码顺序；用于确定性诊断。
- `provide`/`require` 不产生运行期代码，不进入 BIR；只影响编译期绑定与链接符号解析。
- `asm` 的 label 导出单独保存在 module interface 的 label-exports 中，不进入上面的 `module-signature`（§2.3）。

### 5.5 示例

```scheme
(module base rt
  (define-var (s64 answer) 42)
  (define-fun add ((s64 x) (s64 y)) s64 (+ x y))
  (struct Point ((x s64) (y s64)))
  (provide (value answer) (value add) (type Point)))

(module app rt
  (require (prefix-in b: (only-in base (value answer) (value add))))
  (define-var (s64 x) (b:add b:answer 1))
  (provide (value x)))
```

- `b:answer` 的 key 仍是 `(module-symbol (base answer) value variable <s64-type>)`。
- `app` 的 `x` 是 `(module-symbol (app x) value variable <s64-type>)`，不是 `b:x`。
- `base` 的 `Point` 类型由 `(module-symbol (base Point) type type <Point-type>)` 标识；`<Point-type>.labels = (base Point)`，不是文本 `Point`。

### 5.6 显式覆盖（override）

```scheme
(override <binding-form>)
```

`<binding-form>` 是一个模块协议或定义形式：

```
override-form := (#%define-values ...)
               | (#%define-syntaxes ...)
               | (require ...)
               | (provide ...)
               | (layout-bind ...)
               | (bind-rt-entry ...)
```

规则：

- `override` 必须出现在 module 顶层；可以由宏生成，但不得嵌套在表达式里。
- 语义：处理 `<binding-form>` 时，如果它要安装的绑定/导入/导出/layout-binding 与已有项在**同一 phase、同一 space、同一本地名、同一 scope set** 上冲突，则替换旧项；否则等价于直接写 `<binding-form>`。
- 没有 `override` 的冲突仍然是错误（**MO6**）；不得静默 last-wins。
- `override` 只影响被包住的形式提到的名字；不能覆盖未提到的名字。
- `override` 不改变词法遮蔽：内层 `lambda` / `let` 的同名绑定仍按 **S3** 遮蔽外层；这不是名字冲突，不需要 `override`。
- 不同 space 的同名绑定不是冲突：`value` 与 `macro`/`type` 可同名共存，不需要 `override`。
- `override` 不跨越 module/profile/phase 边界：只能覆盖当前 module 当前处理阶段的项。
- 对 `require` / `provide` / `layout-bind` / `bind-rt-entry`，override 的冲突判定沿用各自的现有契约；例如 `layout-bind` 的一对一约束、`bind-rt-entry` 的全程序唯一约束在 override 后仍然成立。
- 糖（prelude）：
  - `(define/override id rhs ...)` ≡ `(override (#%define-values (id) rhs ...))`
  - `(define/override (f args) body ...)` 同上（函数头形式）
  - `(define-syntax/override name transformer)` ≡ `(override (#%define-syntaxes (name) transformer))`
  - `require/override` / `provide/override` 可后续作为糖；v1 先要求字面 `(override (require ...))`。
- 错误信息必须提示“use override to replace it”。

`override` 是模块协议形式，不是表达式 core form；`scheme` 的 13 个 core form 不变（**S9**）。

---

## 6. layout-bind：特殊的模块协议形式

```scheme
(layout-bind <id> <layout-symbol>)
```

`layout-bind` 不是 `provide`/`require`，也不是普通表达式；它只做一件事：

> 把**当前模块**的 value/procedure 名字对象绑定到 layout 的布局符号。

规则：

- `<id>` 必须在当前 module 中解析到**当前模块自己定义**的 value 或 procedure 绑定；import 的别名、local 变量、type、macro 都不是合法目标。若同名还有 type/macro，`layout-bind` 只针对 value/procedure；若只有 type/macro，报错。
- `<layout-symbol>` 是字面布局符号，不参与 scope 解析；必须是 layout 中显式 `symbol`，不能是 region/placement 自动符号。
- 记录形式：

```scheme
(layout-binding <module-symbol> <layout-symbol>)
```

- `module-symbol.kind = procedure` ⇒ 钉 code 入口；`kind = variable` ⇒ 钉存储地址。
- `kind` / `flags` / `size` / `align` 由 module-symbol 的 `type` 与布局符号检查：
  - `kind = procedure` → 布局符号 `kind code`，要求 `x`；
  - `kind = variable` → 布局符号 `kind data`/`bss`/`mmio`，可写目标要求 `w`；
  - `mmio` 只允许无 init、无 `val` 的 `rt` raw 变量；`scheme` 值不能钉到 `mmio`。
- 一个 `module-symbol` 至多一个 `layout-binding`；一个布局符号至多被一个 `module-symbol` 绑定。
- 被钉住的定义不计入 module 的普通 `text`/`data`/`bss` section；procedure 的 closure/global 槽仍按普通规则生成，value 的 `global-desc` 指向布局地址。
- `layout-bind` 不导出、不导入、不改变 `provide` 签名；它只写进 layout 的 link 输入。

`layout-bind` 是模块协议形式（不是 `scheme` 表达式 core form），由模块展开器在定义建立后处理；不产生运行期代码。

### 6.1 `bind-rt-entry`

```scheme
(bind-rt-entry <id>)
```

- 全程序恰好一个；只允许出现在运行期 module 顶层。
- 是**编译期标记**，不是运行期代码；可以由宏生成（可被 `begin`/`override` 展开到顶层），重复即错误。`runtime/rt/boot.asm` 已在 runtime 固定文件列表中，本标记只提供 `rt-entry` 别名。
- `<id>` 必须是当前 module 自己定义的零参数 `define-fun`。
- 为 boot asm 提供程序级别名 `rt-entry`；入口地址由 `09 §2` 的 boot 路径使用。
- 不参与 `provide`/`require`；不产生运行期代码。
- `override` 可以替换已有的 `bind-rt-entry`，但仍须满足全程序唯一。

---

## 7. 展开与链接流程

```
read runtime source files (fixed list) + user modules
  -> expand runtime modules (source order; provider on demand)
       on require: install imports and expand provider first
       process provide -> module-signature
       process layout-bind -> layout-binding
       process bind-rt-entry -> rt-entry alias
  -> layout elaborate (separate)
  -> parse / typecheck each module (module symbols as keys)
  -> section size analysis
  -> layout link (layout-plan + sizes + layout-bindings)
  -> static / slot classify / lower / BIR / emit
```

- `require` 只影响编译期绑定；`provide` 只生成导出签名；两者在 parse 之前已完全消费。
- `module-symbol` 是 parse/typecheck/BIR 的 key；binding label chain 是链接器符号表键。
- 类型检查使用 module-symbol 的 `type` struct；跨模块类型不做文本匹配。
- `layout-bind` 在 link 时与 layout 的显式 `symbol` 对齐；详见 `11 §3.7`。

---

## 8. 初始化顺序

- 启动路径由 `09 §2` 定义：`rt.boot.start` 设置固定寄存器后跳到 `bind-rt-entry`。
- 模块级 `define-var` 的字面量/`lambda-ptr` 初值直接进入该 module 的 `data` section。
- 非字面量模块初值、模块 `__init` 的拓扑序、`rt.exit` 属于未定项（`T1 §3`、`T3 §3`）。
- `provide`/`require`/`layout-bind`/`bind-rt-entry` 没有运行期初始化。
- `layout-bind` 到 `mmio` 的变量视为外部初始化；其余变量按普通全局变量规则初始化。

---

## 9. 不变量

| ID | 不变量 |
|---|---|
| **MO1** | module symbol 是 struct `(module-symbol labels space kind type)`；`labels` 是 binding label chain（`(path name)`），`kind` 区分 variable/procedure/type/macro，`type` 是 type struct；space/kind 必须一致；可序列化为纯数据；label chain 全局唯一；module path 唯一 |
| **MO2** | type 是 struct `(type labels kind size align gc info)`，携带 nominal label chain、结构、尺寸、对齐、GC 类别；不是裸标签；跨模块引用使用原 type struct |
| **MO3** | `value` / `type` / `macro` 三个命名空间分开；同名可跨空间共存；`resolve` 必须带 space；宏在 phase 1，类型在 phase 0 |
| **MO4** | **用户 module** 没有隐式导出；只有 `provide` 的名字可被 `require`；import 是原始 module symbol 的别名；rename/prefix 只改名字，不改身份。boot-0/boot-1/prelude 属于 initial-env，不参与 provide/require（`01 §7`、`12 §1.1`） |
| **MO5** | 依赖图无环；provider 先于 dependent 展开与初始化；同层按源码顺序，结果确定 |
| **MO6** | 同一本地名 + 同一 space 导入自不同 module symbol，或导入与本地定义同名同 space ⇒ 错误；不同 space 可同名；导出名在同一 space 冲突 ⇒ 错误。冲突只能由 `override` 显式替换，不得静默 last-wins |
| **MO7** | `layout-bind` 只接受当前 module 自己定义的 value/procedure；目标必须是显式布局符号；一对一；kind/flags/size/align 必须匹配；不参与 provide/require |
| **MO8** | `provide`/`require`/`layout-bind`/type/macro 绑定都是编译期擦除；不生成运行期模块表、动态加载或重定位 |
| **MO9** | v1 的 `require` 只允许同 profile；`asm` 例外：可导入 rt code entry 或 asm label；layout 不参与 require；跨 profile 调用需要显式包装，不得靠类型文本兼容 |
| **MO10** | `label-index` 是嵌套 hash/trie，仅用于查询；规范身份是 `label-chain`；不得遍历 hash 生成输出；hash 不进入 `type`/`module-symbol`/`layout`，可从声明重建 |
| **MO11** | 显式覆盖：只有 `(override <binding-form>)` 可以替换同 phase/space/local name/scope set 的冲突项；不得隐式 last-wins；override 不影响 S3 的词法遮蔽与跨 space 共存 |

---

## 10. 错误

| 错误 | 时机 |
|---|---|
| module path 重复 / 未知 require path / 依赖环 | 展开 |
| module 协议形式不在顶层 / layout module 使用 provide/require | 模块展开 |
| provide 未定义名字 / 导出名冲突 / rename/only/except 未匹配 | provide |
| require 导入名冲突 / 同一空间歧义 / 未匹配 rename/only/except | require |
| 冲突项未用 `override` / `override` 目标非法或跨越 phase/space/module | 模块展开 |
| module symbol 的 label chain/type 与链接表不一致 | link |
| `layout-bind` 目标是 import/local/type/macro/未定义 | 模块展开后 |
| `layout-bind` 目标不是显式布局符号 / 重复绑定 / kind/flags/size/align 不匹配 | link |
| `bind-rt-entry` 目标不是当前 module 的零参数 `define-fun` / 全程序多于一个 | 模块展开 |
| 缺少 layout module | 启动检查（**L1**） |

---

## 11. 与 `T3` 的关系

本文确定了模块符号、provide/require、跨模块值/类型/宏解析（原 `T3 §1`，已移入本文）：

- 不再需要“符号即依赖、链接期按文本解析”的隐式规则；
- 跨模块引用由 `require` 显式建立，链接按 module-symbol/binding label chain 解析；
- 仍然没有动态模块加载、文件系统路径或运行期模块注册表。

仍待定：

- syscall 接口、启动顺序、特权核（`T3 §2`–`§4`）；
- `define-struct` 的具体导出糖（`struct-out`）与 T1 的语言细节；
- 具体链接器符号表格式、调试 listing 的 s-expression 形式（实现自由度，遵守 `11 §4.4` 纯数据）。

---

## 12. 拒绝的方向

| 方向 | 理由 |
|---|---|
| 用裸符号或 `(path . name)` 作为模块符号 | 丢失类型/种类信息；不同空间无法区分；同名跨模块易错 |
| 用标签/字符串表示类型 | 不能携带 size/align/gc/字段/签名；跨模块类型无法正确比较与布局 |
| 隐式导出 / 默认 all-defined-out | 导出集合不可审计；依赖图不稳定 |
| 运行期 module registry / 动态 require | 违反 **R2**；引入加载顺序与重定位 |
| 宏与类型共用命名空间 | 宏展开与类型检查互相遮蔽；provide/require 无法分别选择 |
| `layout-bind` 做成 provide/require | 它是链接指令，不是导出；导出会把“当前模块名字对象”错误地传播到别的模块 |
| 跨模块按文本类型名匹配 | 两个模块的 `Point` 会碰撞；必须用 type label chain + type struct |
| 导入时复制新的模块符号 | 会产生重复全局槽、重复 code、链接歧义；必须别名原符号 |
| 让 rename/prefix 改 label chain | 会改变类型/绑定身份，导致同一个类型在导入后不相等；只改名字 |
