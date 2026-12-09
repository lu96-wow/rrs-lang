# 04 · `rt` 方言与宿主

> `rt` = Scheme 语法 + C 内存模型：没有 GC、没有闭包、没有延续；只有栈、`ptr`、标量、layout struct。
> 它是**写运行时（分配器、段管理、GC）的语言**，也是唯一的宿主接口层。

---

## 1. `rt` 是什么

| 项 | 内容 |
|---|---|
| 形态 | **静态符号库**，不是模块。无 `require`/`provide`。**R2** |
| ABI | **与 `scheme` 完全相同**（caller 建帧、栈传参、`SFP[0]` 返回）。**R1** |
| 栈 | 与 `scheme` **共用分段栈**；机器栈 `sp` 为预留 |
| 闭包 | 无语言级闭包；函数是 `code` 块，可被包成 `closure` |
| 控制 | `while` / `return` / `trap`；无 capture/prompt 语法 |
| GC | 不参与；`rt` 只提供分配器与 GC 本身 |
| 符号 | `rt.*`（函数）、`d.*`（数据）；code 块与常量池不暴露符号 |

**R2** 无重定位：地址全部由 link 文件给出，`la` 用 PC-relative ⇒ 镜像 ≤ ±2 GiB。

**为什么要统一 ABI**：若 `rt` 用标准 ABI，则每次跨界调用都要 marshal 参数到 `a0-a7`、管理溢出区、为每个原语生成 stub、`trap` 还要丢弃机器栈。统一之后跨界就是普通调用，这些成本全部归零（`06`）。

---

## 2. 类型

```
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | ptr                  ; 原始地址，槽类 raw
    | val                  ; tagged word，槽类 value（受 GC 扫描）
    | bool | unit | never
    | (struct S)
    | (array τ n)
```

- 没有 `any`：不可动态分派、不可对 `val` 做算术。
- `val` 是与 `b64` **严格区分**的类型：`b64` 是 raw 标量，`val` 是可能持有 GC 指针的 tagged word。旧设计把两者混为 `b64`，GC 无法正确处理。
- **R3** 静态类型决定槽类别：`val` → `value`；`ptr` 与所有标量 → `raw`。禁止隐式降级。
- **R4** `val` 只允许：赋值/传参/返回、`value-tag`、无分配区内的借用。禁止算术、比较、字段访问；不得作为 `struct` 字段或 `array` 元素。

### 2.1 规则

- `+ - * /` 与 `band/bor/bxor`：左右同类型，结果同类型；`/` 为整除，`rem` 分离；溢出按机器语义回绕。
- 比较：操作数同类型，结果 `bool`（`b*` 无符号、`s*` 有符号；`ptr` 只允许地址序）。
- `shl/shr/sar`：左 `τ`、右 `b64` —— 同类型规则的唯一例外。
- `ptr` 加减用 `ptr-add`/`ptr-sub`，不用 `+`。
- 不进行整数提升、不混合符号、不混合宽度。

### 2.2 字面量

- 无类型后缀。整数字面量的类型是一个**整数类型变量**，由上下文（目标类型 / 同应用内其它操作数 / 字段类型）统一求解。
- **未被约束时默认 `s64`**。因此 `(< 1 2)`、`(+ 1 2)` 合法。
- 同一变量被约束为两种不同整数类型 → 类型错误，不做隐式提升。

### 2.3 显式转换

| 转换 | 形式 |
|---|---|
| 宽度截断 / 零扩展 / 符号扩展 / 同宽重解释 | `truncate` / `zext` / `sext` / `bitcast` |
| 整数 ↔ 指针 | `ptr->b64` / `b64->ptr` |

编译器不做任何自动插入。

---

## 3. 基础形式

```scheme
(define-var (τ name) [init])
(define-fun name ((τ x) ...) τ body ...)
(lambda ((τ x) ...) τ body ...)
(set! (τ name) expr)
```

- `define-var`：声明一个 `τ` 类型的存储位置；`init` 可省略（未初始化声明只分配存储）。允许出现在模块体与块的定义区（连续声明序列的起始位置）。
- `define-fun`：静态函数，`name` 不是一等值，不能传递或存储。formals 与返回类型显式。
- `lambda`：**只允许作为 `define-fun` 的 RHS**。不存在用户可见的 lambda 值，不逃逸、不捕获自由变量。
- `set!`：左值必须是显式类型的变量，`expr` 类型必须等于 `τ`。

### 3.1 糖

```scheme
(b64 counter)                        ; 仅在声明位置
  ══> (define-var (b64 counter))

(define (b64 counter) 0)
  ══> (define-var (b64 counter) 0)

(define (f (b64 x)) -> b64 body ...)
  ══> (define-fun f ((b64 x)) b64 body ...)

(let (((b64 x) e) ...) body ...)     ; 独立表面形式，**不**展开为 lambda
  ══> 当前帧新增局部槽 + 依次写 init + body
```

- **类型名不占函数名命名空间**：`(τ name)` 只在**声明位置**是声明；表达式位置的 `(τ x)` 是普通两元素调用。
- "是否声明位置"由 profile 的模块体/块定义区扫描判定，**不得**由宏的模式匹配判定（宏看不到上下文）。
- `(define (X ...) ...)`：第二个元素是 `(τ name)` 二元组即为变量定义，是 `(name (τ x) ...)` 即为函数定义；`τ` 必须是已声明的类型名，与类型名同名的函数定义必须报错。
- `let` **不是** lambda 的糖：若它是 IIFE，body 必然引用外层帧槽，与"lambda 不得捕获自由变量"冲突。
- 糖不得引入隐式转换。

### 3.2 控制与定值

- `while`：`(while cond body ...)`，`cond` 必须是 `bool`。
- `return`：从**最内层 `define-fun`** 返回；`if`/`begin`/`while` 不捕获它。
- `trap`：不可恢复错误，类型 `never`；实现见 `§7.3`。
- 定值检查：任何变量在读取前，必须在所有控制流路径上已由 `init` 或 `set!` 初始化。
- `unit` 是无值类型（`set!`/`while`/`memcpy` 等语句类原语的结果）：不能存储、不能作操作数。
- `never` 吸收：`join(τ, never) = τ`；`begin` 的非末项为 `never` 时其后不可达但仍须类型正确；函数体为 `never` 时与声明返回类型无关。

---

## 4. struct 与 array

### 4.1 struct

```scheme
(struct S ((f τ) ...))                              ; 自动布局
(layout-struct S (size N) (align N) ((f τ off) ...)) ; 显式布局（ABI 固定）
```

- 字段类型：标量、`ptr`、嵌套 `struct`、`array`。**禁止 `val`**（保持 raw 布局）。
- 两种形式都产生 `(struct S)`；区别只在布局是否由编译器推导。
- 自动布局按顺序自然对齐；显式布局的 `off`/`size`/`align` 全部由使用者给出，编译器校验不一致即报错。

### 4.2 访问

```scheme
(field-ref  p S name)            ; p : ptr；结果只能是标量或 ptr
(field-addr p S name)            ; 嵌套 struct / array 字段：取地址
(set! (field-ref p S name) v)
(& x)                            ; 变量地址，: ptr
(sizeof S) (alignof S) (offsetof S name)   ; 编译期常量
```

- `field-ref` **不返回** struct / array：§5.1 禁止按值传/返 struct，若它返回 struct 值就会同时产生"按值读"与"无法赋值"两种矛盾。嵌套字段一律用 `field-addr` 继续深入。
- 类型检查边界：`field-ref`/`field-addr` 需要在使用点重写 `S`，而 `(& x)` 与 `ptr` 抹掉了 struct 类型，因此**不做基址类型的交叉校验**。`struct` 的价值在布局与类型闭包，不在访问校验。

### 4.3 传参与返回

- struct 不按值传参、不按值返回；跨函数传递用 `ptr`。
- 没有 struct 字面量、没有整体赋值；字段逐个初始化，清零用 `memset` 类原语。

### 4.4 array

`(array τ n)` 只作为**存储类型**存在（`define-var` 目标、struct 字段），不能按值传/返，也不能整体赋值。

```scheme
(define-var ((array b8 16) buf))
(set! (index-ref (& buf) (array b8 16) i) 42)
(define-var (b8 v) (index-ref (& buf) (array b8 16) i))
```

- 元素类型只能是标量或 `ptr`；元素为 struct / array 时必须用 `index-addr` 取地址。
- `stride = align(τ, sizeof(τ))`；`sizeof = stride * n`；`align = alignof(τ)`。
- 下标是 `b64`，**不做边界检查**（越界为未定义行为）。
- 无隐式退化（array → ptr）：取址必须显式 `(& x)` / `field-addr` / `index-addr`。

### 4.5 与 Scheme struct 的边界

Scheme struct 是 GC 对象（有 header/type tag，字段是 tagged word）。`rt` 只能在一个**无分配区**（§6.3）里用 `(unsafe-borrow v)` + `object-as-layout` 观察其 raw 字段。

---

## 5. vasm（`asm`）

虚拟寄存器的直线指令块，由后端负责寄存器分配与物理发射。

```scheme
(asm
  (bind ((a in (b64 x)) (p in (ptr base)) (t temp (b64)) (r out (b64 y))))
  (effects :memory)
  (add t a 1)
  (load 8 r p t))
```

### 5.1 指令（v1 直线，无 label、无 branch）

```
(move d s) (li d imm) (la d sym)
(add|sub|and|or|xor d a b)  (shl|shr|sar d a b)  (mul|div|rem d a b)
(cmp cc d a b)
(load size d addr off)  (store size addr off s)   ; off : imm | vreg
(fence) (ecall)
(fixed-reg vreg preg)
```

- `load`/`store` 的 `size ∈ {1,2,4,8}`，必须与类型匹配。
- `la d sym` 的 `sym` 是**数据/全局符号**（v1 没有代码 label，`la` 不能用于跳转目标）。
- `(fixed-reg vreg preg)` 把 vreg 钉到物理寄存器，用于 `ecall`、CSR、以及 `sfp`/`seg`/`slim`/`ap`/`lim` 这些固定寄存器。同块内不得把两个 vreg 钉到同一 `preg`。
- `ecall`/CSR 的操作数由块内自行搬到 `a0-a7`。

### 5.2 effects

```
:memory-read | :memory-write | :memory | :trap
```

声明必须覆盖指令实际效果，编译器检查。

### 5.3 读写扫描

```
uses = { source | mode ∈ {in, inout} }
defs = { source | mode ∈ {out, inout} }
```

用于 liveness 与效果检查；**不是** GC 栈映射。**R8** `rt` 帧由 `layout` 描述符描述，GC 按与 scheme 帧相同的规则扫描（`val` 槽 tag 检查，其余 raw 跳过）；vasm 的读写集合不参与 GC。编译器另外检查：每个 vreg 首次使用前已初始化、`out`/`inout` 在块尾已赋值、`temp` 不映射到外部变量、effects 与实际指令一致。

### 5.4 物理层校验

`riscv-compiler/tools/instruction-effects`：

```racket
(instruction-effect insn)  (instruction-read-registers insn)
(instruction-write-registers insn)  (effect->data effect)
```

vasm 降到物理指令后逐条计算读写集合，与 vasm 声明的 uses/defs、`fixed-reg`、effects 校验，并计算调用点的 clobber 集合。该接口给出寄存器与 CSR，不含内存位置。

---

## 6. primitives

### 6.1 分类

| 类 | 例子 | 实现位置 |
|---|---|---|
| 值操作原语 | `car` / `vector-ref` / `+` | `scheme` 侧（内联序列或 scheme code 块） |
| 运行时原语 | `alloc` / `gc` / `stack.overflow` / `memcpy` / `syscall` | `rt` 侧（本文 §3–§5） |

**R5** 原语就是 `code` 块；包一层 `closure` 即为一等值（`(map car lst)` 无需额外机制），**不存在 stub 层**。

### 6.2 签名表

记 `Int = {b8,b16,b32,b64,s8,s16,s32,s64}`。

```text
;; 算术（τ ∈ Int）
+ - * / rem neg band bor bxor bnot : (τ, τ) → τ / (τ) → τ
shl shr sar                        : (τ, b64) → τ
;; 比较
= != < <= > >=                     : (τ, τ) → bool     ; 含 ptr 的地址序
;; 布尔
land lor : (bool, bool) → bool      lnot : (bool) → bool
;; 内存
load  : (size, ptr, off) → τ        ; size ∈ {1,2,4,8} 决定 τ
store : (size, ptr, off, τ) → unit
memset/memcpy : (ptr, …, b64) → unit
ptr-add/ptr-sub : (ptr, b64) → ptr   ptr-diff : (ptr, ptr) → s64
ptr-null : () → ptr                  ptr-null? : (ptr) → bool
;; struct / array / 地址
field-ref/field-addr/index-ref/index-addr      sizeof/alignof/offsetof/array-bytes
(& x) : (τ) → ptr
;; 转换与归属
truncate zext sext bitcast ptr->b64 b64->ptr  (the τ expr)
;; 跨界（编译期内联的极小操作，见 §7）
make-foreign : (ptr) → val     foreign? : (val) → bool
foreign-ptr  : (val) → ptr     value-tag : (val) → b8
;; 仅 with-no-alloc 内（§6.3）
unsafe-borrow : (val) → ptr    object-as-layout / layout-as-object : (ptr, S) → ptr
;; 控制
trap : (b64) → never
```

`/` 或 `rem` 的除数为 0 时 `trap`。v1 不提供显式溢出检查。

### 6.3 无分配区

`rt` 要看 scheme 对象的字段（GC 扫描、写屏障）时必须解引用 tagged word：

```
(with-no-alloc body ...)          ; P0′：仅 boot 代码
(unsafe-borrow v : val) -> ptr    ; 仅在本区内合法
```

**R6** 块内不得出现 safepoint（分配）——**编译期检查**。因此块内 GC 不可能运行，所有对象地址稳定，解出的 `ptr` 有效，且不需要登记根。借出的 `ptr` 不得逃出块。

无运行时状态：没有 `gc-inhibit` 计数，分配器也没有 trap 路径。

---

## 7. 跨界

### 7.1 就是普通调用

统一 ABI 之后，`scheme → rt` 与 `scheme → scheme` 是同一条序列（`03 §3`）。**零 marshaling、零 stub**。

### 7.2 类型映射与转换

| 来源 | 目标 | 转换 | 指令 |
|---|---|---|---|
| `value` | `val` | 同一个 word | **0** |
| `val` | `value` | 同一个 word | **0** |
| `value`（立即数） | `b64` | 同 word（rt 不解释 tag） | **0** |
| `value`（外来指针） | `ptr` | `foreign-ptr`：去 tag | 1（`andi`） |
| `ptr`（8 字节对齐非 0） | `val` | `make-foreign`：打 tag | 1（`ori`） |
| `value` / `val` | `ptr` | **禁止**（GC 指针不得进 raw） | — |

外来指针编码见 `02 §1`。空指针用 `#f`，不用 tag `100`；未对齐地址不能走该编码（应传 `(base, offset)` 对）。

**生命周期**：`static`（rodata/data/bss）或 `owner-tied`（块由 immobile 的 scheme 对象拥有，视图随 owner 可达）。v1 不做运行时寿命校验，违反即悬空指针。

### 7.3 trap

`trap` 截断到最近 prompt 并把 code 交给 handler（`03 §7.5`）；无 prompt → `rt.exit`。不重置 `sp`。

---

## 8. 镜像与 boot

### 8.1 布局

```
[text]    rt 代码 + scheme code（都是 code 块）
[rodata]  常量池、code 描述符、layout 描述符、只读表
[data]    d.* 数据符号、模块全局槽区、运行时状态
[bss]     未初始化数据
```

段不在镜像里，启动时分配。没有重定位。

### 8.2 初始化顺序

```
_start
  ├─ 建立 d.c-stack-top（sp 的预留值，v1 不使用）
  ├─ rt.init      分配首段、初始化段头、ap/lim、prompt-stack=0
  ├─ scheme.init  为一等原语创建 closure（若被引用）
  └─ 模块体 → rt.exit
```

**R7** 顺序不可交换：`rt.init` 必须先让 `seg`/`slim`/`ap`/`lim` 合法。

### 8.3 运行时状态全局

| 符号 | 内容 |
|---|---|
| `d.c-stack-top` | `sp` 的预留值（v1 不用） |
| `d.prompt-stack` | prompt 链根 |
| `d.globals` | 模块全局槽区 |

---

## 9. 本文的不变量

R1–R8 定义在 `README §5`。
