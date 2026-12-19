# rt 语法设计（唯一表面语法真源）

> 状态：v1 已实现（`compiler/lang/rt/`），本文是 rt **表面语法**的
> 唯一规范入口；literal/reader 细节见 `rt-syntax-and-literals.md`，前端数据与
> 算法约束见 `rt-frontend.md`，inline asm 语义见 `rt-asm.md`。
>
> 本文与旧 `design/stable/07-rt-lang.md` 的差异按本文为准：
> 新增 `char/string/bytes/vector` literal 与类型；`let` 改为顺序绑定；
> quote/quasiquote 不是 rt 语法；`#%quote` 不存在；`string` 与 `bytes` 分离。
>
> 实现状态：前端单模块链路和 backend 垂直片已落地；聚合 lower/多模块导入/驱动
> 接入仍是后续工作，见 §10。

---

## 0. 总览

```text
text
  -> rt reader           surface -> core s-exp（#%utf8/#%string/#%bytes/#%vector）
  -> macro frontend      宏展开；#%... opaque；注入默认语法模块 require
  -> macro-module        language-facing syntax
  -> declare             模块值/类型/函数/全局声明
  -> parse               syntax + 声明 -> raw AST
  -> check               raw AST -> typed AST
  -> storage             typed AST -> storage-plan
  -> lower               typed AST + storage-plan -> core IR
```

rt 是 Scheme 风格的 S-expression 静态强类型语言：

- 没有闭包、捕获、apply、case-lambda；
- 没有隐式数值提升、混合宽度/符号、隐式聚合↔指针转换；
- 聚合是值类型（整体复制、按值传参、按值返回、hidden sret）；
- 模块在编译期全部展开，运行期没有模块系统/动态加载。

---

## 1. 词法、注释与 reader

### 1.1 括号与注释

- `(...)`、`[...]`、`{...}` 在 reader 层等价，要求配对。
- 行注释 `; ...`。
- 块注释 `#| ... |#`，可嵌套。
- datum 注释 `#; <datum>`。
- `|escaped symbol|` 支持 `\` 转义。

### 1.2 原子

```text
integer        ; exact fixnum；支持十进制/#x/#b/#o 等 reader 数值写法
boolean        ; #t / #f / #true / #false
symbol         ; 标识符
```

非法/非整数数字在 reader 阶段报错；v1 只支持 fixnum 范围的整数字面量。

### 1.3 reader 规范化

rt 使用独立 reader。非统一表面写法在 reader 阶段变成核心 s-exp：

```scheme
"abc"      -> (#%string 97 98 99)
#\A        -> (#%utf8 A)
#\space    -> (#%utf8 space)
#\x41      -> (#%utf8 x41)
#(1 2)     -> (#%vector 1 2)
#u8(1 2)   -> (#%bytes 1 2)
#x10       -> 16
```

规则：

- `"..."` 生成 `#%string`，与 `#u8(...)` 的 `#%bytes` **分开**：
  - `string` 是 immutable UTF-8；
  - `bytes` 是 mutable bytevector。
- `#\...` 保留表面名，reader 不调用 `char->integer`；字符名是否合法由语言层求值。
- 读入的普通 module 自动注入默认语法模块 require：reader 配置默认模块**文件路径**（默认 `lang-lib/rt-default-syntax.rt`），读取其完整 `(module ...)` form 后解析 module path，再向普通模块注入 `(require #%rt-default-syntax ...)`；支持多个默认模块，默认模块自身不注入。
- 源文件可以用首词 `rt` 省略 `(module ...)` 外壳，reader 按文件绝对路径自动补
  module；核心模块路径用 s-exp 表示：`a/b/c` -> `(a b c)`，绝对路径 `/a/b/c` ->
  `(/ a b c)`。路径字符串解析、相对 require 解析和依赖文件列表只在 reader/loader
  层完成，核心只消费绝对 s-exp 路径标识。

### 1.4 `#%...` 编译器求值形式

`#%...` 不是宏；宏展开器原样保留，由 rt literal 求值器转成原子：

```scheme
(#%utf8 spec)     ; -> (char n)
(#%string b ...)  ; -> (string b ...)  ; 0..255 且合法 UTF-8
(#%bytes b ...)   ; -> (bytes b ...)   ; 0..255
(#%vector e ...)  ; -> vector-literal，元素是表达式
```

字符 `spec` 解析：

- 整数：合法 Unicode scalar（`0..0x10FFFF`，排除 surrogate）；
- 名字：`space newline tab return nul null altmode backspace delete escape alarm vtab page`；
- `x` + hex：十六进制码点（如 `#\x42`）；
- 单个字符：该字符本身；
- 其他名字：diagnostic。

### 1.5 quote 不是 rt 语法

rt **没有** quote / quasiquote / unquote：

- reader 不产生 `(#%quote ...)` / `(#%quasiquote ...)` 等形式；
- `'()`、`'x`、`` `x ``、`,x` 在 reader 阶段直接是语法错误；
- 不存在 `#%quote` 编译器求值形式；
- `()` 作为嵌套空列表不是合法 rt 表达式；它只出现在语法中需要列表的位置（参数表、模块体、bindings 等）。

---

## 2. 标识符与命名空间

- 标识符大小写敏感；由宏前端/作用域系统维护 hygiene。
- 三个命名空间分开：`value`、`type`、`macro`（label 另算）。
  - 同名 value 与 type 可共存；
  - 使用位置决定查哪个命名空间。
- 模块级名字是 **letrec**：模块所有定义在解析 body 前已建立绑定；
  函数/变量可以前向引用，初始化仍按源码顺序执行。
- 模块内名字冲突默认报错；只有显式 `(replace <form>)` 才允许替换。
- 局部名字：
  - 函数 formals：函数体局部作用域；
  - 每个 `let` 绑定有独立局部 scope（顺序绑定，支持遮蔽）；
  - block 级 `(define (τ x) [init])`：同一 block 内 letrec 绑定。
- 字段名按 struct 声明做 hygienic scope 子集匹配，支持同名字段。
- `#%` 是保留前缀；用户不得把 `#%...` 绑定为普通变量。

---

## 3. 模块形式与协议

### 3.1 module

```scheme
(module <path> rt
  form ...)
```

- 源文件简写：第一个 datum 写语言标签 `rt`，其余 form 自动包成
  `(module <absolute-file-path> rt form ...)`。
- `<path>` 核心表示是 Linux 绝对路径的 s-exp 分量 `(/ a b c)`（相对写法
  `(a b c)` 仅作路径分量形式；旧单段符号路径仍兼容）。绝对路径就是文件唯一身份，
  不另设 base-address；文件 reader 会把自身和 require 的相对路径解析成绝对 s-exp
  路径标识，路径字符串不进入核心。
- 文件 reader 的 `require` 支持相对路径（如 `"../path/file.rt"` 或
  `../path/file.rt`），并返回解析后的依赖文件列表；`rename-in` / `only-in` /
  `except-in` / `prefix-in` / `for-phase` / `for-syntax` 内的路径同样解析。
- 宏生成的 `require` / `provide` 在模块展开处理协议形式时做同样的路径规范化；
  绝对模块路径可用于 `expand-program #:load-module` 按需加载宏展开才发现的依赖。
- reader 把入口文件对应的模块标识为 `(entry-module <module-path>)`；入口函数由
  rt 语言核心在声明阶段从该入口模块的第一个函数声明产生
  `(entry-function <key> <label>)`，后续 lower/后端只使用这个入口函数信息。
- 运行期 module 同一 profile 才能互相 `require`。
- rt 模块顶层允许：`struct`、`layout-struct`、`define`（变量/函数）、
  `define-const`（编译期常量）、`lambda-ptr` 声明糖、模块协议形式；
  `define-var` / `define-fun` 是内部归一形式，外部源码不得直接使用。
- 模块顶层不允许普通表达式。
- `(module <path> asm ...)` 与 `(module <path> layout ...)` 是独立 profile，
  不属于 rt 语法。

### 3.2 协议形式

```scheme
(require <require-spec> ...)
(provide <provide-spec> ...)
(replace <form>)
(layout-bind <id> <layout-symbol>)
(bind-rt-entry <id>)
```

这些是模块顶层保留形式，可由宏生成；不得嵌套在表达式里。

`require-spec`：

```text
<module-path>                         ; symbol / s-exp path list
"<file-path>" | <path-like-symbol>    ; 仅源文件 reader 解析为绝对 s-exp 路径
(rename-in <path> (<old> <new>) ...)
(prefix-in <prefix> <require-spec>)
(only-in <path> <name-spec> ...)
(except-in <path> <name-spec> ...)
(for-phase <phase> <require-spec> ...)
(for-syntax <require-spec> ...)       ; (for-phase syntax ...) 的糖
```

`provide-spec`：

```text
<id>
(value <id>) | (type <id>) | (macro <id>)
(all-defined-out)
(all-from-out <path> ...)
(rename-out (<old> <new>) ...)
(prefix-out <prefix> <provide-spec> ...)
(except-out <provide-spec> <name-spec> ...)
(for-phase <phase> <provide-spec> ...)
```

`name-spec`：裸名字，或 `(value id)` / `(type id)` / `(macro id)` / `(label id)`。

规则：

- `require` 导入绑定是别名，不复制全局/代码；未导出的名字不可见。
- 冲突默认报错；`replace` 只替换被包住的形式涉及的项。
- `(bind-rt-entry <id>)` 作为旧协议形式仍被视为 opaque；当前重建入口链不读取它：
  reader 产生入口模块标识，语言核心解析入口模块时把第一个函数声明作为入口函数，
  lower/后端消费该 `entry-function`。
- `layout-bind` 把本模块自己定义的变量/函数钉到 layout 显式符号；
  不参与 provide/require。
- 当前 rebuild rt 前端单模块已解析 `provide`；跨模块 value/type 导入投影仍在接入中
  （见 `rt-frontend.md`）。
- 冲突默认报错；`(replace ...)` 是唯一覆盖方式。宏前端的宏投影已按此实现；
  rt declare 当前会剥离 `replace` wrapper 做规范化，但 value/type/label 的
  replace 覆盖语义尚未完整落地（见 §10）。

---

## 4. 类型

### 4.1 类型语法

```scheme
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | bool
    | void | never
    | addr
    | val
    | char
    | string
    | bytes                    ; 表面别名 bytevector
    | (ptr τ)
    | (lambda-ptr (τ ...) τ)   ; 函数签名；旧 (lambda-ptr f) 为签名糖
    | T                        ; 用户声明的 struct/layout-struct 类型名（nominal）
    | (array τ n)              ; n 为字面非负整数
    | (vector τ n)
```

### 4.2 类型语义

- 整数类型内部统一表示为 `(bnum width signed?)`；`b8..s64` 是规范实例。
- 整数之间必须 width/signedness 完全一致才相同；没有隐式提升/截断/符号转换。
- `addr` 与 `b64`：检查层可比较，但前端类型身份不同；`addr` 用于裸地址。
- `(ptr τ)` 是 raw typed pointer，保留 pointee；`(ptr S)` ≠ `(ptr T)`。
- `(lambda-ptr (τ ...) τ)` 是 8 字节 call-descriptor 指针；类型按源级签名结构
  相等，不绑定具体目标函数；同签名的不同函数指针可互相赋值/传参/存储。
  旧写法 `(lambda-ptr f)` 解析成 f 的签名类型。rt 无 GC、无闭包环境；
  聚合只是 raw 字节存储。
- `val` 是 8 字节 opaque word；编译器不解释其指针语义；
  `val` 只允许赋值/传参/返回/tag检查/无分配区借用，禁止算术、比较、字段访问；
  `val` 不能作为 struct 字段或 array/vector 元素；`val` 可像其他 raw scalar
  一样进入 vreg。
- `char`：4 字节 raw Unicode scalar；不隐式转整数。
- `string`：immutable UTF-8 string handle，8 字节 raw 值。
- `bytes`：mutable bytevector handle，8 字节 raw 值。
- `void`：无值，不能存储、不能作值操作数。
- `never`：不返回；`join(τ, never) = τ`。
- `struct`、`array`、`vector` 是值聚合：可整体构造/赋值/传参/返回；
  聚合内不得含 `val`；聚合槽不参与寄存器分配。
- 聚合赋值/传参/返回只允许**完全相同**的聚合类型：
  - struct 按 nominal；
  - array/vector 按元素类型+长度；
  - 不做 layout-compatible 跨类型复制。

### 4.3 类型声明

```scheme
(struct S ((f τ) ...))
```

自动布局：字段按声明顺序逐个对齐到字段自身 align；struct 总大小向上对齐到
最大字段 align。

```scheme
(layout-struct S
  (size N)
  (align N)
  ((f τ off) ...))
```

显式 size/align/offset：

- `align` 不得小于字段自然最大 align；
- 每个 offset 必须对齐到字段 align；
- 字段不得重叠；
- 字段总末尾不得超出 size；
- 仍然产生 nominal struct，仍是值聚合（可整体复制/传参/返回，不只用于取地址）。

类型声明不允许递归/循环依赖；按依赖顺序解析。

---

## 5. 声明

表面声明只有 `define`；rt 前端在 declare/parse 前把它归一成内部形式
`define-var` / `define-fun`。`define-var` / `define-fun` 属于编译器内部形式，
外部源码直接书写会报 `internal form` 诊断。

### 5.1 `define`（变量）

```scheme
(define (τ x) [init])
;; 内部归一为 (define-var (τ x) [init])
```

- 头部是恰好两项的 `(τ x)` 时是变量声明；
- 模块级：全局槽；带初值可进 data，无初值/零初始化按 bss；
- block 级：局部存储位置；
- `init` 可省略；块级 block scope 中声明名字先绑定（letrec），
  initializer 按源码顺序在声明位置执行；
- 声明前允许 `set!`（若名字在 block scope）；读未初始化是未定义/错误（严格定值检查后续补齐）。

### 5.2 `define`（函数）

```scheme
(define (f (τ x) ...) τ body ...)
;; 内部归一为 (define-fun (f ((τ x) ...)) τ body ...)

(define f (lambda ((τ x) ...) τ body ...))
;; 内部归一为 (define-fun (f ((τ x) ...)) τ body ...)
```

- 头部 `(f (τ x) ...)` 是函数名 + 逐个 formal；该形式只允许在模块顶层；
- `lambda` 只允许作为 `(define f (lambda ...))` 的 RHS；表达式位置出现
  `lambda` 报错；不存在闭包/捕获；
- 返回类型显式；
- `body ...` 是一个 block（可含 block 级变量 `define`、表达式）；
- 函数是静态函数，不是一等值；
- 参数顺序即 ABI 顺序。

### 5.3 `lambda-ptr`

同一个头在两种位置：

```scheme
(lambda-ptr p f)      ; 声明糖：定义变量 p，类型 = f 的签名
(lambda-ptr f)        ; 表达式：取函数 f 的 call-descriptor 指针
```

声明糖内部归一为：

```scheme
(define-var ((lambda-ptr f) p) (lambda-ptr f))
```

显式签名类型：

```scheme
(lambda-ptr (s64 s64) s64)   ; (参数类型 ...) 返回类型
```

调用：

```scheme
(lambda-ptr-call p arg ...)
```

`p` 静态类型必须是 `(lambda-ptr (τ ...) τ)`；参数个数/类型和结果类型由签名
检查。调用目标是运行期 `p` 的值：它指向函数 call-descriptor，运行期读取
entry/frame-size/param offsets 后按 rt ABI 建帧并间接跳转。rt 仍不做 closure/
arity 运行期检查；空/坏指针是 UB。尾位置的 `lambda-ptr-call` v1 退化为间接
普通调用 + 返回（语义仍为尾调用，不保证 O(1) 栈）。

---

### 5.4 `define-const`（编译期常量）

```scheme
(define-const (τ x) init)
```

- 只允许模块顶层；常量名进入 value 命名空间，可用 `provide`/`require`
  跨模块导入（与变量/函数同样的 value export/import 规则）。
- 引用是普通值标识符 `x`，不是调用 `(x)`；常量不能作为 `set!`/`get-addr`
  的目标，不能作为 asm bind，不能出现在调用头。
- v1 常量类型只允许立即数标量：`b8..b64` / `s8..s64` / `bool` / `char`。
  `string`/`bytes`/`addr`/指针/`lambda-ptr`/聚合/`val`/`void`/`never` 暂不支持。
- `init` 必须是可在编译期归约为目标类型字面量的表达式：字面量、其他常量
  引用、纯原语（含算术/位运算/比较/布尔/标量转换/`sizeof`/`alignof`/
  `offsetof`/`array-bytes`）。函数调用、`load/store`、place、asm、控制流
  （当前包括 `if`）不是常量初值。
- 模块内允许前向引用；循环依赖报诊断。最终值必须能收口为声明类型的
  scalar literal。
- 常量没有运行时 global/存储/code label：`optimize` 解析常量值并把所有
  引用内联成 literal；global initializer 中只做常量替换，不改变其他
  initializer 走 `#%image-init` 的边界。
- 跨模块常量值由 program 分析按 provider-first 顺序收集，类似 `const-funs`
  传递；别名/重导出沿用 provider key。
- `char`/数值/布尔常量折叠遵循现有 rt 常量折叠与 literal range 规则，
  不做隐式转换。

---

## 6. 表达式

### 6.1 原子表达式

```scheme
literal             ; integer / boolean / char / string / bytes / layout-ref
id                  ; 变量引用
```

说明：

- 整数字面无类型后缀，类型是 fresh integer type variable，由上下文统一；
  未约束默认 `s64`；收口后必须能放进目标 bnum 范围；
- `#t/#f` 为 `bool`；
- `#\...` 为 `char`；
- `"..."` 为 `string`；
- `#u8(...)` 为 `bytes`；
- `nil`/`'()` 不是 rt 表达式。

### 6.2 控制与块

```scheme
(if test then else)        ; 三支必需；test : bool；结果 join(then, else)
(when test body ...)       ; body 是 block；结果恒 void
(while test body ...)      ; test : bool；结果恒 void
(begin e ...)              ; 顺序求值；空 begin 结果 void；block 可含局部变量 define
(return)                   ; 从最内层函数返回 void
(return e)                 ; 返回 e
```

规则：

- `if` 两支类型必须 join 成功；`never` 吸收；`void` 不能与值类型混合。
- `when`/`while` 的 test 必须 `bool`；无隐式 truthiness。
- `when` 仍是 parser core form；普通源码导入默认语法模块后，`when`/`unless` 默认由 `lang-lib/rt-default-syntax.rt` 的宏展开为 `if` + 强制 void 的 `begin`。
- `return` 只在函数内合法：
  - void 函数只能 `(return)`；
  - 非 void 函数必须 `(return e)` 且 e 类型与返回类型一致。
- `begin`/`when`/`while`/`let`/函数体的 body 都是 block；block 顶层只允许
  变量声明 `(define (τ x) [init])`（内部 `define-var`），不能定义函数。

### 6.3 顺序 `let`

```scheme
(let (((τ x) init) ...)
  body ...)
```

严格顺序绑定：

```text
init_i 只能看到之前 0..i-1 个绑定
第 i 个绑定在 init_i 求值之后进入作用域
每个绑定独立局部 scope，允许顺序遮蔽
同一次 let 内的自引用/前向引用是 unbound error
```

例：

```scheme
(let (((s64 a) 1)
      ((s64 b) (+ a 2)))
  (return b))
```

`let` 不是 lambda 糖，不分配闭包。

与 block 级变量 `define` 的区别：

```text
let 绑定：顺序声明、顺序可见、先算 init 再绑定
block 变量 define：名字对整个 block 预先可见（letrec scope），init 在声明位置执行
```

### 6.4 赋值与 place

```scheme
(set! place e)
```

place 只允许：

```scheme
x                           ; 变量
(field-ref place f)         ; 字段
(index-ref place i)         ; 数组/vector 元素
(deref p)                   ; typed pointer 解引用
(deref raw T)               ; raw 地址 + 显式目标类型
```

- 不存在 `(set! (τ x) e)`；
- 不存在 3 参 `field-ref/index-ref`、`field-addr/index-addr`；
- 聚合整体赋值是值复制，要求完全相同的聚合类型。

### 6.5 地址与 place 读写

```scheme
(get-addr place)            ; 取 place 地址；结果 (ptr place-type)
(field-ref base f)          ; 读字段；base 必须是 struct place，不能直接是 typed ptr
(index-ref base i)          ; 读元素；base 必须是 array/vector place；i 收口到 b64
(deref p)                   ; p : (ptr τ) -> τ
(deref raw T)               ; raw : addr/b64 -> T 的显式逃生口
```

- `(field-ref (deref pp) f)` 等价于 `pp->f`；
- `get-addr` 不读值、不触发定值检查；
- 读字段/元素/deref 归一成 "place 的 read" 语义；
- 写 place 归一成 "place 的 store" 语义。

### 6.6 聚合构造

```scheme
(make S (f e) ...)          ; 字段必须恰好覆盖所有字段一次，不能重复/缺失
(make-zero T)               ; T 必须是 struct/array/vector
(array-of τ e ...)          ; 长度由元素个数决定，类型 (array τ n)
#(e ...)                    ; vector literal；类型 (vector τ n)，元素统一到 τ
```

规则：

- `make` 字段按书写顺序求值，类型必须与声明一致；
- `make-zero` 全零（含 padding）；
- `array-of` 所有元素统一到 `τ`，长度一致；
- 聚合按值复制；被调修改参数不影响调用者；
- 聚合返回使用 hidden sret；聚合赋值/传参/返回只允许相同聚合类型。

### 6.7 编译期查询

```scheme
(sizeof τ)
(alignof τ)
(offsetof S f)
(array-bytes τ)
```

结果类型都是 `b64`；当前 lower 直接把 `sizeof`/`alignof`/`offsetof`/`array-bytes`
求值成 immediate（它们是纯编译期查询）。

### 6.8 类型转换

```scheme
(truncate τ e)
(zext τ e)
(sext τ e)
(bitcast τ e)
```

规则（不自动插入任何转换）：

- `truncate`：整数或 `char`（32-bit unsigned）→ 目标整数/`char`，目标宽度 ≤ 源宽度；
- `zext`：unsigned 整数或 `char` → 更宽的整数；
- `sext`：signed 整数 → 更宽的整数；
- `bitcast`：
  - 同宽整数互转；
  - `char` 与 32-bit 整数互转；
  - `addr` / `(ptr τ)` / `lambda-ptr` 与 64 位值/指针互转。

### 6.9 直接内存访问

```scheme
(load τ p off)
(store τ p off v)
```

- `τ` 只能为 scalar/raw：bnum、bool、addr、char、string、bytes、`(ptr τ)`、`lambda-ptr`；
- `p` 必须是地址类型（`addr`、`b64` 或 typed pointer 的可接受地址视图）；
- `off` 收口到 `b64`；core IR 中 load/store offset 必须是立即数，动态偏移先算地址；
- `store` 结果 `void`，值类型必须等于 `τ`。

### 6.10 算术、比较、布尔、指针原语

```scheme
;; 整数
+ - * / rem neg
band bor bxor bnot
shl shr sar

;; 比较
= != < <= > >=

;; 布尔
land lor lnot

;; 指针/地址
ptr-add ptr-sub ptr-diff ptr-null ptr-null?

;; 跨界
make-foreign foreign? foreign-ptr value-tag unsafe-borrow
object-as-layout layout-as-object
```

类型规则：

- `+ - * / rem band bor bxor`：两侧同整数类型 → 同类型；不做隐式提升；
- `neg bnot`：保持整数类型；
- `shl shr sar`：左 `τ`，右必须是 `b64`，结果 `τ`；
- 比较：两侧同类型整数（或相同 `char/string/bytes`）→ `bool`；
- `land lor lnot`：操作数 `bool` → `bool`；
- `/`、`rem` 不插入运行时除零/溢出检查；字面量除零可由编译器静态诊断；
- `ptr-add ptr-sub`：左地址，右 `b64`，结果保留左侧前端类型；
- `ptr-diff`：两侧地址 → `s64`；
- `ptr-null` → `addr`；`ptr-null?` 地址 → `bool`；
- `object-as-layout` / `layout-as-object`：`(expr, τ)` 地址/布局显式转换。

### 6.11 layout 引用

```scheme
(layout-addr <name>)
(layout-end <name>)
(layout-size <name>)
(layout-align <name>)
```

产生内部 `(layout-ref <name> <kind>)` 常量，类型 `b64`。

### 6.12 `cond`（语言 prelude 宏）

`cond` 不是 parser 核心形式，是默认语法模块 `lang-lib/rt-default-syntax.rt` 提供的宏：

```scheme
(cond)                         ; (begin) -> void
(cond [test expr ...] ...)     ; 普通 clause
(cond [test] ...)              ; test 只求值一次，返回 test
(cond [test => recv] ...)      ; (let (((bool t) test)) (if t (lambda-ptr-call recv t) rest))
(cond [else expr ...])         ; 必须最后，body 非空
```

- test 必须 `bool`；
- `else` 必须最后且不能 `=>`；
- 没有 `else` 时落空结果为 `void`，只能作语句；
- `cond` 宏不做常量判断；常量 test 的分支消除由 check 后的 `optimize.rkt`
  折叠纯原语与不可变 let 常量，再由 lower 将常量 `if` 变成无条件 `jump` 并
  裁剪不可达块；这是通用 `if` 优化，不是 `cond` 特判。

---

## 7. inline `asm`

```scheme
(asm
  (bind ((in x a)
         (in base p)
         (inout y r)
         (out z o)
         (temp t (b64))))
  (effects :memory-write)
  (fixed-reg t x31)
  (add t a 1)
  (store 8 p 0 t))
```

### 7.1 `bind`

```text
(in    rt-var asm-name)
(out   rt-var asm-name)
(inout rt-var asm-name)
(temp  asm-name (τ))
```

- `in/out/inout` 左侧是 rt 变量（局部/模块全局/导入/`layout-bind` 变量）；
  asm 内复用变量的 vreg，不做边界复制；
- `temp` 没有 rt 绑定，必须显式写类型；lower 创建 asm-local vreg；
- asm-name 是 region 局部名字，不同 asm 块不共享；
- asm-name 不能与物理寄存器同名（`x0`–`x31`、ABI 别名、未来的 `f*`/`v*`）；
  `x0`/`zero` 作为常量零例外；
- 指令操作数只能写 asm-name；物理寄存器只能出现在 `fixed-reg` 第二个参数。

### 7.2 `fixed-reg`

```scheme
(fixed-reg asm-name preg)
```

- 只接受 GPR；`x1`–`x31` 可钉（含 `x23`–`x27` 固定角色及 `s7`–`s11` 等别名，
  lower 时规范化为 `xN`）；`x0` 不能钉；
- 只钉 `temp`（v1）；同块不得把两个 vreg 钉到同一 preg；
- fixed temp 可读作物理寄存器入口状态，且不产生 vreg live-in；
- fixed 活跃范围是整个 asm，通过 asm all-vreg clique 表达；
- 钉到固定角色并修改它等于显式改变 ABI 状态，角色一致性由 runtime 使用者保证。

### 7.3 `effects`

```scheme
(effects :memory-read :memory-write :memory :trap
         :csr-read :csr-write :csr)
```

- 表面语法可写：`(:memory-read :memory-write :memory :trap :csr-read :csr-write
  :csr)`；其中 `:memory` = read + write，`:csr` = read + write（设计语义）。
- **当前实现**：`asm-analysis.rkt` 仅识别并校验 `:memory-read` / `:memory-write`；
  其余 token 由 parser 接受但 analyzer 尚未实现，遇到会产生 `unknown asm effect`
  diagnostic。
- 声明必须覆盖实际指令的内存读写效果，多声明允许；校验在 asm 检查层。

### 7.4 指令与约束

- asm 是直线块：禁止分支/跳转/调用/返回/特权返回；
- 指令保持 native 操作数顺序；
- 支持 GPR 指令、A 扩展（AMO/LR/SC）、Zicsr、`fence/fence.i/ecall/ebreak`；
- `load/store` 的 size ∈ `{1,2,4,8}`，需与类型匹配；
- asm 表达式结果类型 = 第一个 `out/inout` 绑定的类型；没有则 `void`；
- `in/out/inout` 绑定必须落在标量 vreg；slot/global/aggregate 不支持；
- reads/writes 由 asm 后端分析 raw instrs 得到，不从 mode 反推。

---

## 8. 类型检查规则摘要

1. 整数字面量 fresh integer ivar；上下文统一；未约束默认 `s64`；
   收口后检查 literal 范围。
2. `if` test / `when` / `while` test 必须 `bool`；无隐式 truthiness。
3. `if` join：同类型；`never` 吸收；聚合要求完全相同。
4. `return` 与当前函数返回类型统一；void 函数不能返回值。
5. 聚合：`make` 全覆盖无重复；`make-zero` 仅聚合；`array-of` 元素统一；
   聚合赋值/传参/返回只允许相同聚合类型。
6. place 规则：
   - `field-ref` base 必须 struct place，不能直接 typed ptr；
   - `index-ref` base 必须 array/vector place，index 收口到 `b64`；
   - `deref`：typed ptr 取 pointee；`(deref raw T)` 用显式 T；
   - `get-addr` 结果 `(ptr place-type)`。
7. 比较要求两侧类型一致；整数不混合 width/sign；字符串/字节只做同类型相等/不等。
8. 不进行任何隐式转换；显式转换按 §6.8 规则检查。
9. `asm` 绑定变量必须标量 vreg 可表示；asm 结果类型见 §7.4。
10. 读未初始化的严格诊断尚未在新前端完整落地；当前保留 block letrec scope
    与声明位置初始化语义。

---

## 9. 求值与语义约束摘要

- 函数调用：
  - 直接调用 `(f arg ...)` 目标编译期确定；
  - `lambda-ptr-call` 的类型由静态签名确定，运行期目标由 call-descriptor 决定；
  - 参数类型/arity 完全检查；
  - 聚合参数按值复制，聚合返回走 hidden sret；
  - 聚合尾返回转发 sret。
- 值聚合：
  - `struct`/`array`/`vector` 存储在帧槽/全局槽/参数槽，不进寄存器分配；
  - 整体构造/赋值/传参/返回是字节复制（v1 前向复制，不提供 memmove；
    部分重叠由用户避免）。
- `val`：
  - rt 无 GC；`val` 是 8 字节 opaque word；
  - 编译器不扫描/不生成 safepoint，也不要求固定 value 区槽；
  - 可像其他 raw scalar 一样进 vreg。
- 没有语言级 trap、异常、continuation、闭包、`apply`、`case-lambda`。
- `never` 可用 `while #t` 或 runtime 函数实现；`while #t 0` 是常见永不返回写法。

---

## 10. 当前实现状态与后续

已实现（`compiler/lang/rt/`）：

- reader：`#%utf8` / `#%string` / `#%bytes` / `#%vector`；quote 语法错误；
- `declare`：类型/struct/layout-struct/函数签名/全局、provide 解析、模块 letrec scope；
- `parse`：本地 binder、顺序 `let`、block 变量 `define`（内部 `define-var`）、place、asm、literal 求值；
- `check`：类型收口、literal 范围、顺序 let、place、转换、asm 类型；
- `optimize`：纯常量原语折叠、不可变 let 常量传播、模块级 `define-const`
  解析/内联与跨模块常量值收集；
- `storage`：vreg/slot 分类、address-taken、param/sret、确定性 id；
- `lower`：标量/控制/调用/global/place/asm、顺序 let、block 变量 `define`（内部 `define-var`）、
  tailcall、char/string/bytes 投影与常量 global；
- 测试：`compiler/tests/rt/frontend-test.rkt`、`compiler/tests/rt/const-test.rkt`。

尚未完成/待接入：

1. label space 的 module-graph 投影与完整 runtime graph（value/type require 投影已接入）；
2. string/bytes 常量 global 的 data/rodata 发射与后端接入；
3. vector / 聚合构造/赋值/read/参数/返回/sret 的 lower；
4. `(replace ...)` 对 value/type/label 的完整覆盖语义（宏投影已实现）；
5. `layout-bind` / `bind-rt-entry` 的 driver/link 消费；
6. 严格读未初始化/定值检查；
8. inline asm 之外的 module 级 `asm` profile 语法不在本文范围。

相关文档：

```text
rt-syntax-and-literals.md   literal/reader/cond 细节
rt-frontend.md              每步 s-exp 数据与算法约束
rt-asm.md                   inline asm 语义与分析边界
rt-overall.md               总体流水线/后端契约概览
rt-abi.md                   ABI/帧/槽分类
```
