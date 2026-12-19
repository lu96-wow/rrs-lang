# rt reader 设计说明（整理稿）

> 状态：两个独立后端 reader 已落地：`compiler/lang/rt/reader/` 与
> `compiler/lang/scheme/reader/`；`compiler/frontend/reader.rkt` 仅是前端
> reader 选择器（按 module header 选择对应后端 reader）。不存在共享 reader
> 核心或语言策略参数。统一前端图见 `frontend-program.md`。
> 表面语法唯一真源仍是 `rt-syntax.md`，literal 细节见 `rt-syntax-and-literals.md`；
> 本文把 reader 的职责、数据契约、模块/路径/默认语法模块处理和已知边界集中说明。
> 代码入口：`read-program-string` / `read-program-syntax` / `read-module-file` /
> `read-program-file`。

## 1. 在编译流中的位置

```text
源文件 / 源字符串
  -> rt reader / loader
       表面 datum -> core s-exp syntax（#%utf8 / #%string / #%bytes / #%vector）
       缩写 rt 自动包 module
       require/provide 路径解析为绝对 s-exp 路径
       加载依赖文件、注入默认语法模块、标记入口模块
  -> macro frontend: expand-program
       macro-program { syntax, module-graph, macro-graph, phase-store }
  -> rt 前端 flow: declare -> parse -> check -> optimize -> storage -> lower
  -> core 后端 flow: verify -> ... -> materialize -> frame -> emit
  -> image（boot + data + relax / layout / encode）
```

当前顶层入口在 `compiler/driver.rkt`：

- `compile-rt-file`：`read-program-file` → `expand-program` →
  `analyze-rt-module` → `run-backend-module-flow` → `make-image`；
- `compile-rt-source`：`read-program-string` → 同上；
- reader / macro 阶段尚未并入 `flow` 对象，仍由 driver 顺序调用；
  `flow` 目前只组织 rt 前端与 core 后端。

reader 只负责把文本变成“带 srcloc 的 syntax 模块集合 + 依赖 + 入口模块标识”。
它不决定语言语义、类型、入口函数名，也不做宏展开。

## 2. reader 的职责边界

架构是**两个独立后端 reader + 一个前端 reader 选择器**，不复用参数化核心：

- `compiler/lang/rt/reader.rkt` + `compiler/lang/rt/reader/`：完整的 rt
  reader/loader 实现（独立 tokenizer/datum/syntax/module/loader）；
  language 固定为 `rt`，拒 quote/quasiquote，固定注入
  `lang-lib/rt-default-syntax.rt`，只接受 `(module ... rt ...)` 或 `rt` 缩写，
  拒绝其他 module language；
- `compiler/lang/scheme/reader.rkt` + `compiler/lang/scheme/reader/`：完整的
  scheme reader/loader 实现（独立的一份，不 require rt reader 内部实现）；
  language 固定为 `scheme`，允许 quote/quasiquote，固定注入
  `lang-lib/scheme-default-syntax.scm`，只接受 `(module ... scheme ...)` 或
  `scheme` 缩写，拒绝其他 module language；
- `compiler/frontend/reader.rkt`：前端 reader 选择器。它只扫描顶层 form 边界
  和 module header/首个 `rt`/`scheme` 缩写标签，决定每个 form/file 使用哪个
  后端 reader，然后把整块源码或文件交给对应 reader 完成真正的 datum 解析、
  module 规范化、默认语法注入和依赖加载。它没有 `current-reader-language` /
  `current-reader-allow-quote?` / `current-reader-detect-language?` 这类策略
  参数，也不拥有共享 datum/module/loader 核心。

`compiler/spec/reader/reader.rkt` 仍只作为旧参考模型保留，不是运行时库。
两个后端 reader 输出规范化后的 core s-exp syntax。

设计约定：

- **规范化发生在 reader**：rt 的非统一表面写法不进入核心；后续宏前端和语言前端
  只面对 core s-exp。
- **`#%...` 不是宏**：宏展开器将 `#%...` 视为不透明形式原样保留；由
  `lang/rt/literal.rkt` 和 `parse.rkt` 求值/解析。
- **quote 不是 rt 语法**：rt reader 直接拒绝 `'`、`` ` ``、`,`，不产生
  `#%quote` / `#%quasiquote`。
- **路径规范化集中在 `common/protocol-path.rkt`**：reader 与宏展开边界共用。

## 3. 数据表示与语法构造

syntax 对象（`common/syntax.rkt`）：

```scheme
(stx e scopes srcloc props)
```

reader 产出的字段约定：

- `scopes`：`empty-scope-set`；卫生 scope 由宏展开阶段添加；
- `srcloc`：`(srcloc source start end)`，来自原 surface token；
- `props`：空 alist / hash 规范化为确定性 alist；
- 列表 spine 以宿主空列表 `'()` 终结；`nil` 是普通 symbol datum（见
  `syntax-nil?` / `syntax-end?` / `make-syntax-nil`）；
- 元素保留各自 srcloc；合成形式（如 `#%string`、注入的 `require`）把原
  token/form 的 loc 复用到新头和 spine；
- reader 允许读取带点尾的 datum（`(a . b)`）；是否合法由语言层判断。

`#%...` 形式的来源 loc 规则：

```text
"abc"      -> (#%string ...)   继承字符串 token loc
#\A        -> (#%utf8 A)       继承字符 token loc
#(1 2)     -> (#%vector 1 2)   继承 vector token loc
```

## 4. 词法与 datum 规则

### 4.1 空白、注释与分隔符

- 空白：`char-whitespace?`；
- 行注释：`;` 到换行或 EOF；
- 块注释：`#| ... |#`，支持嵌套；未闭合报 `reader-error`；
- datum 注释：`#; <datum>`，读取并丢弃一个 datum；EOF 前无 datum 报错；
- 括号：`(...)`、`[...]`、`{...}` 等价且要求同类型配对；错配报错；
- `|escaped symbol|`：支持 `\` 转义字符，读到 `|` 结束。

### 4.2 原子

- symbol：大小写敏感，按 `string->symbol`；
- integer：`string->number` 能识别的整数字面量（含 `#x` / `#b` / `#o` 等），
  只接受 exact fixnum；非整数或超出 fixnum 范围在 reader 阶段报错；
- boolean：`#t` / `#true` → `#t`，`#f` / `#false` → `#f`；
- 其他 token 作为 symbol；`#` 本身可作为 symbol `#`。

### 4.3 规范化表

```scheme
"abc"       -> (#%string 97 98 99)   ; UTF-8 编码后的字节，每个 0..255
#\A         -> (#%utf8 A)            ; 保留表面名，不调用 char->integer
#\space     -> (#%utf8 space)
#\x41       -> (#%utf8 x41)
#(1 2)      -> (#%vector 1 2)
#u8(1 2)    -> (#%bytes 1 2)
#vu8(1 2)   -> (#%bytes 1 2)
#x10        -> 16                    ; 整数直接成为 atom
#t / #true  -> #t
#f / #false -> #f
```

约束：

- `#%string` 是 immutable UTF-8 string；`#%bytes` 是数值字节向量/bytevector
  （mutable bytevector），二者是不同 literal 类型，reader 不合并；
- bytes/bytevector 元素必须在 `0..255`，否则 reader 报错；
- 字符串转义支持 `\n \t \r \a \b \v \f \0 \" \\`；未知转义报错；
- 字符 literal 的 payload 只保留 surface spec；命名/码点/合法性解析在
  `literal.rkt` 完成；`#\x41` 的 `x41` 由 literal 层按十六进制解析；
- `#%string` 的每个字节在 `literal.rkt` 再校验 UTF-8 合法性。

### 4.4 quote / quasiquote / unquote

rt reader 对 `'`、`` ` ``、`,`、`,@` 直接报语法错误。rt 没有 quote 语义，
也没有 `#%quote` 编译器求值形式；`()` 只可作为语法中需要的空列表节点，
不是合法运行期表达式（由后续 parser/typecheck 判断）。

## 5. 模块形式、路径与文件加载

### 5.1 核心模块路径表示

核心路径是 Linux 路径分量的 s-exp，不是文件系统字符串：

```scheme
(a b c)       ; 相对分量 a/b/c（仅作分量形式）
(/ a b c)     ; 绝对路径 /a/b/c；文件唯一身份
```

`common/module-path.rkt` 负责路径判定与 `entry-module` 数据；
`common/protocol-path.rkt` 负责文件路径解析：

- `file-path->module-path`：文件路径 → `(/ ...)`；
- `module-path->file-path`：逆变换；
- `module-source-directory`：绝对模块路径的目录，用于解析相对 require；
- `resolve-protocol-form`：在 reader 与宏展开边界规范化 `require` / `provide`
  中的路径字符串或路径样式符号。

路径字符串/路径样式符号只在 reader/loader 与协议边界出现；进入核心后只保留
绝对 s-exp 路径，核心数据中不保留文件系统字符串。

### 5.2 `module` 与 `rt` 缩写

完整形式：

```scheme
(module <path> rt
  form ...)
```

源文件或字符串的第一个 datum 可以是 `rt` 缩写：

```scheme
rt
(define (wow (s64 x)) s64 (return x))
```

reader 自动包成：

```scheme
(module <absolute-file-path> rt
  (require #%rt-default-syntax)
  (define (wow (s64 x)) s64 (return x)))
```

- 文件读取时 `<absolute-file-path>` 由当前文件绝对路径得到；
- 字符串读取可用 `#:module-path` 指定模块路径；未指定时退化为单段符号路径；
- 文件模式下要求恰好一个模块（缩写也算一个模块）；字符串模式下允许多个
  `(module ...)` 顺序出现。

### 5.3 协议形式路径规范化

`normalize-body-form` 递归处理模块顶层（以及 `begin` / `replace` 容器内）的
`require` / `provide`：

- `require`：直接路径以及 `rename-in` / `only-in` / `except-in` /
  `prefix-in` / `for-phase` / `for-syntax` 内的路径都解析；
- `provide`：`all-from-out` / `rename-out` / `prefix-out` / `except-out` /
  `for-phase` / `for-syntax` 内的路径都解析；
- 字符串路径和路径样式符号（含 `/` 或 `.rt` 后缀）相对当前模块的绝对目录
  解析成绝对 s-exp 路径；
- 需要绝对源目录但当前模块路径不是绝对路径时，报
  `"relative path needs an absolute source module path"`；
- 解析后的路径登记到依赖列表（去重、保持首次出现顺序），供文件加载器递归
  读取；
- 宏展开阶段 `module-expand.rkt` 对宏生成的 `require` / `provide` 再次调用
  `resolve-protocol-form`，因此宏生成路径与源码路径走同一套规范化。

### 5.4 默认语法模块注入

默认语法模块是普通的完整 rt 模块文件（默认 `lang-lib/rt-default-syntax.rt`），
不是 reader 内建宏表。它和普通模块走同一套规范化规则，支持两种来源形式：

1. 首词 `rt` 缩写：模块路径自动取该文件的绝对路径；
2. 完整 `(module <path> rt ...)`：模块路径取声明的 `<path>`。

注入流程：

1. reader 配置的是默认模块的**文件路径**列表
   （`default-module-file-paths`，可扩展多个）；
2. 逐个读取文件，用与普通模块相同的 `normalize-program-forms` 规范化（不注入
   默认 require），要求恰好得到一个 rt module；
3. 取得该模块的规范化 module path：
   - 缩写形式 → 绝对文件路径模块标识；
   - 完整模块形式 → 声明的 module path；
4. 对每个普通模块，在 header 后、body 前注入
   `(require <default-module-path> ...)`；
5. 默认模块自身不注入默认 require；如果用户模块声明的 module path 等于某个
   默认模块 path，也不会重复注入/重复加入程序；
6. 多个默认模块解析出相同 module path 时 reader 报错；
7. `read-program-string` / `read-program-syntax` 会把默认模块的 syntax 放在
   用户模块之前一起返回，供 `expand-program` 按图展开。

当前默认模块 `lang-lib/rt-default-syntax.rt` 提供 `cond` / `when` / `unless`
宏；它们走正常宏展开，不进入 rt declare/parse/lower。

### 5.5 依赖加载与入口模块

`read-module-file`：

```scheme
(read-module-file path)
  -> (values module-syntax dependencies entry-module)
```

- `dependencies` 是解析后的**规范化模块路径**列表（含默认语法模块的 module
  path），不再混入默认模块的文件路径标识；
- `entry-module` 是 `(entry-module <module-path>)`，只标记入口**模块**；
- reader 不选择入口函数；入口函数由 rt `declare` 在入口模块的第一个函数声明
  处产生 `(entry-function <key> <label>)`。

`read-program-file`：

- 先加载并规范化默认模块信息，建立“默认 module path → 源文件路径”的映射；
  默认模块在依赖中按规范化 module path 记录，加载时映射回文件；
- 从根文件开始递归读取依赖文件，普通模块依赖经 `module-path->file-path`
  定位文件；
- `seen` 表按绝对文件路径去重，依赖先于依赖者加入结果（postorder），最后返回
  `(values modules entry-module)`；
- 根文件的 `entry-module` 作为整个程序的入口模块标识；
- `expand-program` 还支持 `#:load-module` 回调，用于宏展开后才发现的依赖；
  回调返回单模块 syntax，路径必须与 require 的绝对路径一致。

### 5.6 默认模块与依赖路径的一致性

默认模块不再使用“依赖记录文件路径、源码注入声明路径”的双轨表示：

- 无论默认模块写成 `rt` 缩写还是完整 `(module ... rt ...)`，都只以规范化后的
  module path 出现在依赖列表和注入的 `require` 中；
- 文件加载器内部持有默认模块 `(module-path . file-path)` 映射，只在打开文件
  时使用文件路径；
- 该映射只在 `read-program-file` 顶层加载一次默认模块信息，依赖递归时复用，
  避免每个模块重复读取默认模块文件。

## 6. 设计原则与不变量

1. **reader 是语言边界**：只负责文本 → core s-exp syntax，不解释语言类型、
   不决定 literal 最终值、不选入口函数。
2. **两个后端 reader 独立**：rt reader 与 scheme reader 各自拥有完整
   datum/module/loader 实现，不共享核心、不用可选参数选择语言策略；前端
   selector 只做 header 检测与委托。旧 `spec/reader` 只是参考模型。
3. **单一路径身份**：文件路径进入核心前转换为绝对 s-exp 路径；默认模块也统一
   使用规范化 module path，不在依赖图中混用文件路径标识。
4. **默认语法模块是普通模块**：文件既可用 `rt` 缩写也可用完整 module 形式；
   reader 通过真实 module 解析得到 path，宏能力不硬编码进 reader。
5. **宏前卫生边界**：reader 产出的 syntax scope 为空；`#%...` 对宏展开器 opaque；
   quote 在 reader 阶段拒绝，不伪装成宏或求值形式。
6. **确定性与可打印**：输出为空列表结尾的 s-exp syntax；依赖顺序按首次出现；
   hash/props 规范化顺序；错误带 srcloc。
7. **诊断边界**：reader 错误以 `reader-error`（`exn:fail` 子类，带 `srcloc`）
   抛出；普通 pass 的诊断才以 `(listof diagnostic)` 返回，driver 边界统一转为
   异常/CLI 输出。

## 7. 现状评估与后续改进点

做得好的地方：

- 只有一套 rt reader，词法与规范化规则集中，不再存在默认 reader / rt reader
  行为漂移的问题；
- 默认语法模块既支持 `rt` 缩写也支持完整 module，且统一使用规范化 module
  path，消除了文件路径/声明路径双轨；
- 路径处理集中在 `protocol-path.rkt`，源码与宏生成的 require/provide 共用；
- 文件加载器已能处理相对路径、依赖递归、入口模块标记和 srcloc；
- 所有中间产物可打印、可 golden，便于测试和调试。

需要注意/可改进：

1. **`read-module-file` 仍会单独读取默认模块信息**：`read-program-file` 已做
   一次加载并复用，但直接调用 `read-module-file`（如 `#:load-module` 回调）
   仍会重新读取默认模块文件；后续可传入共享的加载上下文。
2. **依赖环处理**：`read-program-file` 的 `seen` 会把 `'visiting` 当作已见并跳过，
   没有针对运行时 require 环的显式诊断；宏层的 require 环由 `expand-program`
   检测。后续可把文件依赖环作为单独诊断，或明确由模块图阶段负责。
3. **参考文档/旧 spec 漂移**：`compiler/spec/reader/example.rkt` 是旧参考模型，
   rt 的 string/bytes head 已按 `#%string` / `#%bytes` 区分；当前实现路径以
   `compiler/lang/rt/reader/`、`compiler/lang/scheme/reader/`、
   `compiler/frontend/reader.rkt` 与 `design/rt-syntax.md` 为准。
4. **reader 未纳入统一 flow**：目前 driver 顺序调用 reader / expand / flow；
   若后续希望统一依赖声明和短路，可把 reader/loader 暴露为接受文件路径、
   产出 `modules / deps / entry-module` 的 stage，但这不影响当前数据契约。
