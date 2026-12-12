# 06 · 原语与跨界

> 回答"语言对宿主提出哪些操作"：原语分类、签名表、`scheme` 侧目录、无分配区、`scheme ↔ rt` 的类型映射。
> `rt` 的语言形态见 `07`；宿主链接/镜像见 `09`。

---

## 1. primitives

### 1.1 分类

| 类 | 例子 | 实现位置 |
|---|---|---|
| 值操作原语 | `car` / `vector-ref` / `+` | `scheme` 侧（内联序列或 scheme code 块） |
| 运行时原语 | `alloc` / `gc` / `stack.overflow` / `memcpy` / `syscall` | `rt` 侧（07 §3–§5） |

**R5** 原语就是 `code` 块；包一层 `closure` 即为一等值（`(map car lst)` 无需额外机制），**不存在 stub 层**。

### 1.2 签名表

记 `Int = {b8,b16,b32,b64,s8,s16,s32,s64}`。

```text
;; 算术（τ ∈ Int）
+ - * / rem neg band bor bxor bnot : (τ, τ) → τ / (τ) → τ
shl shr sar                        : (τ, b64) → τ
;; 比较
= != < <= > >=                     : (τ, τ) → bool     ; 含 addr 的地址序
;; 布尔
land lor : (bool, bool) → bool      lnot : (bool) → bool
;; 内存
load  : (size, addr, off) → τ       ; size ∈ {1,2,4,8} 决定 τ
store : (size, addr, off, τ) → void
memset/memcpy : (addr, …, b64) → void
ptr-add/ptr-sub : (addr, b64) → addr ptr-diff : (addr, addr) → s64
ptr-null : () → addr                 ptr-null? : (addr) → bool
;; struct / array / 地址（语言形式；见 07 §4）
(field-ref place field) → τ | place
(index-ref place b64) → τ | place
(deref p) : ((ptr τ)) → place
(get-addr place) : place → (ptr τ)
(make S (f e) ...) / (make-zero S) / (array-of τ e ...)
sizeof/alignof/offsetof/array-bytes
;; 转换与归属
truncate zext sext bitcast  (the τ expr)
bitcast 也用于 addr ↔ (ptr τ) ↔ 64 位值的同宽重解释。
;; 跨界（编译期内联的极小操作，见 §2）
make-foreign : (addr) → val    foreign? : (val) → bool
foreign-ptr  : (val) → addr    value-tag : (val) → b8
;; 仅 with-no-alloc 内（§1.3）
unsafe-borrow : (val) → addr   object-as-layout / layout-as-object : (addr, S) → addr
;; 控制
trap : (b64) → never
```

`rt` 的 `/`/`rem` 不插入运行时检查：除零、`INT_MIN/-1`、溢出都按机器语义，用户自行检查（`07 §2.1`）。`scheme` 侧 fixnum 见 §1.3/R16。

### 1.3 `scheme` 侧原语目录

**R15** 每个原语都有一个 `code` 块实现（放在 boot 层，可用 `with-no-alloc` + `unsafe-borrow` + rt 内存原语写），因此天然是一等值；编译器对已知调用点**可以内联**，但不得改变语义。

列中 `A` = 分配（是 safepoint），`E` = 可报错。`value` 表示 tagged word。

#### 谓词与相等（不分配）

```
pair? null? boolean? number? fixnum? char? string? symbol?
vector? bytevector? procedure? box? record?          : (value) → bool
eq?                                                  : (value, value) → bool   ; 立即数按值、指针按地址
eqv?                                                 : v1 等价于 eq?
equal?                                               : (value, value) → bool   ; 结构递归，不处理环
```

#### pair 与 list

```
cons      : (value, value) → pair            A
car cdr   : (pair) → value                   E（非 pair）
set-car!  : (pair, value) → void             E（非 pair / immutable）
set-cdr!  : (pair, value) → void             E
list?     : (value) → bool                   不分配
length    : (list) → fixnum                  E
list-ref  : (list, fixnum) → value           E
list-tail : (list, fixnum) → value           E
append    : (list, value) → value            A
reverse   : (list) → list                    A
```

`list` **不是原语**：v1 无变参，`(list a b c)` 是宏（展开为 `cons` 链）。同理由此缺 `map` / `for-each` / `apply`（见 `T1` 的 B1）。

#### 数值（仅 fixnum）

```
+ - *     : (fixnum, fixnum) → fixnum        E（溢出 trap）
quotient remainder : (fixnum, fixnum) → fixnum   E（除零 trap）
= < > <= >= : (fixnum, fixnum) → bool
zero? negative? positive? : (fixnum) → bool
abs       : (fixnum) → fixnum                E（溢出 trap）
number->string : (fixnum) → string           A
```

**R16** `scheme` 数值域只有 fixnum；算术溢出与除零一律 `trap`（不做静默回绕、不引入 bignum/flonum）。`rt` 标量按机器语义，不做运行时检查（`07 §2.1`）。

#### char

```
char->integer : (char) → fixnum      integer->char : (fixnum) → char   E（越界）
char=? char<? char>? char<=? char>=? : (char, char) → bool
```

#### string（两种形态，均不可变）

`utf-string` 是首选表示（`+8` 有 b32 字节数）；`utf-string-zero` 只在需要裸 C 字符串时使用（`05 §1.2`）。

```
;; 两者通用（对 utf-string-zero 的字节数是 O(n)）
string-length      : (string) → fixnum        ; 字符数，O(n)
string-byte-length : (string) → fixnum        ; utf-string 为 O(1)
string-ref         : (string, fixnum) → char  E（越界）；UTF-8 解码，O(n)
string=? string<?  : (string, string) → bool  ; 按字节比较
string-append substring : (…, …) → utf-string A          E（越界）
string->symbol     : (string) → symbol        A（首次 intern）
symbol->string     : (symbol) → utf-string    不分配
string->number number->string : ↔              A / 不分配

;; 两种形态的转换与判定
utf-string?        : (value) → bool
utf-string-zero?   : (value) → bool
string->utf-string      : (string) → utf-string       A   ; 已是则原样返回
string->utf-string-zero : (string) → utf-string-zero  A   E（含内嵌 NUL）
```

- `string?` 对两者都为真。
- 除 `string->utf-string-zero` 之外，所有构造类原语都产出 `utf-string`。
- v1 没有 `string-set!`（`05 §1.2`）。
- 系统调用类原语（`open` 等）接受 `utf-string-zero`；`write` 类接受 `utf-string` 并用 b32 长度。

#### symbol

```
symbol?   symbol->string   string->symbol   symbol=?     ; 符号表在运行时状态里
```

#### vector（可变）

```
make-vector    : (fixnum [, value]) → vector        A         E（负长度）
vector-length  : (vector) → fixnum
vector-ref     : (vector, fixnum) → value           E（越界）
vector-set!    : (vector, fixnum, value) → void     E（越界 / immutable）
vector-fill!   : (vector, value) → void             E（immutable）
vector->list list->vector : ↔                       A
```

`vector` 不是原语：`(vector a b c)` 是宏。

#### bytevector（可变）

```
make-bytevector : (fixnum [, fixnum]) → bytevector  A
bytevector-length bytevector-u8-ref : (…, …) → fixnum
bytevector-u8-set! : (bytevector, fixnum, fixnum) → void     E
bytevector=? : (bytevector, bytevector) → bool
```

#### box

```
box : (value) → box        A
unbox : (box) → value      E
set-box! : (box, value) → void   E
```

box 是**可变位置**：`set-box!` 原地写（**M9**），不 COW。

#### record（用户 `define-struct`）

```
(define-struct S (f ...))   ; 语法；展开为 类型码分配 + 构造函数 + 访问器 + 谓词
make-S : (value, …) → S          A
S-f    : (S) → value             E（类型不符；谓词 S? 供前置判断）
S?     : (value) → bool
```

v1 的 record 字段全部是 tagged word，没有 raw 字段、没有可变性声明（全部可变）。

#### 过程

```
procedure? : (value) → bool
```

`apply` / `procedure-arity` / `procedure?` 之外的反射不在 v1。

#### 控制（一等有界延续）

```
capture-continuation : (prompt) → continuation        A
resume-continuation  : (continuation, value) → never  ; 恢复后由被恢复点接管
call-with-prompt     : (value, thunk, handler) → value   A
abort-to-prompt      : (prompt, value) → never
values               : (value) → value                ; v1 仅单值
```

`call-with-values` / 多值返回不在 v1（`T1` 的 B1）。

#### 错误与 I/O

```
error : (string) → never          ; v1 等同 trap（策略见 06 的 B2）
write-char   : (char) → void
write-string : (string) → void
newline      : () → void
```

`write` / `display` 是 prelude 代码（需要类型分派），不是原语。I/O 由 rt 的 `syscall` 落地。

### 1.4 无分配区

`rt` 要看 scheme 对象的字段（GC 扫描、写屏障、原语实现）时必须解引用 tagged word：

```
(with-no-alloc body ...)          ; P0′：仅 boot 代码
(unsafe-borrow v : val) -> addr    ; 仅在本区内合法
```

**R6** 块内不得出现 safepoint（分配）——**编译期检查**（在 BIR 上是一次线性扫描，`08 §5.1`）。因此块内 GC 不可能运行，所有对象地址稳定，解出的指针有效，且不需要登记根。借出的指针不得逃出块。

无运行时状态：没有 `gc-inhibit` 计数，分配器也没有 trap 路径。

---

## 2. 跨界

### 2.1 就是普通调用

统一 ABI 之后，`scheme → rt` 与 `scheme → scheme` 是同一条序列（`04 §3`）。**零 marshaling、零 stub**。

### 2.2 类型映射与转换

| 来源 | 目标 | 转换 | 指令 |
|---|---|---|---|
| `value` | `val` | 同一个 word | **0** |
| `val` | `value` | 同一个 word | **0** |
| `value`（立即数） | `b64` | 同 word（rt 不解释 tag） | **0** |
| `value`（外来指针） | `addr` | `foreign-ptr`：去 tag | 1（`andi`） |
| `addr`（8 字节对齐非 0） | `val` | `make-foreign`：打 tag | 1（`ori`） |
| `value` / `val` | `addr` | **禁止**（GC 指针不得进 raw） | — |

外来指针编码见 `02 §1`。空指针用 `#f`，不用 tag `100`；未对齐地址不能走该编码（应传 `(base, offset)` 对）。

**生命周期**：`static`（rodata/data/bss）或 `owner-tied`（块由 immobile 的 scheme 对象拥有，视图随 owner 可达）。v1 不做运行时寿命校验，违反即悬空指针。

### 2.3 trap

`trap` 截断到最近 prompt 并把 code 交给 handler（`04 §7.5`）；无 prompt → `rt.exit`。不重置 `sp`。

---

