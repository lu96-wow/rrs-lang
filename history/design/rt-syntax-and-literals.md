# rt reader、`#%...` literal 与 `cond` 细节

> 状态：reader、`#%...` 求值、literal 类型与默认语法模块（`lang-lib/rt-default-syntax.rt`）已实现；
> 表面语法真源是 `rt-syntax.md`，前端数据形状是 `rt-frontend.md`。
> 本文只记录这一层的细节和设计理由。
> `cond` 宏本身不做常量判断；常量 test 的分支消除由 typecheck 后的
> `optimize.rkt`（纯原语折叠 + let 常量传播）与 `lower`（常量 `if` 变成
> 无条件 `jump`，不可达块裁剪）通用实现。

---

## 1. 分层与职责

```text
text
  -> rt reader          surface token -> core s-exp + (#%... 形式)
  -> macro frontend     只展开真正的宏（rt 目前只有 cond）；#%... opaque
  -> literal evaluator  #%utf8 / #%string / #%bytes -> atom；#%vector -> 表达式
  -> rt parse           atom + 语言形式 -> raw AST
  -> rt check           raw AST -> typed AST（literal 类型收口、范围检查）
  -> rt optimize        折叠纯常量原语；常量 if test 变成 literal bool
  -> rt storage/lower   storage-plan -> core IR（常量 if 变成 jump + 死块裁剪）
```

各层负责：

| 层 | 负责 | 不负责 |
|---|---|---|
| rt reader | surface → core s-exp；消除 `"..."` / `#\...` / `#x...` / `#(...)` 等写法；按文件路径读取默认语法模块并注入 `(require <module-path>)` | 语言类型、literal 最终表示 |
| generic macro frontend | 展开真正的宏（`cond`）；`#%...` 原样保留 | 认识 `#%utf8`/`#%bytes`/`#%vector` |
| literal evaluator / parse | 求值 `#%...` 成 printable atom / vector-literal | 宏展开、类型推断 |
| rt check | 给 literal 定类型、收口整数 ivar、范围检查 | rodata 分配、代码生成 |
| rt optimize | 折叠纯常量原语、传播不可变 let 常量 | 运行时求值、副作用 |
| rt lower | 决定立即数/常量 global/聚合构造；常量 if 变 jump | 宏展开、类型推断 |

关键规则：

- **核心是 s-exp 求值模型。** reader 不保留不统一的 surface 写法；
- **`#%...` 是编译器求值形式，不是宏。** expander 不解释它们，原样保留；
- **`#%` 是保留前缀。** binder/declare 必须拒绝用户把 `#%...` 绑定为普通变量；
- **求值不引入隐式转换。** 不做 char → integer、string → array 等转换；
- **quote 不是 rt 语法。** 不定义 `#%quote`/`#%quasiquote` 求值头。

---

## 2. reader 输出

### 2.0 文件入口、模块路径与依赖

独立 `.rt` 文件的第一个 datum 可以是语言标签 `rt`：

```scheme
rt
(define (wow (s64 x)) s64
  (return x))
```

reader 自动包成：

```scheme
(module <absolute-file-path> rt
  (require #%rt-default-syntax)
  (define (wow (s64 x)) s64
    (return x)))
```

- 核心模块路径是 Linux 绝对路径的 s-exp 分量，不是文件系统字符串：
  - 相对写法 `a/b/c` -> `(a b c)`；
  - Linux 绝对路径 `/a/b/c` -> `(/ a b c)`。
  绝对路径本身就是文件唯一身份，不需要另设 base-address 配置。
- 路径字符串的解析、相对路径解析和文件访问只隔离在 reader/loader 与
  `common/protocol-path.rkt`；require 进入核心前已经变成唯一的绝对 s-exp 路径标识。
- 相对 require 的解析目录来自当前模块自己的绝对模块路径；不额外传 base 参数。
- 文件模式下的 `require` 识别字符串路径和路径样式的符号（如
  `"../path/file.rt"` / `../path/file.rt`），相对当前文件目录解析；
  `rename-in` / `only-in` / `except-in` / `prefix-in` / `for-phase` /
  `for-syntax` 内的路径同样展开。
- 宏生成的 `require` / `provide` 也走同一套路径规范化：模块展开处理协议形式时，
  从当前模块绝对路径取出源目录，把路径字符串解析成绝对 s-exp 路径后再交给
  module-spec / module-graph；`provide` 的 `all-from-out` 路径同样处理。
- `read-module-file` 返回 `(values module-syntax dependencies entry-module)`：
  dependencies 是解析后的绝对模块路径列表，entry-module 是 `(entry-module <module-path>)`；
  `read-program-file` 递归读取依赖文件并返回 `(values modules entry-module)`；
  modules 可直接送入 `expand-program`。
- 入口函数不由 reader 决定：rt 语言核心在入口模块的第一个函数声明处产生
  `(entry-function <key> <label>)`；lower 只使用该入口函数信息生成入口调用。
- `expand-program` 可传 `#:load-module` 回调，在遇到尚未加载的 require 路径时
  按绝对 s-exp 路径读取模块文件；宏展开后才出现的依赖也走这个回调。 

### 2.1 规范化表

```scheme
"abc"      -> (#%string 97 98 99)
#\A        -> (#%utf8 A)
#\space    -> (#%utf8 space)
#\x41      -> (#%utf8 x41)
#(1 2)     -> (#%vector 1 2)
#u8(1 2)   -> (#%bytes 1 2)
#vu8(1 2)  -> (#%bytes 1 2)
#x10       -> 16
#t / #true -> #t
#f / #false -> #f
```

不进入核心的 surface 写法：

```scheme
"abc"    -> (#%string ...)
#\A      -> (#%utf8 A)
#(1 2)   -> (#%vector 1 2)
#u8(1 2) -> (#%bytes 1 2)
#x10     -> 16             ; 十六进制整数直接变成 integer atom
```

说明：

- reader 不把 `#%string` 合并成 `#%bytes`：**immutable string 与 mutable bytes
  在核心层必须可区分**；
- `#\...` 保留表面名，reader 不调用 `char->integer`；名字是否合法由 literal
  层决定；
- `'x`、`'()`、`` `x ``、`,x` 在 reader 处直接作为 rt 语法错误拒绝，
  不会产生 `(#%quote ...)`；
- 括号 `(...)` / `[...]` / `{...}` 等价配对；支持行注释 `;`、可嵌套块注释
  `#|...|#`、datum 注释 `#;`、`|escaped symbol|`；
- 读入的普通 module 自动注入 `(require <default-module-path> ...)`。默认语法模块的**文件路径**配置在 reader（默认 `lang-lib/rt-default-syntax.rt`）；reader 读取完整 module form，解析其声明的 module path（默认 `#%rt-default-syntax`），再把该 path 注入普通模块。支持多个默认模块，默认模块自身不注入 require。
- 路径核心表示与文件加载见 §2.0；核心数据中不保留 require/provide 路径字符串。
- 路径规范化 helper 在 `common/protocol-path.rkt`，由 rt reader 和宏模块展开共用。

### 2.2 srcloc

`#%...` 形式的 srcloc 来自原 surface token：

- `#\A` 的 `(#%utf8 A)` 继承 `#\A` 的 loc；
- `#\wow` 的 `(#%utf8 wow)` 继承 `#\wow` 的 loc；
- `"abc"` 的 `(#%string ...)` 继承字符串 token 的 loc；
- namespace 保留头和新 list spine 都由 reader 生成，loc 不丢。

---

## 3. `#%...` 形式的求值

### 3.1 形状与结果

```scheme
(#%utf8 spec)     ; -> (char n)
(#%string b ...)  ; -> (string b ...)  ; 每个 b 是 0..255，且必须合法 UTF-8
(#%bytes b ...)   ; -> (bytes b ...)   ; 每个 b 是 0..255
(#%vector e ...)  ; -> vector-literal；元素是表达式，parse 保留 AST
```

- 这些形式由 `lang/rt/literal.rkt` 与 `parse.rkt` 求值/解析；
- 结果都是 printable s-exp，不使用 Racket char/string/bytes 对象跨阶段；
- `#%vector` 的元素是表达式，不是静态 datum；类型检查统一元素类型并得到
  `(vector τ n)`。

### 3.2 char 的 spec

`(#%utf8 spec)` 的 `spec` 解释：

- 整数：合法 Unicode scalar（`0..0x10FFFF`，排除 surrogate `D800..DFFF`）；
- 命名：`space newline tab return nul null altmode backspace delete escape
  alarm vtab page`；
- `x` + 十六进制：按码点解析（如 `#\x42`）；
- 单个字符：取该字符本身；
- 其他名字：`unknown character name` diagnostic。

`char` 是独立类型（4 字节 raw），不隐式转整数；显式转换走
`truncate`/`zext`/`bitcast`。

### 3.3 string 与 bytes 必须分开

当前 reader 输出已分开：

```scheme
"abc"      -> (#%string 97 98 99)
#u8(1 2)   -> (#%bytes 1 2)
#\A        -> (#%utf8 A)
#(1 2)     -> (#%vector 1 2)
```

对应类型/内存语义：

- `string`：immutable UTF-8 handle，8 字节 raw 值；
- `bytes`：mutable bytevector handle，8 字节 raw 值；`bytevector` 是表面别名；
- string literal 在求值阶段就验证 UTF-8，非法字节序列在 literal 边界报错；
- literal 的 mutability 由类型/对象 flags 决定，不由求值器猜。

### 3.4 进入前端的 literal 形状

在 raw/typed AST 中：

```scheme
(ast literal src type datum)
;; datum = integer | boolean | (char n) | (string b...) | (bytes b...)
;;       | (layout-ref name kind)

(ast vector-literal src type elem-type expr-list) ; raw elem-type 可为 #f
```

- 整数 literal 先建 fresh integer ivar，由上下文统一；未约束默认 `s64`；
  收口后检查是否能放进目标 bnum 范围；
- `#t/#f` 类型 `bool`；`char`/`string`/`bytes` 类型固定；
- `layout-ref` 由 `(layout-addr/end/size/align name)` 产生，类型 `b64`；
- lower 时：整数/boolean/char 直接 immediate；string/bytes 生成确定性
  const global（`(bytes (b ...))` init）；vector literal 尚未 lower。

---

## 4. 默认语法模块与 `rt-syntax` host module

默认语法模块 `lang-lib/rt-default-syntax.rt` 里的 `cond` 是 phase 语言中的
语法操作过程：`begin-for-syntax` 定义遍历/构造 datum syntax 对象的函数，
`(define-syntax cond (lambda (stx) ...))` 调用它。它只使用宏运行时环境暴露的
datum syntax 操作（`syntax-pair?` / `syntax-car` / `syntax-cdr` /
`syntax->list` / `make-syntax-list` / `make-introduced-id` /
`make-introduced-form` / `generate-temporaries` 等），不依赖宿主 Racket 的
syntax object。

`lang/rt/syntax.rkt` 保留为兼容测试的 host module：

```scheme
(host-module 'rt-syntax 'rt transformers)
;; transformers : hash[symbol -> procedure]
```

当前只包含：

```scheme
(hash 'cond rt-cond)
```

`rt-cond` 是 Racket 过程，操作本编译器的 syntax 对象；它不是 rt 源模块，
也不使用 phase 的 Scheme 宏语言。

`cond` 的形状与展开：

```scheme
(cond)                         ; (begin) -> void
(cond [test expr ...] ...)     ; (if test (begin expr ...) rest)
(cond [test] ...)              ; (let (((bool t) test)) (if t t rest))
(cond [test => recv] ...)      ; (let (((bool t) test))
                               ;   (if t (lambda-ptr-call recv t) rest))
(cond [else expr ...])         ; 必须最后，body 非空
```

不变量：

- `cond` 宏不做常量判断；它不知道 `sizeof`/类型/定值信息；
- `cond` 只生成 `if` / `let` / `begin` / `lambda-ptr-call`；
- `else` 必须最后且不能 `=>`；`=>` clause 必须是 `(test => receiver)`；
- test 必须是 `bool`（无隐式 truthiness）；
- 用户不能用普通 `define-syntax` 遮蔽导入的 `cond`，除非显式
  `except-in` / `replace`。

---

## 5. `cond` 常量分支消除（已实现）

常量 test 的分支消除是**所有 `if` 的通用优化**，不是 `cond` 专属逻辑：

```text
cond -> if / let / begin
  -> parse -> check
  -> optimize       纯常量折叠（及不可变 let 常量传播）
  -> storage
  -> lower          constant if -> jump
  -> prune-blocks   不可达块裁剪（vreg 同步裁剪/重编号）
```

可折叠候选：

- literal（integer/boolean/char/...）与编译期查询
  `sizeof`/`alignof`/`offsetof`/`array-bytes`（当前 lower 已直接求值成常量）；
- 纯常量算术、比较、布尔、转换。

不可折叠：

- call / lambda-ptr-call、load/store/get-addr/place 读写；
- asm、`set!`、可能产生副作用/改变错误时机的表达式。

当前状态：

- `cond` 宏本身只展开为 `if`/`let`/`begin`，不做常量判断；
- `lang/rt/optimize.rkt` 在 check 后、storage 前折叠纯原语（含
  `sizeof`/`alignof`/`offsetof`/`array-bytes`、字面量算术/比较/布尔/转换）
  并传播不可变 `let` 常量（test-only / `=>` 的临时量也会被折叠）；
- lower 对 literal-bool test 的 `if` 发无条件 `jump` 而不是 `brz`，随后裁剪
  不可达块和未引用 vreg，因此全常量 `cond` 不产生条件分支；
- 只折叠可证明无副作用的表达式；除零、越界移位、未知 offsetof 字段保持原样；
- `when`/`while` 不走该折叠（当前仅 `if` 及其展开产物 `cond`）。

---

## 6. 测试清单

已覆盖（`tests/rt/frontend-test.rkt`）：

- reader：`#\A` / `#\space` / `#\x42` / `"hé"` / `#u8(1 2 3)` / `#(...)`；
- quote `'()` / `'a` 在 reader 报 `quote/quasiquote` 错误；
- `#%...` 由 expander 原样保留，由 rt parse/literal 求值；
- literal 类型：char/string/bytes 与 UTF-8 字节序列；
- char 名字/码点范围诊断（literal helper）；
- `cond`：普通 clause、test-only、`=>`、`else` 规则、空 `cond`；
- `cond` 展开结果通过 parse/check/storage/lower 到 core IR 并 verify；
- 全常量 `cond`（含 `sizeof` 比较与 test-only）无 `brz/brnz`、含 `jump`；
- 运行时 test 的 `cond` 保留条件分支。

后续增加：

- `#%vector` 表达式元素的 lower；
- string/bytes 常量 global 到 data/rodata 的发射。
