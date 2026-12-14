# rt syntax：`#%` 求值形式、literal 与 cond 常量分支

> 状态：设计记录，作为 rt consumer 的实现检查表。
> 本文定 **reader 输出 -> s-exp 求值模型 -> rt core-expr** 的边界；
> 不改通用 expander，也不把 language literal 变成宏。
>
> 结论先行：
>
> 1. reader 的目标是**消除不统一的 surface 表示**：`"..."`、`#\...`、`#x...`、
>    `#(...)`、`#u8(...)`、`'...` 都不进入核心；核心只有 symbol / integer /
>    boolean / nil / pair 组成的 s-exp。
> 2. `#%utf8` / `#%string` / `#%bytes` / `#%vector` 是**显式的
>    编译器求值形式**，不是宏。编译器求值 `#%...` 形式，结果是原子
>    （char / string / bytevector / vector）。quote/quasiquote/unquote
>    不是 rt 语法，不进入 reader，也没有 `#%quote` 求值形式；遇到 `'()`
>    等 quote 写法就是 rt 语法错误。
> 3. 语言相关的是“表面 token 怎样解释成 `#%...` 的 payload”；求值成原子之后，
>    下游只看到统一的核心值。
> 4. `rt-syntax` 只放真正的语言语法糖，目前只有 `cond`；宏用 **Racket 宿主过程**
>    写，不用 rt/Scheme 宏语言。
> 5. `cond` 常量变跳转不是 `cond` 宏的功能，而是 rt 后端的通用 `if` 常量分支消除：
>    `cond -> if`，optimize 折叠纯常量 test，flow 把 constant `if` 变成 `jump`，
>    CFG 删除不可达块。

---

## 1. 分层与负责范围

```text
text
  -> language reader             surface token -> core s-exp
  -> generic expander           source macros only; `#%...` opaque
  -> core evaluator             `#%...` -> atom
  -> rt parser                  atom + rt 语言形式 -> core-expr
  -> rt typecheck               core-expr -> typed core-expr
  -> rt optimize                纯常量折叠
  -> rt flow                    typed core-expr -> flow blocks
  -> rt core-cfg                reachability / prune
  -> lower / BIR / backend
```

各层职责：

| 层 | 负责 | 不负责 |
|---|---|---|
| language reader | surface -> core s-exp；消除 `"` / `#` / `#x` 等写法；注入 `(require rt-syntax)` | 语言类型、literal 的最终表示 |
| generic expander | 展开真正的宏（目前 rt 只有 `cond`） | 认识 `#%utf8` / `#%bytes` / `#%vector` |
| core evaluator | 求值 `#%...` 形式，产生原子 | 宏展开、类型推断 |
| `rt parser` | 原子 + rt 语言形式 -> core-expr | 宏展开、类型推断 |
| `rt typecheck` | 给 literal / vector literal 定类型 | 选择 rodata 或运行时构造 |
| `rt optimize` | 纯常量表达式折叠 | 分支裁剪 |
| `rt flow` | 常量 `if` -> `jump` | 删除不可达块 |
| `rt core-cfg` | 删除不可达块 | 重新排序块 |

关键规则：

- **核心是 s-exp 求值模型。** reader 不保留 `"..."` / `#\...` / `#x...` /
  `#(...)` 这类不统一写法；它们都变成普通 atom 或 `#%...` 求值形式。
- **`#%...` 是编译器求值形式，不是宏。** expander 不解释它们；
  core evaluator 把它们求值成原子。
- **`#%` 是保留命名空间。** binder/declare 必须拒绝用户把 `#%...` 绑定成普通变量。
- **语言相关的是 payload 解释。** 例如 `#\wow` 为什么是 `wow`、`wow` 是否合法，
  由语言决定；求值之后下游只看到统一原子。
- **求值不引入隐式转换。** 不做 char -> integer、string -> array 之类的偷换。

---

## 2. `#%...` 编译器求值形式

### 2.1 形状

reader 输出的是普通 core s-exp；`#%...` 只是带保留头的 list，不是特殊 atom，
也不是宏。编译器求值这些形式后得到原子：

```scheme
(#%utf8 spec)     ; -> char atom；spec : symbol | integer
(#%string b ...)  ; -> string atom；b : exact-integer 0..255
(#%bytes b ...)   ; -> bytevector atom；b : exact-integer 0..255
(#%vector e ...)  ; -> vector atom；e 先求值
```

quote / quasiquote / unquote / unquote-splicing **不是** `#%...` 求值形式，
也不属于 rt reader 的表面语法。`'x`、`'()`、`` `x ``、`,x` 是 rt 不支持的语法；
reader 直接报语法错误，不会产生 `(#%quote ...)`。

不进入核心的 surface 写法：

```scheme
"abc"   -> (#%string ...) 或 (#%bytes ...)
#\A     -> (#%utf8 A)
#\wow   -> (#%utf8 wow)
#(1 2)  -> (#%vector 1 2)
#u8(1 2)-> (#%bytes 1 2)
#x10    -> 16              ; 十六进制整数直接变成 integer atom
#t/#f   -> #t/#f           ; boolean atom
```

`'x` / `'()` 等 quote 形式不是 rt 语法，reader 直接报错。

char 的 payload 不是强制的数字码点：reader **不调用 `char->integer`**。
它保留 tokenizer 给出的 surface 名或已编码值，例如：

```scheme
#\A    -> (#%utf8 A)
#\wow  -> (#%utf8 wow)
#\x41  -> (#%utf8 65)   ; tokenizer 自己决定先编码时
```

char 名字是否合法、`wow` 表示什么，由语言层决定；求值 `#%utf8` 之后，下游只看到
统一的 char atom。reader 只负责把 surface 形状变成 core s-exp。

rt 没有 quote 语法，也不定义“自求值 datum 的外层 quote 消去”规则；
`'()`、`'5` 等都是不受支持的语法并直接报错。

### 2.2 string 与 bytes 必须分开

当前 reader 参考模型把 `"abc"` 和 `#u8(97 98 99)` 都变成 `#%bytes`。
rt 是静态强类型语言，这会让 **immutable string** 和 **mutable bytevector**
在核心层不可区分。建议定为：

```scheme
"abc"      -> (#%string 97 98 99)
#u8(1 2)   -> (#%bytes 1 2)
#\A        -> (#%utf8 A)
#\wow      -> (#%utf8 wow)
#(1 2)     -> (#%vector 1 2)
```

对应 reader 的 `reader-spec` 需要增加/区分 string-head 与 bytes-head：

```scheme
(reader-spec rt
  ...
  '#%utf8     ; char
  '#%string   ; string
  '#%bytes    ; bytevector
  '#%vector)
```

如果决定让 rt 的 string 就是 bytevector，也必须明确写出这个决定，不能靠
reader 合并来隐式表达。

### 2.3 srcloc

`#%...` 形式的 srcloc 来自原 surface token：

- `#\A` 的 `(#%utf8 A)` 继承 `#\A` 的 loc；
- `#\wow` 的 `(#%utf8 wow)` 继承 `#\wow` 的 loc；
- `"abc"` 的 `(#%string ...)` 继承字符串 token 的 loc；
- namespace 保留头和新 list spine 都由 reader 生成，loc 不丢。

---

## 3. 求值后的 atom 与类型

### 3.1 原子 literal

`#%...` 求值结果进入 core-expr 时是 atom/literal：

```scheme
(literal-expr type datum)
;; datum = integer | boolean | char-spec | string-bytes | bytevector-bytes
```

核心求值器 / rt parser 对应关系：

| surface | atom/AST | 类型 |
|---|---|---|
| integer（含 `#x10`） | `(literal-expr <fresh bnum> n)` | 类型检查收口 |
| `#t` / `#f` | `(literal-expr bool #t/#f)` | `bool` |
| `nil` | `(literal-expr <nil-type> 'nil)` | 核心 nil |
| `(#%utf8 spec)` | `(literal-expr char spec)` | `char` |
| `(#%string b ...)` | `(literal-expr string bytes)` | `string` / `utf-string` |
| `(#%bytes b ...)` | `(literal-expr bytevector bytes)` | `bytevector` |

quote/quasiquote 不进入核心求值器；语言核心遇到的只是普通的不受支持语法。

说明：

- `#x10` 不产生 `#%` 形式；reader 直接给出 integer atom。
- `char` / `string` / `bytevector` 目前不在旧 rt v1 的类型域里，需要类型层新增；
  但求值后的节点形状可以先固定。
- string 是 immutable；bytevector 是 mutable。literal 的 mutability 由类型/对象
  flags 决定，不由求值器猜。
- integer literal 仍由 typecheck 的整数属性变量收口，保持旧行为。

### 3.2 vector literal

vector 元素是表达式，所以不能都当静态 datum：

```scheme
(vector-literal-expr type elems)
;; elems : (listof core-expr)
```

类型为 `(vector τ n)`，`n = (length elems)`，所有元素类型必须统一到 `τ`。
如果 v1 只支持全常量 vector，可以限制 `elems` 全为 literal，但 AST 形状仍保留
`elems`，避免以后从 datum 改成表达式。

### 3.3 lowering 边界

核心求值器/typecheck 只负责 atom 与类型。是否生成：

- rodata 常量；
- 运行时分配 + 逐元素 store；
- hidden sret / 聚合复制；

由 lower 决定。invariant：

```text
核心求值器不决定地址、不分配标签、不做隐式转换
typecheck 之后每个 literal / vector literal 的类型必须已收口
```

### 3.4 建议实现顺序

1. `#%utf8`：char literal，类型/表示最小；
2. `#%string`：immutable rodata string；
3. `#%bytes`：bytevector literal（mutable 语义要明确）；
4. `#%vector`：先做全常量，再做元素含表达式的运行时构造。

---

## 4. `rt-syntax` 的边界

`lang/rt/syntax.rkt` 是 host module：

```scheme
(host-module 'rt-syntax 'rt transformers)
;; transformers : hash[symbol -> procedure]
```

当前只包含：

```scheme
(hash 'cond rt-cond)
```

`rt-cond` 是 Racket 过程，操作本编译器的 syntax 对象。它不是 rt 源模块，也不使用
phase 的 Scheme 宏语言。

`cond` 的形状：

```scheme
(cond)                         ; (begin)
(cond [test expr ...] ...)     ; (if test (begin expr ...) rest)
(cond [test] ...)              ; test 只求值一次，返回 bool test
(cond [test => recv] ...)      ; (lambda-ptr-call recv test)
(cond [else expr ...])         ; 必须最后，body 非空
```

`test-only` 与 `=>` 展开：

```scheme
(let (((bool t) test))
  (if t t rest))

(let (((bool t) test))
  (if t (lambda-ptr-call recv t) rest))
```

不变量：

- `cond` 宏不做常量判断；它不知道 `sizeof` / 类型 / 定值；
- `cond` 只生成 `if` / `let` / `begin` / `lambda-ptr-call`；
- 所有空 branch 语义由后续 rt 形式定义，不由宏特判。

---

## 5. cond 常量分支：固定流水线

`cond` 展开后，常量消除是 **所有 `if` 的通用规则**，不是 `cond` 专属逻辑。

```text
cond
  -> if / let / begin
  -> parse
  -> typecheck
  -> optimize        ; 纯常量折叠
  -> flow            ; constant if -> jump
  -> core-cfg        ; prune unreachable
  -> lower/BIR
```

### 5.1 optimize：只折叠纯表达式

可折叠：

- literal（integer / boolean / char / …）
- `sizeof` / `alignof` / `offsetof` / `array-bytes`
- 常量算术、比较、布尔、转换
- 结果类型可表示时

不可折叠：

- call / lambda-ptr-call
- load / store / get-addr / field/index/deref
- asm
- set!
- 未知函数、可能产生错误的非纯表达式（或按显式白名单处理）
- 折叠会改变错误时机的情况

规则：

```text
fold(e) 只在 e 的所有操作数都是静态值，
         且 e 的操作是纯的，
         且结果在 e 的 checked type 中可表示时发生。
```

折叠结果继承被折叠表达式的 srcloc。

### 5.2 flow：constant if -> jump

输入 `if` 的 test 已经是一个 boolean literal：

```scheme
(f-lit #t) -> (f-jump then)
(f-lit #f) -> (f-jump else)
```

否则保持：

```scheme
(f-branch test then else)
```

invariant：

- 只有 test 是 `f-lit` 且 datum 是 boolean 时才改写；
- 改写只把一个块的 terminator 从 `branch` 换成 `jump`；
- 不改 block 顺序，保证非 constant branch 的 then-fallthrough 不变量；
- jump 的 srcloc 继承原 branch。

### 5.3 core-cfg：只删不可达

```text
reachable = reachable(entry)
blocks'   = blocks where id in reachable
```

- 不重新排序；
- 不合并块；
- 可达分支的 then 仍然是原顺序中的下一个块；
- 删除后的 CFG 仍要通过 structure check。

### 5.4 结果

```text
cond + 常量 test
  -> optimize 后 if test = #t/#f
  -> flow 后 jump
  -> cfg 后分支块不可达被删
  -> BIR 中没有条件分支
```

运行时 test 仍然保留为 `f-branch`。

---

## 6. 与旧实现的对应

| 规则 | 旧实现 |
|---|---|
| `cond` 宏 | `compiler/lang/rt/prelude.rkt` 的 `rt-cond` |
| 纯常量折叠 | `compiler/lang/rt/optimize.rkt` |
| constant branch -> jump | `compiler/lang/rt/flow-core.rkt` 的 `fold-constant-branch` |
| 不可达块裁剪 | `compiler/lang/rt/flow-cfg.rkt` 的 `core-prune-unreachable` |
| rt 表面形式解析 | `compiler/lang/rt/parse.rkt` |
| 局部 binder | `compiler/lang/rt/binders.rkt` |
| 模块声明 | `compiler/lang/rt/declare.rkt` |

旧实现中 rt reader 不产生 `#%...`，新实现把 surface 规范化提前到核心求值之前；
这是本设计相对旧实现的主要变化。

---

## 7. 测试清单

literal：

- reader 输出：`#\A` / `"abc"` / `#u8(1 2)` / `#(1 2)` -> 对应 `#%...`；
- expander 原样保留 `#%...`（不展开、不报宏错误）；
- 核心求值器把 `#%...` 求值成 atom，或由等价的内建 case 直接建立 literal/vector-literal 节点；
- typecheck 类型正确；
- srcloc 继承 surface token。

cond：

- 普通 clause；
- test-only clause；
- `=>` clause；
- `else` 必须最后；
- else 缺 body 报错；
- `cond` 空 -> `begin`；
- 子句 body 可含块局部定义；
- 用户不能用普通 `define-syntax` 遮蔽导入的 `cond`（需要 `except-in` 或 `replace`）。

常量分支：

- `(= (sizeof S) 4)` 在 optimize 后变成 boolean literal；
- flow 后是 jump，不是 branch；
- CFG 后死分支不可达；
- 运行时 test 仍保留 branch；
- 非纯表达式即使操作数常量也不折叠。

---

## 8. 待拍板

1. rt 是否真的需要独立 `char` 类型，还是 v1 只允许 `#%utf8` 作为整数操作数？
   - 推荐：独立 `char`，避免隐式转换。
2. string 与 bytevector 是否拆成 `#%string` / `#%bytes`？
   - 推荐：拆。
3. string literal 的内存表示：
   - immutable `utf-string` / `utf-string-zero`？
   - rodata 常量还是每次构造？
4. vector literal 的 v1 范围：
   - 只允许全常量？
   - 是否先只做 `(vector ...)` 宏等价物，后做 allocation？
5. ~~`#%quote` 是否在 v1 明确报错？~~ 已修正：quote 不是 rt 语法，reader 不产生
   `#%quote` 形式，遇到 `'()` 等写法直接作为语法错误拒绝。
