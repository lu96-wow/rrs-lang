# rt 语法规范（v1 冻结草案）

> 状态：**v1 语法冻结**，作为 rt 表面语法的唯一真源。
>
> 本版是在归档旧实现后重新确认的完整语法；实现必须逐条以本文为准，不得在
> parser/checker/lower 中静默引入第二套规则。旧设计与旧实现位于
> `history/2026-12-23-pre-rt-rewrite/`，仅作背景参考。
>
> 相关文档（本文件确认后编写/更新）：
> - `design/rt-flow.md`：完整 rt 编译流水线、pass 契约、ABI、`rt-interface` 与数据形状；
> - `design/module-syntax.md`：模块/宏前端通用协议约定。
>
> 旧 ABI/接口文档已归档到 `history/2026-12-23-pre-rt-rewrite/`；v1 的 ABI 与
> `rt-interface` 契约以 `design/rt-flow.md` 为准。

---

## 0. 语言定位与总原则

rt 是 Scheme 风格的 S-expression 静态强类型 raw 语言：

- 无闭包、无捕获、无 `apply`、无 `case-lambda`；
- 无 GC、无异常/continuation、无动态模块加载；
- 显式内存、显式布局、显式类型转换；
- 聚合是值类型：整体复制、按值传参、按值返回、hidden sret；
- 所有名字在进入后端前解析为稳定绑定身份，spelling 只用于展示/诊断/导出；
- 不依赖隐式 truthiness、隐式数值提升、隐式宽度/符号转换、隐式聚合↔指针转换；
- 不自动插入除零/溢出/越界/初始化检查；显式运行期失败由显式 asm 或用户代码实现；
- rt 没有 GC，也不提供默认库函数（无可隐式调用的 mem*/alloc/trap helper）；
- 编译器核心不含 `char/string/bytes/vector/val`；这些语义由 rt 库以 raw 内存/数组实现。

核心表示固定为：

```text
surface syntax
  -> raw AST
  -> typed AST
  -> optimized typed AST
  -> storage-plan
  -> Core/LIR
  -> optimized LIR
  -> fixed-size pcode (pre-emit)
  -> relaxed pcode + home allocation
  -> lowered asm
  -> flat image + rt-interface
```

层间契约使用 struct / variant / vector / hash / path-value / ID；打印视图只用于
dump、诊断、测试、导出，不作为下一层输入。

---

## 1. 词法与 reader

### 1.1 括号与注释

- `(...)`、`[...]`、`{...}` 在 reader 层等价，必须成对。
- 行注释：`;` 到行尾。
- 块注释：`#| ... |#`，支持嵌套。
- datum 注释：`#; <datum>`，跳过下一个完整 datum。
- 转义符号：`|...|`，支持 `\` 转义。
- 大小写敏感；符号由 reader 按 Racket 风格标识符规则读取，不做大小写折叠。

### 1.2 原子

```text
integer    ; 任意精度 exact integer；reader 不做截断
boolean    ; #t / #f / #true / #false
symbol     ; 标识符/保留形式名
```

- 十进制、`#x`、`#b`、`#o` 等 reader 整数写法均读成 exact integer。
- 负数写成 `-123` 形式（`-` 紧跟数字时由 reader 识别为负整数字面量；`(- x y)` 是原语）。
- 浮点、复数、有理数等非整数数值在 reader 阶段报错。
- `#t/#true` 与 `#f/#false` 规范化为布尔真值。
- `quote`/`quasiquote`/`unquote`/`unquote-splicing` 不是 rt 语法；reader 直接报错，
  不存在 `#%quote`。
- `#%...` 是保留前缀；宏前端原样保留，rt parse 拒绝未知/不支持的 `#%` literal 形式：
  `#%utf8`、`#%string`、`#%bytes`、`#%vector` 均报诊断，不进入 rt 核心。
- 字符串 `"..."`、字符 `#\...`、bytes `#u8(...)`、vector `#(...)` 不属于 rt 表面
  语法，reader 可识别但 rt parse 报“不支持的高层 literal”诊断；rt 库用 raw 内存
  与 `(array-of ...)` 构造所需数据。

### 1.3 模块路径

- 核心模块路径是 list path：
  - `(a b c)`：相对路径分量；
  - `(/ a b c)`：绝对路径分量；
  - 单符号路径规范化为单元素列表。
- 文件路径/相对 `require` 解析、默认语法模块注入、依赖文件加载只在 reader/loader
  边界处理；进入宏前端/rt declare 后只使用规范 list path。
- 源文件支持两种写法：
  1. 完整 `(module <path> rt form ...)`；
  2. 文件头标记写法：首个 datum 为裸符号 `rt`，其后直接是模块顶层 form，reader 按
     `#:module-path`（或文件路径/默认名）补全模块路径。
- 两种写法只产生同一套归一化模块语义；`(rt ...)` 不是合法简写。

---

## 2. 模块与协议

### 2.1 模块形式

```scheme
(module <path> rt
  form ...)
```

模块顶层只允许以下形式：

```text
(require <require-spec> ...)
(provide <provide-spec> ...)
(replace <top-level-form>)
(struct S ((τ f) ... (τ) ...))             ; 自然对齐 + 可选无名 padding 字段
(struct S (align N) ((τ f) ... (τ) ...))   ; 显式 struct 对齐 + 可选无名 padding 字段
(define (f (τ x) ...) ret body ...)
(define (τ x) [init])
(lambda-ptr p f)
(entry f)
(begin form ...)              ; 仅作为宏生成/顶层容器，展开为多个顶层 form
```

约束：

- 模块顶层不允许普通表达式；`,` 等求值形式非法。
- 宏前端（展开期）形式 `define-syntax`、`begin-for-syntax` 等不属于展开后的 rt 核心
  顶层列表；它们在 macro frontend 阶段被消费并完全消失，不进入 declare/parse。
- `begin` 在顶层按顺序展开为多个顶层 form（由宏前端/declare 归一化）。
- 模块级函数、全局、类型/结构体名字是 **letrec 预绑定**：在解析 body 前全部名字
  已建立，允许前向引用；运行期初始化按源码顺序执行。
- 模块禁止隐式遮蔽：同 phase、同命名空间、同本地名的不同绑定身份（导入/定义/导出）
  冲突一律诊断；同一 provider 绑定身份的重复导入/导出是幂等的。
- 显式遮蔽只通过 `(replace <top-level-form>)` 完成。
- 模块路径在一个程序中只能定义一次。

### 2.2 命名空间与身份

- 四个命名空间：`value`、`type`、`macro`、`label`。v1 中 `label` 空间在协议名称
  spec 中保留，但 rt declare 不产生用户可定义/导出的 label 绑定；对不存在的 label
  引用/导入按未定义名字诊断。
- 字段名属于其 struct 的字段命名空间；在知道 base/owner struct 类型后解析为唯一
  `field-id`（raw AST 保留字段名，check 阶段按类型解析）。
- 模块绑定身份由 `(module-path, phase, defined-symbol-id)` 唯一确定；跨模块 import
  解析为 provider 的同一绑定身份，不按显示名字符串二次绑定。
- 局部绑定（formal、let、block define-var）在函数内分配唯一 dense `local-id`；
  内层可显式遮蔽外层，id 不同。
- 显示名（spelling）不参与身份相等。

### 2.3 `require`

```text
<module-path>
(rename-in <require-spec> (<old> <new>) ...)
(prefix-in <prefix> <require-spec>)
(only-in <require-spec> <name-spec> ...)
(except-in <require-spec> <name-spec> ...)
(combine-in <require-spec> ...)
(for-phase <phase> <require-spec> ...)
(for-syntax <require-spec> ...)      ; (for-phase syntax ...) 的糖
```

`<name-spec>` 为裸名字或 `(value id)` / `(type id)` / `(macro id)` / `(label id)`。
require spec 按 Racket 风格任意嵌套组合（例如
`(rename-in (prefix-in p: (except-in (lib) b)) (p:a c))`）；`only-in` / `except-in` /
`rename-in` 中的名字作用于其内层 spec 投影后的本地名，缺失名字报诊断。
未定义模块/未导出名字/冲突导入均报诊断；import 是别名，不复制 global/code。

phase 约定：runtime 阶段只消费 `runtime` phase 导入；`syntax`/`meta-syntax` 的
require 由宏前端消费并做 phase 匹配诊断，rt declare 对非 runtime 投影忽略。

### 2.4 `provide`

```text
<id>
(value <id>) | (type <id>) | (macro <id>) | (label <id>)
(all-defined-out)
(all-from-out <path> ...)
(rename-out (<old> <new>) ...)
(prefix-out <prefix> <provide-spec> ...)
(except-out <provide-spec> <name-spec> ...)
(combine-out <provide-spec> ...)
(for-phase <phase> <provide-spec> ...)
(struct-out S)
```

- 裸 id 按空间分别导出同名绑定；显式 space 只导出对应绑定。
- re-export 保留 provider 原绑定身份。
- `(struct-out S)` 导出 type 空间的 `S`；rt 不生成构造函数/访问器函数，字段访问由
  `field-ref`/`addr-of` 完成。
- 冲突导出（同名不同绑定身份）报诊断；同一绑定身份重复导出幂等；`replace` 是唯一
  显式覆盖/遮蔽方式。
- provide spec 支持任意嵌套的 `rename-out` / `prefix-out` / `except-out` /
  `combine-out`；`for-phase`/`for-syntax` 的 runtime 侧忽略，syntax 侧由宏前端消费。

### 2.5 `replace`

```scheme
(replace <top-level-form>)
```

- 只包裹一个模块顶层 form；替换同 phase/同 space/同本地名的旧定义/导入/导出。
- 被替换项从有效绑定/定义/导出表中移除；后续引用绑定到新身份。
- 嵌套在表达式/函数体内非法。
- `replace` 同时是模块协议唯一的显式遮蔽操作：被替换名字可以是本地定义、导入或导出。

### 2.6 入口与模块初始化

- 入口模块由 reader/文件 loader 标注；程序中其他模块由 `require` 依赖 provider-first
  拓扑初始化。
- 所有模块中的 `(entry f)` 都必须形状合法且每个模块至多一个；只有入口模块的
  `entry` 决定程序入口。
- 入口函数按以下顺序确定：
  1. 若入口模块有 `(entry f)`，使用 `f`；
  2. 否则使用入口模块第一个函数声明。
- 入口函数必须无参数；返回类型可为 `void`、标量或聚合。
- 每模块生成一个模块 init（按源码顺序执行该模块的运行期全局初始化），
  启动 wrapper 按 provider-first 调用模块 init 后进入入口函数。
- 启动契约必须明确 `.bss` 清零责任：由 boot/loader 在调用任何模块 init 前保证零，
  否则视为运行期初始化并由 boot 显式清零。

---

## 3. 类型系统

### 3.1 类型语法

```scheme
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | bool | void | never | addr
    | (ptr τ)
    | (array τ n)                 ; n >= 1 的十进制整数字面量
    | (lambda-ptr (τ ...) τ)
    | S                           ; 已声明 nominal struct 的裸名
```

- 不允许 `val`、`char`、`string`、`bytes`、`vector`、`bytevector`、`float` 等类型名。
- `(ptr void)` 合法（不透明/void 指针）；但 `void` 本身没有值，任何读取/存储/解引用
  产生 `void` place 的操作（如对 `(ptr void)` 做 `(deref p)`、`load/store void`）
  一律非法。
- `(array τ n)` 的 `n` 必须是正整数字面量；不支持运行期长度数组类型。
- `(lambda-ptr (τ ...) τ)` 只携带静态签名；同签名结构相等，不绑定具体目标函数。
- 类型参数/查询中的类型位置使用同一 `τ` 语法；类型不是表达式值。

### 3.2 标量语义

| 类型 | 大小 | 对齐 | 表示/语义 |
|---|---:|---:|---|
| `b8` | 1B | 1 | 8-bit 无符号位模式，运算按 mod 2^8 回绕 |
| `s8` | 1B | 1 | 8-bit 补码，运算按 mod 2^8 回绕 |
| `b16` | 2B | 2 | 16-bit 无符号位模式 |
| `s16` | 2B | 2 | 16-bit 补码 |
| `b32` | 4B | 4 | 32-bit 无符号位模式 |
| `s32` | 4B | 4 | 32-bit 补码 |
| `b64` | 8B | 8 | 64-bit 无符号位模式 |
| `s64` | 8B | 8 | 64-bit 补码 |
| `bool` | 1B | 1 | 规范值 0/1；无隐式 truthiness |
| `addr` | 8B | 8 | raw 地址/裸指针值 |
| `void` | 0B | 1 | 无值；不能存储/运算/传参/返回实值 |
| `never` | 0B | 1 | 不返回的 bottom；`join(never, T) = T` |
| `(ptr τ)` | 8B | 8 | typed raw 指针，保留 pointee |
| `(lambda-ptr ...)` | 8B | 8 | call-descriptor 指针 |
| `S` | 依布局 | 依布局 | nominal 值聚合 |
| `(array τ n)` | `n*stride(τ)` | `align(τ)` | 固定长度值聚合 |

- 所有具体类型之间禁止隐式转换；`addr` 与 `b64` 身份不同，`(ptr A)` 与 `(ptr B)`
  不同且与 `addr` 不隐式互转。
- `bool` 运算/条件分支要求静态 `bool`；编译器生成的 bool 运算/赋值结果规范化为
  0/1。raw 内存、`bitcast`、inline asm 是显式逃生口：产生/读取非规范 bool 位模式
  属于 UB（见 §5.10/§5.12/§6.1），不能依赖隐式规范化。
- 窄整数运算/赋值结果按目标宽度规范化（符号/零扩展写回 64-bit 寄存器表示）；整数
  溢出按 mod 2^width 回绕，不插入运行期检查。inline asm `out/inout` 写回窄类型时
  必须留下对应类型的规范 64-bit 表示，否则 UB。
- `void` 不能作为值存储或实参；`void` 表达式只可在 discard/block 非最后项或 void 返回
  路径中使用。
- `never` 可以与任何期望类型兼容；函数返回 `never` 表示永不正常返回。

### 3.3 整数字面量定型

- 整数字面量引入 fresh integer type variable（ivar）；在上下文中统一为具体整数类型。
- 约束来源：let/global/参数声明、return、call 实参、赋值、二元原语兄弟操作数、if 分支
  join、数组元素等。
- 收口后未被约束的 ivar 默认 `s64`；收口后按最终类型做范围检查（如 `s8` 为
  `-128..127`，`b8` 为 `0..255`，`s64`/`b64` 为 64-bit 范围）。
- 这是字面量定型，不是具体类型之间的隐式转换。

### 3.4 聚合类型与布局

```scheme
(struct S ((τ f) ... (τ) ...))             ; 自然对齐 + 可选无名 padding 字段
(struct S (align N) ((τ f) ... (τ) ...))   ; 显式 struct 对齐 + 可选无名 padding 字段
```

- 只有一种 struct 声明形式 `(struct S ...)`；字段始终按声明顺序排布，不存在独立的
  `layout-struct` 顶层形式，也不提供逐字段 offset/size 语法。
- 字段布局：每个字段按自身 align 对齐；struct align 默认为字段最大 align；
  size 向上对齐到 struct align；空字段列表合法，size=0、自然 align=1。
- 无名 padding 字段 `(τ)`：字段列表项为单元素 `(τ)` 时表示无名字段，不是可访问的
  命名成员，不产生 field-id，也不参与字段名重复检查；它按 `τ` 自身的 size/align
  参与布局（先对齐、再占用 size 字节）。任意合法可存储类型（标量、`(ptr τ)`、
  `(array E n)`、struct 等）都可用于无名 padding；精确 N 字节空洞可写
  `((array b8 N))`。布局项一律用 `(τ name)`（命名）或 `(τ)`（无名），列表长度
  分别为 2/1，解析无歧义。
- 显式对齐 `(struct S (align N) ((τ f) ...))`：
  - `N` 为 2 的幂且 >= 1 的十进制整数字面量；
  - `N` 不得小于字段最大自然 align；
  - struct align 使用 `N`，size 向上对齐到 `N`；
  - 仍是 nominal struct，仍是值聚合，可整体复制/传参/返回。
- 字段名在同一 struct 内唯一；重复字段诊断。
- by-value 递归 struct 非法；通过 `(ptr S)` 的递归合法。
- 类型/struct 名字查询必须已声明；循环引用按上述规则诊断。
- 聚合读/赋值/传参/返回只允许**完全相同**的聚合类型：
  - nominal struct 按类型身份相等；
  - array 按元素类型 + 长度相等；
  - 不做 layout-compatible 跨 nominal 类型复制。
- 聚合不参与寄存器分配，统一存于帧槽/全局槽/参数槽/sret 槽。

---

## 4. 声明与绑定

### 4.1 函数声明

```scheme
(define (f (τ x) ...) ret
  body ...)
```

- 头部是函数名 `f` 加参数列表；每个参数为 `(τ x)`；参数名在函数内唯一。
- 返回类型 `ret` 显式；body 至少包含一个表达式，语义上是 block。
- 最后表达式类型必须与 `ret` 兼容（相同或 `never`）；`void` 函数 body 先丢弃前项，
  最后一项必须为 `void` 或 `never`（或由 `return` 终止）。
- 函数是静态代码，不是一等值；函数名可按 `lambda-ptr-ref` 取 descriptor 指针。
- 不存在匿名 `lambda` 表达式；`(define f (lambda ...))` 不在本语法中。

### 4.2 变量声明

模块级与 block 级统一表面形式：

```scheme
(define (τ x) [init])
```

- `init` 可省略；省略表示预留存储、不在声明位置执行初始化：
  - 模块级 global 初始为零（bss/loader-zero），随后模块 init 可按需写入；
  - block 级局部槽未明确初始化，读取为未定义/UB；后续严格定值检查可诊断常量路径。
- 模块级：全局槽；运行期语义是**按源码顺序执行初始化写入**；允许引用后声明的
  全局/函数（名字预绑定），但读到尚未执行到初始化位置的全局时得到当前存储值
  （零初始化全局为 0）。
- 静态物化约束：编译器只有在不改变上述可观察顺序语义时才能把初值放入 `.data`
  （例如能证明在该 global 初始化点之前没有可达的初始化表达式/调用读取它）；否则
  必须放 `.bss` 并由 module init 在源码顺序位置写入，即使初值是常量。
- block 级：对应内部 AST `define-var`；同一个 block 中直接出现的所有 `define` 名字对
  整个 block 预绑定（letrec scope），允许前向/互相引用；initializer 按声明位置、源码
  顺序执行；重复名字在同一 block 报错；可遮蔽外层绑定（不同 local-id）。
- `(define ((ptr S) p) ...)` 等复合类型头也合法；头部必须是两项 `(τ x)`。
- block 内不允许函数 `define`；函数只在模块顶层声明。

### 4.3 `lambda-ptr`

```scheme
(lambda-ptr p f)          ; 模块级声明糖
(lambda-ptr-ref f)        ; 表达式
(lambda-ptr-call target arg ...)
```

- `(lambda-ptr p f)` 等价于声明变量 `p`，类型为目标函数 `f` 的
  `(lambda-ptr (arg-types...) ret-type)`，初值为 `(lambda-ptr-ref f)`。
- `(lambda-ptr-ref f)` 中 `f` 必须是已声明的函数；结果类型由 `f` 签名决定。
- `(lambda-ptr-call target arg ...)` 的 `target` 是运行期表达式，类型必须是
  `(lambda-ptr (τ ...) ret)`；实参个数/类型严格匹配；结果类型为 `ret`。
- 同签名不同函数指针可互相赋值/传参/存储；不检查运行期空指针/arity（静态签名保证）。

### 4.4 局部绑定

- formals：函数参数，按签名顺序分配 local-id；参数本身在 entry 通过参数槽读取。
- `let`：顺序绑定，见 §5.4。
- block `define`：block letrec 绑定，见 §5.3/§4.2。
- 重复参数名、同 block 重复 define、同 let 重复名字报诊断；内层同名遮蔽合法，产生新
  local-id。

---

## 5. 表达式与核心形式

### 5.1 字面量与变量

```scheme
<integer>        ; 类型由上下文定型
#t | #f          ; bool
x                ; 读取局部/全局/导入变量
```

读变量类型为声明类型；变量读取、普通调用等按表达式求值。

### 5.2 调用

```scheme
(f arg ...)                     ; 直接调用静态函数 f
(lambda-ptr-call target arg ...) ; 间接调用 lambda-ptr 值
```

- 直接调用目标必须是函数声明/导入函数；参数个数/类型严格匹配签名。
- 实参按源码顺序从左到右依次求值一次；实参先落到 caller 临时位置/槽，再建帧/复制。
- 聚合实参按值复制到 callee 参数区；被调修改副本不影响调用者。
- 聚合返回通过 hidden sret 实现，调用者源级不可见；调用表达式结果类型为聚合类型值。
- `void` 函数调用可作为表达式（结果 void）；`never` 返回函数调用类型为 `never`。
- 可选尾调用：尾位置的直接/间接调用降为 `tailcall`/`tailcall-ptr`，语义不变。

### 5.3 block 与 `begin`

```scheme
(begin e ...)       ; 空 begin 为 void
```

- `begin`、函数体、`let` body、`when`/`while` body 都归一为 block。
- block 中直接出现的 `(define (τ x) [init])` 属于 block letrec 绑定；其节点类型为
  `void`，按源码位置执行 initializer。
- 非最后表达式在 discard 上下文求值：不要求其类型为 void，值丢弃；任何值/void/never
  类型均合法。
- 最后表达式按调用者上下文（值/丢弃/尾）处理；空 block 类型 `void`。
- 若某表达式类型为 `never`，该路径终止，运行期不再执行同 block 后续表达式；静态上后续
  表达式仍检查，但 lower 不再为其生成可达指令，该路径类型为 `never`。

### 5.4 顺序 `let`

```scheme
(let (((τ x) init) ...)
  body ...)
```

- 严格顺序绑定：第 i 个 `init` 只能看到前面 0..i-1 个绑定；同组内自引用/前向引用报
  unbound/未定义绑定。
- 每个绑定有独立 local-id，允许顺序遮蔽外层；绑定在 `init` 求值完成后对后续可见。
- `body ...` 是非空 block（至少一个表达式；若需 void 可写 `(begin)` 作为 body 项）。
- `let` 不是 lambda 糖，不分配闭包；`init` 类型为 `never` 时整个 `let` 路径类型为
  `never`。
- `let` 与 block `define` 的区别：`let` 顺序可见，block define 对整个 block 预绑定。

### 5.5 `if`

```scheme
(if test then else)
```

- 必须恰有 test/then/else 三支；test 类型必须为 `bool`，无隐式 truthiness。
- 只求值选中分支；结果类型为 `join(then-type, else-type)`：
  - 两臂同类型；`never` 吸收；`void` 不能与具体值类型 join；
  - 聚合要求类型完全相同。
- 缺省 else 不是合法语法；需要无值分支时显式写 `(begin)`。
- 语义为值上下文；丢弃上下文的 if 可不分配结果；尾上下文两臂各自终止。
- 常量 test 优化规则见 §12.3。

### 5.6 `when` / `while`

```scheme
(when test body ...)
(while test body ...)
```

- test 类型必须为 `bool`；body 是 block（可为空，空 body 为 void）。
- `when` 是单臂 guard 区域：test 为真时按 discard 上下文执行 body；整体类型通常为
  `void`；若 test 类型为 `never`，或 test 是字面量 `#t` 且 body 类型为 `never`，则
  整体类型为 `never`（与 `return`/不可达路径传播一致）。
- `while` 是循环区域：每次判断 test，为真时执行 body 并回到 test；整体类型：
  - 一般 `while` 为 `void`；
  - **test 是字面量 `#t` 的 `(while #t body ...)` 为 `never`**（没有可达的正常退出），
    可用于实现 `never` 返回函数/不返回循环；编译期仍校验 body。
  - test 是字面量 `#f` 时为 `void`，body 不可达，不生成运行期代码。
- 没有 `break`/`continue`；需要提前退出可用 `return` 或 bool 标志变量 + 条件。
- `when`/`while` 的 body 可含 block 级 `define`，规则同 §5.3。

### 5.7 `return`

```scheme
(return)        ; 仅 ret 为 void 的函数合法
(return e)      ; 非 void 函数；e 类型必须等于/兼容函数返回类型
```

- `return` 类型为 `never`；可在表达式子位置出现，出现后当前路径终止。
- `void` 函数不能用 `(return e)`；非 void 函数不能用 `(return)`。
- 聚合 `(return e)` 由 lower 复制到 hidden sret。
- 在尾位置直接写成 `(return (call ...))` / `(return (lambda-ptr-call ...))` 时降为尾调用；
  更一般尾位置规则见 §9.1。

### 5.8 `set!` 与 place 读

place 子语言：

```text
place ::= x
        | (field-ref place f)
        | (index-ref place i)
        | (deref p)
        | (deref raw τ p)
```

读写形式：

```scheme
(set! place e)       ; 写 place，结果 void
place                ; place 作为表达式即为读取（内部归一为 read）
(addr-of place)      ; 取 place 地址
```

规则：

- `(set! place e)` 固定求值顺序：**先求值 RHS `e`，再从左到右求值 place 中的基址/
  索引子表达式，最后写**；结果 `void`。
- 标量/指针/聚合 place 的读写作值语义；类型必须与 place 的类型完全相同（聚合按完整
  类型身份/元素+长度）；聚合赋值是整体字节复制。
- `field-ref`：
  - base 必须是 struct 类型的 place（不能直接是 typed pointer；指针先 `(deref p)`）；
  - `f` 必须解析为该 struct 的字段名；结果 place 类型为字段类型；
  - 字段不存在/重复/歧义报诊断。
- `index-ref`：
  - base 必须是 array 类型的 place；
  - index 表达式必须收口为 `b64`（无隐式转换，整数字面量可由上下文定型为 b64）；
  - 结果 place 类型为元素类型；不插入运行期越界检查，越界访问 UB。
- `deref`：
  - `(deref p)`：`p` 必须是 `(ptr τ)`，结果 place 类型为 `τ`；`τ` 必须可存储
    （因此 `(ptr void)` 不能普通 deref）；
  - `(deref raw τ p)`：`p` 必须是 `addr` 或 `(ptr σ)`，按显式 `τ` 解释同一地址；
    `τ` 必须可存储（`void`/`never` 非法）；这是显式逃生口，不进行隐式转换。
- `addr-of`：
  - 结果类型 `(ptr place-type)`；
  - 标量变量被取地址后由 storage-plan 放入帧槽；聚合本就在槽中；
  - 全局变量地址取全局槽地址；不能对临时/rvalue 取地址。
- 读聚合 place 是值复制到临时聚合槽；读标量 place 是 load；写聚合是复制/按槽 store。
- 语法中不存在 `(set! (τ x) e)`、3 参 `field-ref/index-ref`、`get-addr` 别名。

### 5.9 聚合构造

```scheme
(make S (f e) ...)       ; nominal struct 构造
(make-zero T)            ; struct/array 全零
(array-of τ e ...)       ; 数组构造
```

- `(make S (f e) ...)`：
  - `S` 是已声明的 struct 类型名；
  - 字段必须恰好覆盖 `S` 的所有字段一次，不能缺失/重复/未知；
  - 字段表达式按书写顺序严格从左到右求值；实现先在临时聚合槽清零整个 `S`，再按
    书写顺序求值并写入字段（padding 亦为零，确定性）；
  - 每个字段表达式类型必须等于声明字段类型。
- `(make-zero T)`：`T` 必须是 struct/array；所有字节（含 padding）清零。
- `(array-of τ e ...)`：
  - 所有 `e` 按书写顺序求值，每个类型必须等于 `τ`；
  - 长度 `n = 元素个数`，`n >= 1`；结果类型 `(array τ n)`。
- 聚合值可被 `let` 绑定/赋值/传参/返回；不参与寄存器分配；每次复制包括 padding
  （源值原样）；`make`/`make-zero` 产生确定性零 padding。

### 5.10 类型转换原语

```scheme
(truncate τ e)
(zext τ e)
(sext τ e)
(bitcast τ e)
```

`τ` 为类型实参（不是表达式），`e` 为表达式；不自动插入任何隐式转换：

- `truncate`：源必须是整数类型，目标必须是整数类型且目标位宽 <= 源位宽；结果为目标
  类型低位截断（小于源宽度时按目标宽度截断；同宽度允许用作同宽位模式重解释，语义
  等价 bitcast 但保持整数域）。
- `zext`：源必须是无符号整数 `b*` 或 `bool`；目标为更宽整数类型（目标位宽 > 源
  位宽）；结果零扩展。
- `sext`：源必须是有符号整数 `s*`；目标为更宽有符号或无符号整数类型（目标位宽 >
  源位宽）；结果按源符号位扩展后写入目标位宽表示。
- `bitcast`：源/目标必须同宽（1/2/4/8B）：允许整数↔整数、`bool -> b8`、
  `addr`/`(ptr τ)`/`lambda-ptr` 与 64-bit 整数/指针互转（含不同 pointee 的等宽
  `(ptr A) <-> (ptr B)`）；保留 bit 模式；不允许聚合 bitcast。禁止 `b8 -> bool`
  位重解释（会破坏 bool 0/1 规范）；需要转换时用显式比较 `(!= x 0)` 得到 bool。
- 其他类型/宽度组合报类型诊断。

### 5.11 指针与地址原语

```scheme
(ptr-null)
(ptr-null? p)
(ptr-add p n)
(ptr-sub p n)
(ptr-diff a b)
```

- `(ptr-null)`：结果类型固定为 `addr`，值 0；要得到 typed null 用
  `(bitcast (ptr τ) (ptr-null))`。
- `(ptr-null? p)`：`p` 为 `addr` 或任意 `(ptr τ)`；结果 `bool`（地址值是否为 0）。
- `(ptr-add p n)` / `(ptr-sub p n)`：
  - `p` 类型为 `addr` 或 `(ptr σ)`；`n` 收口为 `b64`；
  - 按**字节**加减地址；结果类型保留 `p` 的原始类型（`addr` 或 `(ptr σ)`）；
  - 不做越界/生命周期检查，非对齐结果由后续访问决定 UB。
- `(ptr-diff a b)`：`a`、`b` 类型必须同为 `addr` 或同类型 `(ptr σ)`；结果 `s64`，
  为两地址字节差（a - b）；不同指针类型/addr 混用报诊断。
- 地址算术不自动乘以元素 size；按元素移动需显式乘 `stride`。
- 无隐式指针↔整数/`addr`↔`(ptr τ)` 转换。

### 5.12 直接内存访问

```scheme
(load τ p off)
(store τ p off v)
```

- `τ` 必须是 scalar/raw 类型：整数、`bool`、`addr`、`(ptr σ)`、`lambda-ptr`；
  不允许聚合类型（聚合用 place 读/写/复制）。
- `p` 必须是 `addr` 或 `(ptr σ)`；若 `p` 是 `(ptr σ)`，要求 `τ` 与 `σ` 完全相同；
  若 `p` 是 `addr`，`τ` 是该 raw 访问的显式解释类型。
- `off` 是 `b64` 表达式；按字节加到地址上；理想情况下 off 为编译期立即数；若为动态
  表达式，lower 先计算地址，Core/LIR 最终只保留立即数 offset 的 load/store。
- `(store τ p off v)`：`v` 类型必须等于 `τ`，结果 `void`；求值顺序：`p`、`off`、`v`
  从左到右（若语法顺序为 p off v），然后写。
- 访问地址必须是 `τ` 的自然对齐；非对齐/越界为 UB；无运行期检查。
- 读未初始化内存返回当前存储位模式（`load bool` 例外：若读到的字节不是 0/1，
  将该值作为 bool 使用为 UB）。
- 不能用于聚合整体复制；聚合走 place/值复制。

### 5.13 编译期查询

```scheme
(sizeof τ)
(alignof τ)
(offsetof S f)
(array-bytes τ)
```

- 参数是类型/字段语法，不是运行期表达式；结果是编译期常量 `b64`。
- `sizeof τ`：`τ` 的字节大小（含 struct padding/array stride）。
- `alignof τ`：`τ` 的对齐字节数。
- `offsetof S f`：struct 字段 `f` 的字节偏移；`S` 必须是已声明的 struct，
  `f` 必须存在。
- `array-bytes τ`：`τ` 必须是 `(array E n)`；结果 `n * stride(E)`（即数组总字节数）。
- 这些查询在 check/optimize 阶段求值或折叠为立即数；不产生运行期调用。

### 5.14 算术、位、比较与布尔原语

```scheme
;; 整数算术/位
+ - * / rem neg band bor bxor bnot
shl shr sar

;; 比较
= != < <= > >=

;; 布尔
land lor lnot
```

规则：

- `+ * band bor bxor`：`fold-left`，arity `2..#f`；所有操作数必须是相同整数类型，
  结果同型；左结合；无零元/一元 form（一元用 `neg`/`bnot`）。
- `- / rem`：`fold-left`，arity `2..#f`；同型整数，左结合。
- `neg` / `bnot`：固定一元，整数同型；`neg` 按目标宽度回绕。
- `shl/shr/sar`：固定二元；**左右操作数同型、结果同型**（不引入 b64 右操作数特例）；
  移位计数取目标宽度低位掩码（宽度 w 时 count = n & (w-1)）；`shr` 逻辑右移；`sar`
  按类型分派：对 `s*` 做算术右移，对 `b*` 做逻辑右移（高位补 0）。所有整数移位都
  有确定语义，不是 UB；优化器按掩码后的计数折叠。
- `/` 与 `rem`：操作数同型；有符号按补码向零截断商、余数符号随被除数；无符号按
  无符号除法；`b*`/`s*` 按类型分派。除数为 0 为 UB；编译期可证明的常量除零报诊断，
  optimize 不折叠除零；最小值/-1 按硬件结果回绕（不 trap）。
- `=`：`all-equal`，arity `2..#f`；相邻相等链；操作数必须同型整数；结果 `bool`。
- `!=`：固定二元；同型整数；结果 `bool`。
- `< <= > >=`：`chain`，arity `2..#f`；所有操作数必须同型整数；结果 `bool`；展开为
  相邻比较的 `land`，**所有操作数严格从左到右求值一次，不短路**。
- `land/lor`：arity `2..#f`；所有操作数 `bool`；结果 `bool`；严格左结合不短路。
- `lnot`：固定一元；`bool` -> `bool`。
- 比较只支持整数同型；`bool` 相等用 `(if a b (lnot b))` 或逻辑展开；地址/指针比较
  用 `ptr-null?`/`ptr-diff`/先 `bitcast`。
- 所有原语实参严格从左到右求值一次；无隐式宽度/符号提升。

---

## 6. Inline `asm`

### 6.1 表面语法

```scheme
(asm
  (bind ((in x a)
         (in base p)
         (temp t (b64))
         (inout y r)
         (out z o)))
  (effects :memory-write :trap)
  (fixed-reg t x31)
  (add t a 1)
  (store 8 p 0 t))
```

- `bind` 条目：
  - `(in rt-var asm-name)`
  - `(out rt-var asm-name)`
  - `(inout rt-var asm-name)`
  - `(temp asm-name (τ))`
- `rt-var` 必须是当前可见的标量变量绑定（局部/全局/导入），类型可寄存器表示；
  聚合变量/slot/取地址变量/常量不能作为 in/out/inout 绑定（诊断）。
- `temp` 必须有显式类型；`temp` 是 asm 内部新建的临时 vreg。
- `asm-name` 只在当前 asm 内有效，不能重名/遮蔽，不能与物理寄存器名/ABI 别名同名
  （`x0/zero` 作为常量零例外）。
- `fixed-reg` 语法 `(fixed-reg asm-name preg)`；只允许钉 `temp`；`preg` 为 GPR
  `x1..x31`（别名规范化）；`x0` 不可钉；同一 asm 不得重复钉同一寄存器和同一 temp。
- `effects` 可写零个或多个 token：
  ```text
  :memory-read :memory-write :memory :trap :csr-read :csr-write :csr
  ```
  `:memory` = 读+写，`:csr` = 读+写；未知 token 报 `unknown asm effect`。
- 其余条目是 raw 指令 `(op operand ...)`；操作数只能是 asm-name、汇编立即数、
  CSR 名、或 `x0`；物理寄存器只能出现在 `fixed-reg`。
- raw 指令保持 native 顺序，原样交外部汇编器；asm 是直线块，禁止 label/branch/jump/
  call/ret/mret/sret 以及 `la` 伪指令。支持 GPR、A 扩展（AMO/LR/SC）、Zicsr、
  `fence/fence.i/ecall/ebreak`；结构化 `(load size base off dst)` /
  `(store size base off src)` 的 size ∈ `{1,2,4,8}`，且 analyzer 校验 `dst`/`src`
  绑定声明的类型字节宽度等于 size（如 `load 8` 只能写入 8B 类型）。
- asm 表达式类型 = 第一个 `out`/`inout` 绑定的变量类型；没有则 `void`；多个
  out/inout 时结果取第一个（所有绑定仍参与读写）。
- `in/out/inout` 变量直接复用其 vreg，不做边界复制；全局变量由 lower 在 asm 前/后
  生成显式 global-load/store。`in` 输入值必须满足声明类型的规范表示；`out/inout`
  写回后必须留下声明类型的规范 64-bit 表示（bool 0/1、窄整数规范化），否则 UB；
  后端展开不插入隐式转换。
- 分析阶段从 raw 指令计算 reads/writes 并校验方向、effects 覆盖、fixed 约束；
  liveness/interference 对所有 asm vreg 建 clique；fixed 不可 spill；spill 绑定由
  后端在 pcode 中通过 phome/固定寄存器读写展开（fixed 冲突导致无可用寄存器时诊断）。
- 不在 asm 前后生成隐式复制指令；不支持聚合/全局槽/取地址变量的 asm 绑定；
  不支持 asm 内控制流。

---

## 7. 默认语法模块宏

默认语法模块 `#%rt-default-syntax` 提供：

```scheme
cond
unless

;; 便利宏（纯语法糖）
ptr-field ptr-index
addr-field addr-index
set-field! set-index!
null-ptr ptr->addr addr->ptr
and or
dotimes for-range
letrec
```

宏只做语法展开，不做常量求值/类型判断；常量分支优化由 optimize/lower 统一完成。

### 7.1 `unless`

```scheme
(unless test body ...)
=>
(when (lnot test) body ...)
```

`test` 必须为 `bool`；结果 `void`；body 作为 block 处理。

### 7.2 `cond`

语法：

```scheme
(cond)                                  ; -> (begin), void
(cond [test expr ...] ...)
(cond [test => receiver] ...)
(cond [test] ...)
(cond ... [else expr ...])
```

规则：

- `else` 与 `=>` 是 cond 保留关键字，不能用作 rt 值绑定名（形参、let、block define、
  function/global/lambda-ptr 变量）。
- `else` 只能作为最后一个 clause；`else` 后不能再有 clause；`else` 不能与 `=>` 连用；
  `else` body 必须非空；否则宏展开诊断（带 srcloc）。
- 普通 clause `(cond [test e ...] rest ...)` 展开为：
  ```scheme
  (if test (begin e ...) (cond rest ...))
  ```
- `[test]` 单表达式 clause：test 只求值一次，结果为 bool；用 hygiene 临时变量：
  ```scheme
  (let (((bool cond-tmp) test))
    (if cond-tmp cond-tmp (cond rest ...)))
  ```
- `[test => receiver]`：
  - test 只求值一次；仅当 test 为真时求值/调用 receiver；
  - 展开为：
    ```scheme
    (let (((bool cond-tmp) test))
      (if cond-tmp (lambda-ptr-call receiver cond-tmp) (cond rest ...)))
    ```
  - `receiver` 必须为 `(lambda-ptr (bool) T)`；传给它的是已经求值一次的 bool 值；
    结果类型 `T` 与其余分支 join。
- 省略 `else` 时，隐式剩余分支为 `(begin)`（void）。因此在值上下文中最后没有 `else`
  的 `cond` 只有在所有分支都能 join 到 `void` 时才合法；需要值结果必须写 `else` 或
  保证所有路径终止/never。
- `cond` 展开后的临时变量必须是新鲜 hygiene 名字，不捕获用户绑定。
- `cond` 的 test 必须为 `bool`（由展开后的 `if` 检查）；无隐式 truthiness。
- `cond` 的 clause 从左到右惰性求值：只求值到第一个为真的 test，对应 body 才执行。
- `[test]` / `=>` 的 test 严格只求值一次；普通 clause 的 test 由 `if` 自然求值一次。
- `cond` 不进入核心 AST：parse/check/storage/lower/后端不需要认识 `cond`，只认识展开
  后的核心形式。

### 7.3 便利宏（纯语法糖）

便利宏同样只做语法展开，必须完全展开为既有核心形式，不进入 parse/check 的 AST；
关闭默认语法模块注入时不可用。

| 宏 | 展开 | 说明 |
|---|---|---|
| `(ptr-field p f)` | `(field-ref (deref p) f)` | 返回 `p : (ptr S)` 指向结构体字段的 place；单层解引用 |
| `(ptr-index p i)` | `(index-ref (deref p) i)` | 返回 `p : (ptr (array τ n))` 指向元素的 place；`i` 仍须收口为 `b64` |
| `(addr-field place f)` | `(addr-of (field-ref place f))` | 取结构体字段地址，结果 `(ptr field-type)` |
| `(addr-index place i)` | `(addr-of (index-ref place i))` | 取数组元素地址，结果 `(ptr elem-type)` |
| `(set-field! place f v)` | `(set! (field-ref place f) v)` | 写字段；求值顺序与 `set!` 相同：先 `v`，再 place 子表达式 |
| `(set-index! place i v)` | `(set! (index-ref place i) v)` | 写数组元素；求值顺序同上 |
| `(null-ptr τ)` | `(bitcast (ptr τ) (ptr-null))` | 构造 `(ptr τ)` 空指针；`τ` 可为嵌套指针类型 |
| `(ptr->addr p)` | `(bitcast addr p)` | 8B pointer 转裸地址 |
| `(addr->ptr τ a)` | `(bitcast (ptr τ) a)` | 裸地址显式转 `(ptr τ)`；`τ` 可为嵌套指针类型 |
| `(and)` / `(and e ...)` | `()`→`#t`；`(e)`→`(if e #t #f)`；`(e1 e2 ...)`→`(if e1 (and e2 ...) #f)` | 短路 `bool` 宏；所有操作数静态检查为 `bool`，从左到右只求值必要分支，结果 `bool` |
| `(or)` / `(or e ...)` | `()`→`#f`；`(e)`→`(if e #t #f)`；`(e1 e2 ...)`→`(if e1 #t (or e2 ...))` | 短路 `bool` 宏；规则同 `and` |
| `(dotimes ((τ i) n) body ...)` | `(let (((τ limit) n) ((τ i) 0)) (while (< i limit) body ... (set! i (+ i 1))))` | `i` 从 0 到 `n-1`；`τ` 必须是整数标量类型，`n` 类型为 `τ`；结果 `void` |
| `(for-range ((τ i) start limit) body ...)` | `(let (((τ start-v) start) ((τ limit-v) limit) ((τ i) start-v)) (while (< i limit-v) body ... (set! i (+ i 1))))` | `i` 从 `start` 到 `limit-1`；`start`/`limit` 求值一次且顺序为 `start` 后 `limit`；结果 `void` |
| `(letrec (((τ x) init) ...) body body* ...)` | `(begin (define (τ x) init) ... body body* ...)` | 局部 letrec 绑定语法糖；`body` 非空；绑定名在整个块预绑定，init 按源码顺序执行，可遮蔽外层 |

规则：

- `ptr-field` / `ptr-index` 是**单步**宏，不自动推断多级指针层级；多级指针显式组合，
  例如 `(ptr-field (deref pp) f)` 展开为 `(field-ref (deref (deref pp)) f)`。
- `set-field!` / `set-index!` 展开就是核心 `set!`，不得改变求值顺序。
- `null-ptr` / `ptr->addr` / `addr->ptr` 的合法性与宽度检查由 `bitcast` 规则决定
  （8B 等宽；聚合 bitcast 仍禁止）。
- `and` / `or` 是默认语法模块的短路宏，与核心严格原语 `land` / `lor` 并存：
  `land` / `lor` 仍按从左到右求值全部操作数且不短路；`and` / `or` 只求值必要分支，
  但所有操作数仍必须静态通过 `bool` 类型检查（未执行分支也会检查类型）。
- `dotimes` / `for-range` 中的 `τ` 必须是整数标量类型（`b*`/`s*`），绑定初值、比较、
  自增均按 `τ` 收口；上界/起点表达式只求值一次，循环体按 `while` discard 语义执行，
  结果 `void`；不提供 `break`/`continue`。宏引入的临时变量必须使用 hygiene，不能捕获
  用户的同名变量。窄整数类型可能因回绕导致循环不终止，调用者应选择足够宽的整数类型。
- `letrec` 展开为表达式内 `begin` + 直接 `define`；模块顶层的互递归/前向引用仍直接
  使用模块 `define`。
- 所有便利宏的参数只出现一次或通过核心形式求值，宏本身不得复制带副作用表达式或
  引入临时运行时 helper；临时标识符（如需）必须使用 hygiene 生成。

---

## 8. 求值顺序与副作用边界

统一严格从左到右求值一次：

- `block`/`begin` 各项顺序；`let` 绑定 init 顺序；`make` 字段书写顺序；`array-of`
  元素顺序；函数/lambda-ptr 调用实参顺序；所有原语实参顺序（`land/lor`、比较链也不
  短路）；`asm` 作为一条表达式在其位置求值一次。
- `if` 只求值选中分支；`when` 仅 test 为真时执行 body；`while` 每次为真执行 body。
- `set!`：先求值 RHS，再从左到右求值 place 子表达式，最后写。
- `load`/`store`：按源码参数从左到右求值（`load` 为 p、off；`store` 为 p、off、v）。
- `make`/`make-zero` 结果构造对源级无可观察副作用；`make` 字段表达式按书写顺序求值。
- 编译器不跨越 call/asm/global store/place 写重排内存访问；v1 中所有 inline asm
  都是保守的内存/副作用/调度边界；`effects` 用于校验/记录覆盖，不用来允许 DCE、
  重排或跨 asm 传播。
- `land`/`lor` 核心原语严格求值全部操作数、不短路；需要短路布尔运算用默认语法
  模块的 `and`/`or` 宏，或显式 `if`/`when`。

---

## 9. 尾位置与控制流优化

### 9.1 尾位置

函数的尾位置递归定义：

- 函数 body block 的最后表达式；
- `(return e)` 的 `e`；
- `let` body 的最后表达式；
- `begin`/block 的最后表达式；
- `if` 的两个分支均在尾位置时；
- 不在 `when`/`while` body 内自动成为尾位置（它们需要返回循环/继续执行）。

尾位置的直接调用/`lambda-ptr-call` 降为 `tailcall`/`tailcall-ptr`；聚合返回尾调用转发
当前 hidden sret 指针。非尾调用正常 `call` + 返回。

### 9.2 不可达与 `never`

- `return`、`never` 函数调用、`(while #t ...)` 类型为 `never`；
- `never` 路径终止当前 block，后续表达式不生成运行期指令；
- `if` 两支都 `never` 时整体 `never`；一臂 `never` 时 join 为另一臂类型；
- lower 结束统一 prune 不可达 block，保持 block/vreg/slot id dense 且确定。

### 9.3 常量 test 优化契约

- 宏只展开语法；常量判断不在宏内。
- frontend optimize：纯常量折叠 + 不可变 let 常量传播，把可证明的 bool test 变成
  literal `#t/#f`；不折叠 call/asm/load/store/set!/可能除零/未知字段/有副作用表达式。
- lower：
  - `if` 的 test 是 literal `#t`：只生成到 then 的无条件 jump；else 不生成可达边；
  - `if` 的 test 是 literal `#f`：只生成到 else 的无条件 jump；then 不可达；
  - `when` literal test：`#t` 直线执行 body，`#f` 跳过 body；
  - `while` literal test：`#f` 直接到 exit；`#t` 保留循环体（无退出分支，类型 `never`）。
- 所有未选中的分支块在函数 lower 结束的不可达块 prune 中删除；不生成条件 branch 指令。
- 因此全常量 `cond` 展开后不产生条件分支，只保留选中路径的直线代码。
- 常量 test 优化不得改变惰性求值/副作用顺序：只对可证明常量的 test 生效，未选中分支
  的表达式不因优化被求值。

---

## 10. 语义检查、未定义行为与诊断

### 10.1 编译期必须诊断

- reader：非法括号/注释/转义/非整数数值/quote 等不支持语法。
- 模块：未知模块路径/导出、协议 spec 不支持、冲突导入/导出、phase 不匹配、重复定义、
  非法 `replace`、顶层表达式、重复参数/字段/绑定。
- 类型：隐式转换、操作数类型不匹配、literal 越界、返回类型不匹配、if 分支不 join、
  void 误用、未知类型/struct/字段、非法布局/递归、非法聚合构造。
- place/内存：非 place 表达式赋值、field/index/deref 类型错误、index 非 b64、非法转换/
  load/store 类型组合、非聚合 make-zero、array-of 类型/长度错误、常量越界/除零。
- asm：未知 effects、非法绑定/fixed/preg、方向错误、物理寄存器出现在 raw 指令、
  控制流/la、非法 load/store size、temp 读前未定义等。
- 语法/展开：`cond`/`unless` 形状、else 位置/重复/空 body、`=>` receiver 类型。
- 所有用户错误以结构化 diagnostic 返回（含 `srcloc`/origin）；只有 driver/CLI 边界转
  异常；pass 不抛用户错误异常。

### 10.2 明确 UB / 无自动检查

- 运行期除零/`rem` 除零、运行时越界数组索引、非对齐/越界指针访问、释放后/悬垂访问、
  未初始化局部读取、错误的 raw bitcast 解释、asm 误用固定角色寄存器等为 UB。
- 编译器不插入 alloc/safepoint/GC/trap/自动溢出/越界/定值检查；rt 不提供默认库
  函数，显式 runtime fatal/trap 只能由用户 asm 或平台 adapter 触发。
- 整数溢出按宽度回绕（不是 UB）；移位计数按宽度掩码（不是 UB）。
- 对齐的自然访问由用户/代码保证；`load/store` 自然对齐；聚合字段按布局自然对齐。

---

## 11. 明确边界（v1 不做）

- closure、捕获、匿名 `lambda`、`apply`、`case-lambda`、一等函数（只有 `lambda-ptr`）；
- GC、异常、continuation/prompt/winder/mark、多返回值（用聚合/out 指针）；
- `char/string/bytes/vector/val` 核心类型及高层 literal、foreign/object 原语；
- 浮点/向量寄存器、原子语言原语、多线程/并发内存模型（单 hart 顺序一致）；
- 隐式数值提升/截断/符号转换、隐式 truthiness、隐式聚合↔指针转换；
- 自动除零/溢出/越界/定值/空指针检查；
- 独立 `asm`/`layout` 模块类型（asm 只做 inline asm；boot 由编译器生成）；
- `layout-bind`/`layout-*` 外部布局地址系统（v1 仅保留 `sizeof/alignof/offsetof/
  array-bytes` 查询；若链接需要再作为独立协议扩展）；
- 动态模块加载/运行期模块系统；分离编译链接优化。

---

## 12. 语法冻结确认表

| 项 | v1 冻结决定 |
|---|---|
| struct 类型引用 | 类型位置写裸名 `S`（声明统一为 `(struct S ...)`） |
| place / 读名 | `(field-ref place f)`、`(index-ref place i)`、`(deref p)`、`(deref raw τ p)`、`(addr-of place)`；`(set! place e)` |
| lambda-ptr | `(lambda-ptr-ref f)` 表达式；模块级 `(lambda-ptr p f)` 声明糖；`(lambda-ptr-call target ...)` |
| struct 对齐/空洞 | `(struct S (align N) ((τ f) ... (τ) ...))`；`align` 可选；无名项 `(τ)` 是 padding 字段，不产生 field-id |
| define init | `(define (τ x) [init])` 可省略 init，语义见 §4.2 |
| ptr-null | `(ptr-null)` 固定返回 `addr` 0；typed null 用 `bitcast` |
| 移位 | `shl/shr/sar` 左右同型、结果同型；计数按目标宽度掩码 |
| cond | 默认语法模块宏，不进核心 AST；展开到核心 `if/let/begin/lambda-ptr-call`；全常量 test 由 optimize/lower 变无条件 jump + 不可达裁剪 |
| 便利宏 | 默认语法模块提供的纯语法糖（§7.3）：`ptr-field`/`ptr-index`/`addr-field`/`addr-index`/`set-field!`/`set-index!`/`null-ptr`/`ptr->addr`/`addr->ptr`/`and`/`or`/`dotimes`/`for-range`/`letrec`；单步指针宏与显式 `deref` 可组合成多级指针访问；`and`/`or` 是短路宏，`land`/`lor` 仍是严格原语 |
| 核心控制形式 | `if/when/while/begin/let/define-var/set!/return/call/lambda-ptr-call` |
| 核心类型 | 整数/bool/void/never/addr/ptr/array/lambda-ptr/nominal struct；不含高层类型；`(ptr void)` 合法但 void place 取/存非法 |
| 模块协议 | require/provide 支持 Racket 风格任意嵌套（prefix-in/only-in/except-in/rename-in/combine-in、prefix-out/except-out/rename-out/combine-out）；禁止隐式遮蔽，显式遮蔽只用 `replace` |
| 简写写法 | 完整 `(module <path> rt ...)` 与裸符号 `rt` 文件头标记两种写法等价 |

---

## 13. 验收基线（语法层）

后续实现必须提供以下语法级测试：

- reader/模块/协议正负例：路径归一、默认语法注入、provide/require 投影、replace、
  重复定义、顶层表达式拒绝、quote/高层 literal 拒绝；
- 类型/字面量：ivar 统一定型、范围检查、无隐式转换、bool 条件、never/void、数组/struct
  布局与 by-value 递归拒绝；
- 控制/绑定：顺序 let、block define-var letrec、return/never、if join、while 常量 test、
  尾位置分类、不可达裁剪；
- place/聚合：field/index/deref/addr-of、读写求值顺序、嵌套 struct、整体复制、make/
  make-zero/array-of、sret 返回/参数值语义；
- 内存/指针/转换：ptr-add/sub/diff/null、load/store 对齐/类型/ offset、truncate/zext/
  sext/bitcast 正负例、sizeof/alignof/offsetof/array-bytes golden；
- 原语：可变参数 fold/chain/all-equal、严格左到右求值不短路、除零/移位边界；
- asm：bind/in/out/inout/temp/fixed/effects 正负例、控制流/la 拒绝、spill 场景；
- cond/unless 宏：所有 clause 形态、else 规则、=> 类型/惰性求值、hygiene、常量 cond
  优化后 LIR/asm 无条件 branch（golden）；
- 便利宏：`ptr-field`/`ptr-index`/`addr-field`/`addr-index`/`set-field!`/`set-index!`/
  `null-ptr`/`ptr->addr`/`addr->ptr`/`and`/`or`/`dotimes`/`for-range`/`letrec` 的正负例、
  hygiene、求值顺序继承、短路语义、单次求值边界、多级指针组合与单步展开边界；
- 确定性：相同输入各 pass 输出/诊断顺序/dense id/标签/镜像字节一致；不同 hash seed
  下命令结果不变。

---

> 本文冻结后，后续 `design/rt-flow.md` 必须能逐项引用本文的语法/类型/语义规则，
> 不得重新发明表面形式或静默扩展；如需变更语法，先修改本文并更新验收基线。
