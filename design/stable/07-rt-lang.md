# 07 · `rt` 方言

> `rt` = Scheme 语法 + C 内存模型：没有 GC、没有闭包、没有延续；只有栈、typed pointer、标量、值聚合 `struct`/`array`、layout struct。
> **`rt` 的目标是 Scheme 运行时本身**：分配器、GC、段/栈管理、syscall stub、需要精确控制寄存器的 vasm 块。
> 实例/栈/地址空间模型见 `10`；依赖实现才能定的部分见 `T4`。

---

## 1. `rt` 是什么

### 1.1 形态

| 项 | 内容 |
|---|---|
| 形态 | **模块 profile**：有显式 `provide` / `require`（`12`）；无运行期模块系统、无动态加载；**R2** |
| ABI | **与 `scheme` 完全相同**（caller 建帧、栈传参、`SFP[0]` 返回）。**R1** |
| 栈 | 与 `scheme` **共用分段栈**；机器栈 `sp` 为预留 |
| 闭包 | 无语言级闭包；函数是 `code` 块，可被包成 `closure` |
| 控制 | `while` / `return`；无 capture/prompt/trap 语法 |
| GC | 编译器不参与；`rt` 只提供分配器与 GC 本身 |
| 符号 | 模块级绑定是 module symbol（`12 §3`）；运行时内部仍可用 `rt.*`（函数）/`d.*`（数据） |

**R2** 无重定位：地址全部由 link 文件给出，`la` 用 PC-relative ⇒ 镜像 ≤ ±2 GiB。

`rt` 的模块级 `define-var` / `define-fun` 产生 module-symbol struct：变量的 `type` 是 τ 对应的 `type` struct，函数的 `type.kind` 是 `procedure`；跨模块引用必须经 `require`（`12 §5`）。`rt` 的内部运行时符号（如 `d arena`、`d heap`、`rt.underflow`）不属于用户模块命名空间，可用固定符号表示。独立 asm module 不直接书写 `d.*` 内部 label chain：引用编译器生成的 boot data 时使用 `(layout-label <name>)`（`09 §2`、`12 §2.3`）。

**为什么要统一 ABI**：若 `rt` 用标准 ABI，则每次跨界调用都要 marshal 参数到 `a0-a7`、管理溢出区、为每个原语生成 stub、高階控制还要丢弃机器栈。统一之后跨界就是普通调用，这些成本全部归零（`rejected`）。

`rt` 与 `scheme` 的完整分工、共用 ABI 的逐项内容与设计理由见 `00 §2`/`00 §3`/`00 §4`。

---

## 2. 类型

```
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | addr                 ; 裸地址；检查 core 同 b64
    | (ptr τ)              ; typed pointer；检查 core 保留 pointee
    | val                  ; tagged word；编译器不扫描，供运行时 GC 读取
    | bool | void | never
    | (lambda-ptr f)           ; 指向函数 f 的 raw 8B 变量
    | (struct <label-chain>)   ; 值聚合（自然布局）
    | (array τ n)              ; 值聚合（存储类型）
```

**内部表示**：所有 `τ` 都是 `12 §3.2` 的 `type` struct（labels + kind + size/align/gc + info），不是符号标签。上面的语法只是表面写法；解析后 `b64` 等内置类型变成 interned `type` struct，用户类型 `S` 变成带 `(path S)` label chain 的 nominal `type`。

**前端类型与检查 core 分离**：

- 前端 `type` 保留完整身份和语言信息：`addr`、`b64`、`struct S` 各自不同；
  `addr` 可以携带 b64 没有的地址信息，struct 保留 fields/nominal label。
- 类型检查使用 `type->check-core` 投影，只比较 check core：
  `addr` 和 `b64` 都投影到 `bnum(64,#f)`，所以在类型检查中相等。
- `struct S` 的 check core 保留 nominal label；两个布局相同的 struct 仍不相等。
- `type-equal?` 仍表示前端身份，用于接口、provide/require、序列化和诊断；
  类型检查使用 `check-core-equal?`。二者不能混用。
- core 投影不是单射：不能从 check core 恢复 `addr`。因此 AST、声明和接口必须
  保留前端 `type`，检查 core 只是检查阶段的视图。

- 整数类型内部统一写成 `bnum(width, signed?)`：`width ∈ {8,16,32,64}`，`signed? ∈ {#t,#f}`；`b8/s8/...` 只是规范实例。`bnum` 是内部族名，不是表面类型。
- 两个整数“本质相同”当且仅当 `width` 和 `signed?` 都相同；不做隐式提升、不混合宽度、不混合符号（§2）。

- 表面类型直接写 `S`；模块解析后，用户类型用 type label chain 表示，即 `(struct (path S))`，避免不同模块的同名 `S` 碰撞（`12 §3.2`）。内置类型名（`b64` 等）仍在 `initial-env`，不是 module symbol。

- 没有 `any`：不可动态分派、不可对 `val` 做算术。
- `val` 是与 `b64` **严格区分**的类型：`b64` 是 raw 标量，`val` 是可能持有 GC 指针的 tagged word。旧设计把两者混为 `b64`，GC 无法正确处理。
- `addr` 与 `b64` 是**不同的前端类型**，但检查 core 相同；`addr` 的信息只在前端/接口层保留。`b64` 可直接作为 `field-ref`/`load` 的基址，因为检查 core 与 `addr` 相同。
- `(lambda-ptr f)` 是独立的 raw 8B 类型，目标函数 f 在类型中；8B 值是 f 的入口地址。调用点在编译期由类型确定目标，不读运行时描述符；GC 不扫描。
- `(ptr τ)` 是 8 字节 raw 标量，但检查 core 保留 pointee；`(ptr S)` 与 `(ptr T)` 不相等。`addr` 是裸地址，用于 MMIO/FFI/layout 边界；二者用 `bitcast` 显式互转。
- **R3** 静态类型决定槽类别：`val` → `value`；`addr`、`(ptr τ)` 与所有标量 → `raw`；`struct`/`array` → raw 存储、不参与寄存器分配。禁止隐式降级。
- **R4** `val` 只允许：赋值/传参/返回、`value-tag`、无分配区内的借用。禁止算术、比较、字段访问；不得作为 `struct` 字段或 `array` 元素。

### 2.1 规则

- `+ - * /` 与 `band/bor/bxor`：左右同类型，结果同类型；`/` 为整除，`rem` 分离；溢出按机器语义回绕。
- `/`/`rem` 不插入运行时除零、`INT_MIN/-1` 或溢出检查；这些由使用者自行处理（§2.1）。
- 比较：操作数 check core 相同，结果 `bool`（`b*`/`addr` 无符号、`s*` 有符号）。
- `shl/shr/sar`：左 `τ`、右 `b64` —— 同类型规则的唯一例外。
- `addr` 上的加减保留 `ptr-add`/`ptr-sub` 名字；因为检查 core 是 bnum64，普通 `+`/`-` 在检查层同样可用。
- 不进行整数提升、不混合符号、不混合宽度。

### 2.2 字面量

- 无类型后缀。整数字面量的类型是一个**整数类型变量**，由上下文（目标类型 / 同应用内其它操作数 / 字段类型）统一求解。
- **未被约束时默认 `s64`**。因此 `(< 1 2)`、`(+ 1 2)` 合法。
- 同一变量被约束为两种不同整数类型 → 类型错误，不做隐式提升。
- 字面量最终绑定的 `bnum` 必须能容纳该值；超出范围要求显式 `truncate`/`bitcast`（§2.2）。

### 2.3 显式转换

| 转换 | 形式 |
|---|---|
| 宽度截断 / 零扩展 / 符号扩展 / 同宽重解释 | `truncate` / `zext` / `sext` / `bitcast` |
| 地址 ↔ typed pointer | `bitcast (ptr τ) e` / `bitcast addr e` |

- `truncate τ e`：`e`、`τ` 都是 bnum；`τ.width <= e.width`。
- `zext τ e`：`e` 是 unsigned bnum；`τ` 是 bnum；`τ.width > e.width`。
- `sext τ e`：`e` 是 signed bnum；`τ` 是 bnum；`τ.width > e.width`。
- `bitcast τ e`：bnum 之间同宽重解释；也允许 `addr` / `(ptr τ)` / `lambda-ptr` 与 64 位值互转。

编译器不做任何自动插入。

> 类型层只负责 bnum 属性约束；无符号比较/`divu`/`remu` 与 `b8..b32` 的宽度回绕属于 backend（`13 §5`）。

---

## 3. 基础形式

```scheme
(define-var (τ name) [init])
(define-fun name ((τ x) ...) τ body ...)
(lambda ((τ x) ...) τ body ...)
(set! name expr)
(lambda-ptr p f)                ; 定义 p : (lambda-ptr f)
(lambda-ptr-call p expr ...)    ; 编译期直接调用 f
```

- `define-var`：声明一个 `τ` 类型的存储位置；`init` 可省略（未初始化声明只分配存储）。允许出现在模块体与块顶层的任意位置；同一 block 内所有 `define-var` 名字先绑定，initializer 按源码顺序在声明位置执行。声明前允许 `set!`；读取未初始化仍报错。模块级名字生成 module-symbol，其 `type` 是 τ 对应的 `type` struct。
- `define-fun`：静态函数，`name` 不是一等值，不能传递或存储。formals 与返回类型显式。模块级名字生成 `module-symbol`，其 `type.kind = 'procedure`，`params`/`result` 来自声明。
- `lambda`：**只允许作为 `define-fun` 的 RHS**。不存在用户可见的 lambda 值，不逃逸、不捕获自由变量。
- `case-lambda` / 多 arity 函数：**不做**。`rt` 没有一等函数，直接调用在编译期已知 arity；多入口用不同 `define-fun` 名字或显式 wrapper。`lambda-ptr` 仍只携带单一签名；`scheme` profile 的 `case-lambda` 不进入 `rt`（`07 §3`）。
- `set!`：左值是任意 place：变量、`(field-ref ...)`、`(index-ref ...)` 或 `(deref ...)`；变量类型由声明决定，`expr` 类型必须等于目标类型。聚合整体赋值是值复制。不再接受 `(set! (τ x) e)`。
- `(lambda-ptr p f)`：定义变量 `p`，类型是 `(lambda-ptr f)`；f 在定义点按模块/词法作用域解析。8B 值是 f 的入口地址。
- `(lambda-ptr-call e arg ...)`：`e` 的静态类型必须是 `(lambda-ptr f)`；目标函数 f 由类型确定，调用点直接发射普通 call/tailcall，不读 `code-desc`。
- `lambda-ptr` 值可以在变量/参数/返回/struct 字段/array 中传递；赋值要求目标函数类型相同。
- `bitcast` 允许 `lambda-ptr <-> b64`，因为运行时只是 8B 地址；调用仍由静态类型决定目标。

### 3.1 糖

core 只有 `define-var` / `define-fun`；表面 `define` 在**声明位置**归一成它们
（`07 §3.1`）：

```scheme
(define (b64 counter) [init])        ; 变量；init 可省略
  ══> (define-var (b64 counter) [init])

(define (f (b64 x)) b64 body ...) ; 函数
  ══> (define-fun f ((b64 x)) b64 body ...)

(define f (lambda ((b64 x)) b64 body ...))  ; 函数的 lambda 写法
  ══> (define-fun f ((b64 x)) b64 body ...)

(let (((b64 x) e) ...) body ...)     ; 独立表面形式，**不**展开为 lambda
  ══> 当前帧新增局部槽 + 依次写 init + body
```

`cond` 是 **rt prelude 宏**，不是 core form，也不是 parser 自带语法（语言 prelude 数据按 `lang` 安装；用户模块定义可遮蔽它）。它按 Chez/Racket 的
clause 形状展开到 `if` / `begin` / `let`：

```scheme
(cond [test expr ...] ... [else expr ...])  ; 普通 clause / 必须最后
(cond [test] ...)                           ; 返回 test 本身（bool）
(cond [test => receiver] ...)               ; (lambda-ptr-call receiver test)
(cond)                                      ; void
```

- 每个 `test` 必须是 `bool`；没有 `else` 时，落空结果是 `void`，因此这种 `cond`
  只能作语句使用。`else` 必须最后且至少一个 body。
- test-only clause 与 `=>` 需要只求值一次 test，展开为
  `(let (((bool t) test)) ...)`；`rt` 的 `let` 必须带类型。
- `=>` 没有 Scheme 的一等过程可调用，receiver 必须是求值为 `lambda-ptr` 的表达式，
  展开为 `lambda-ptr-call`。
- `cond` 全部 test 都是编译期常量时，`optimize.rkt` 先折叠纯原语
  （含 `sizeof` / `alignof` / `offsetof` / `array-bytes` 与字面量算术/比较），
  `flow.rkt` 再把常量 `if` 变成跳转，死分支由 core CFG 裁剪；BIR 中不产生条件分支。

- **类型名不占函数名命名空间**：`(τ name)` 不再作为裸声明；`define` 的第二个元素是
  `(τ name)` 二元组即为变量定义，是 `(name (τ x) ...) τ ...` 即为函数定义；
  `τ` 必须是已声明的类型名，与类型名同名的函数定义必须报错。
- "是否声明位置"由 profile 的模块体/块顶层扫描判定，**不得**由宏的模式匹配判定（宏看不到上下文）。
  模块体的 `define` 可归一成变量或函数；块顶层的 `define` 只能是变量，函数只在模块级。
- 表面 `define` 只在声明位置识别；表达式位置的 `(τ x)` 仍是普通两元素调用。
- `let` **不是** lambda 的糖：若它是 IIFE，body 必然引用外层帧槽，与"lambda 不得捕获自由变量"冲突。
- 糖不得引入隐式转换。

### 3.2 控制与定值

- `if`：`(if cond then else)`，三支必需；`type = join(then, else)`，两支类型必须一致。else-less 请用 `when`。
- `cond`：prelude 宏，展开为嵌套 `if`；各 clause 的结果按 `if` 的 join 规则合并，无 `else` 时为 `void`。
- `when`：`(when cond body ...+)`，核心形式，不是宏；body 是块（至少一个 body），结果恒为 `void`。
- `while`：`(while cond body ...)`，`cond` 必须是 `bool`。
- `return`：从**最内层 `define-fun`** 返回；`if`/`when`/`begin`/`while` 不捕获它。
- `never`：不返回；由 `while #t` 或 runtime 库函数实现，不存在语言级 `trap` 特殊形式。
- 定值检查：标量按变量；struct 按字段路径（读整个 struct 要求所有字段已定值）；array 作为叶子存储，不参与逐元素定值。`get-addr` 不读值，不触发定值检查。
- `void` 是无值类型（类似 C 的 `void`，不是 Racket 的 `#<void>` 值；`when`/`set!`/`while`/`memcpy` 等语句类形式的结果）：不能存储、不能作操作数。
- `never` 吸收：`join(τ, never) = τ`；`begin` 的非末项为 `never` 时其后不可达但仍须类型正确；函数体为 `never` 时与声明返回类型无关。

### 3.3 闭包（不支持）

`rt` **不提供闭包**，也不支持捕获自由变量：

- `lambda` 只允许作为 `define-fun` 的 RHS，不产生一等函数值；
- `lambda-ptr` 只保存目标函数的入口地址，没有环境；
- `set!` 不会触发变量装箱，也不存在“被捕获变量的 box”。

需要上下文时显式传 `ctx`；`lambda-ptr` 的目标函数必须在类型中具体，不能写成“任意同签名函数”：

```scheme
(define-fun call-add (((lambda-ptr add) f)) ((addr ctx) (s64 x)) s64
  (return (lambda-ptr-call f ctx x)))
```

`ctx` 由调用者管理生命周期，可以指向 struct、数组或任意 raw 存储。回调需要修改状态时，修改 `ctx` 指向的存储，而不是捕获变量。

理由：

- `rt` 没有 GC；闭包环境需要堆分配或逃逸分析，破坏“无隐式分配/明确生命周期”的模型。
- 闭包调用需要额外的环境指针、闭包对象布局和 GC 根描述，和 `lambda-ptr` 的纯代码调用是两套 ABI。
- 捕获变量的 `set!` 需要 box 或等价间接层，增加帧布局、槽分类和类型系统复杂度。
- `rt` 的职责是写 Scheme 运行时/内核；回调、dispatch、syscall 表用显式 `ctx` 更直接，也更容易和 C/汇编边界对齐。

`scheme` profile 的闭包在 Scheme 层实现，不进入 `rt`。

---

## 4. struct、layout-struct 与 array

### 4.1 值聚合

`struct`、`layout-struct`、`array` 都是**值聚合类型**：

- 可以定义为局部变量、形参、返回值、另一个聚合的字段/元素；
- 可以整体构造、整体赋值、按值传参、按值返回；
- 存储在帧槽/全局槽/参数槽/返回槽中，不进入寄存器分配；
- 赋值/传参/返回是值复制，源与目标互不别名（v1 复制不要求支持部分重叠）。

聚合内不得含 `val`（**R4/R11**）；聚合只占 raw 区。

### 4.2 `struct`

```scheme
(struct S ((f τ) ...))                              ; 编译器自动布局
(layout-struct S (size N) (align N) ((f τ off) ...)) ; 显式 ABI / MMIO 布局
```

- 两者都产生 nominal `type` struct；区别只在布局由谁给出。
- `layout-struct` 主要用于 ABI / MMIO / foreign 内存，但**不是“只能地址访问”的类型**；它同样可以整体复制、按值传参/返回。
- 字段类型可以是标量、`addr`、`(ptr τ)`、`lambda-ptr`、嵌套 struct/array；不能是 `val`。

构造：

```scheme
(make S (f e) ...)      ; 必须恰好覆盖所有字段一次；字段按书写顺序求值
(make-zero S)           ; 全零（含 padding）
```

### 4.3 字段与 place

```scheme
(field-ref p f)                 ; 读/写字段
(set! (field-ref p f) v)
(get-addr (field-ref p f))      ; &p.f，结果 (ptr field-type)

(index-ref a i)                 ; 读/写数组元素
(set! (index-ref a i) v)
(get-addr (index-ref a i))      ; &a[i]

(get-addr x)                    ; 变量地址，结果 (ptr τ)
(deref p)                       ; p : (ptr S) → S 的 place
(deref raw S)                   ; raw : addr 的显式逃生口
```

- `field-ref` / `index-ref` 的 base 是 place；字段/元素类型由 base 类型推断。
- `(field-ref (deref pp) f)` 等价于 C 的 `pp->f`。
- raw 地址访问必须显式 `(deref raw S)`；不存在 3 参 `field-ref`、`index-ref`，也不存在 `field-addr` / `index-addr`。
- `(get-addr ...)` 只取地址，不读取存储；未初始化变量也可以取址。

### 4.4 整体赋值、传参与返回

```scheme
(define-var (Point p) (make Point (x 1) (y 2)))
(set! p q)                         ; 整体复制
(define-fun id ((Point p)) Point
  (return p))                      ; 按值传参、按值返回
```

- 被调方拿到参数副本；修改参数不影响调用者。
- 聚合返回使用 hidden sret 指针：调用者提供返回槽，被调方复制到该槽（`04 §4`）。
- 尾调用把当前函数的 sret 指针继续转发给目标函数。
- **聚合赋值/传参/返回只允许完全相同的聚合类型**：struct 按 nominal，array 按元素类型 + 长度。不同聚合类型即使布局相同也不可赋值；需要跨类型/跨布局复制时，用户逐字段/逐元素手动实现。
- 编译器不提供 layout-compatible 聚合赋值或通用 memmove；v1 的聚合复制使用前向字节复制，源/目标部分重叠由用户自行避免。

### 4.5 定值

- 标量：按变量。
- struct：按字段路径递归；读整个 struct 要求所有字段已定值；读字段只要求该字段已定值。
- array：作为叶子存储，不参与逐元素定值；元素读写不因未初始化而拒绝（未初始化读取是未定义行为，和 C 一致）。
- `get-addr` 不读值，不触发定值检查。

### 4.6 array

```scheme
(define-var ((array b8 16) buf) (make-zero (array b8 16)))
(array-of b8 1 2 3)                ; 长度由元素个数决定
(set! (index-ref buf i) v)
```

- `array` 是值聚合：可整体赋值、按值传参、按值返回；没有隐式 array→ptr 退化。
- 元素类型只能是标量、`addr`、`(ptr τ)`、`lambda-ptr`、嵌套 struct/array。
- `stride = align(sizeof(τ), alignof(τ))`；`sizeof = stride * n`；`align = alignof(τ)`。
- 下标是 `b64`，不做边界检查（越界为未定义行为）。
- 取地址必须显式 `(get-addr a)` / `(field-ref ...)` / `(index-ref ...)`。

### 4.7 与 Scheme struct 的边界

Scheme struct 是 GC 对象（有 header/type tag，字段是 tagged word）。`rt` 只能在一个**无分配区**（06 §1.3）里用 `(unsafe-borrow v)` + `object-as-layout` 观察其 raw 字段。

## 5. vasm（`asm`）

虚拟寄存器的直线指令块，由后端负责寄存器分配与物理发射。本节只讲表达式级 `(asm ...)`；独立 `asm` module（扁平 `text`，有自己的 `label`/`la`/`j`）见 `12 §2.3`。

```scheme
(asm
  (bind ((in x a) (in base p) (temp t (b64)) (out y r)))
  (effects :memory)
  (add t a 1)
  (load 8 r p t))
```

### 5.1 指令（v1 直线，无 label、无 branch）

```
(move d s) (li d imm)
(add|sub|and|or|xor d a b)  (shl|shr|sar d a b)  (mul|div|rem d a b)
(cmp cc d a b)
(load size d addr off)  (store size addr off s)   ; off : imm | vreg
(fence) (ecall)
(fixed-reg vreg preg)
```

- bind 是 S-表达式，**操作在前**：
  - `(in in-var asm-var)`：rt 变量 → asm vreg；
  - `(out out-var asm-var)`：asm vreg → rt 变量；
  - `(inout io-var asm-var)`：双向。
- `in` / `out` / `inout` 只写 rt 变量名；vreg 类型从该变量的声明类型推断，不重复写 `(τ x)`。
- `in` / `out` / `inout` 可以引用局部变量，也可以引用本模块全局 / `require` 导入的变量 / `layout-bind` 变量；全局访问在 lower 时变成 asm 前 load、asm 后 store。
- 表达式级 vasm **不提供 `la`**：取地址用 rt 的 `get-addr`、`layout-addr` 或 `layout-bind`。asm 只补 rt 做不到的机器操作（固定寄存器、`ecall`/`ebreak`/`fence`、CSR 等）。
- asm 属于一个 BIR 基本块；解析器只解析 `bind` / `effects`，指令保持原样，不为指令做地址/名字解析。
- `in` / `out` 是**操作数约束**，不是 asm 的局部变量：rt 变量与 vreg 可以复用同一个物理寄存器；asm 是所在基本块的一部分，不是单独的作用域。
- 当前实现做全函数统一寄存器分配：BIR 槽和 asm vreg 进入同一个 machine 分配图。raw 8B 标量槽（含参数）只使用 `s0/s1/a1–a7`（`t0–t6`/`a0` 是 backend scratch，`s7–s11` 是固定角色），跨 call 用 spill/reload；asm vreg 优先用 asm-region 寄存器，其次用当前点空闲的 slot home。asm bind 指向有 home 的槽时，对应 vreg 与槽同色，边界 load/store 可省略；asm fixed 与 live 槽在配色阶段就避开冲突。未着色/`value`/聚合/取址槽仍走帧内 load/store。
- `temp` 没有 rt 绑定，类型必须显式写成 `(temp asm-var (τ))`。
- `load`/`store` 的 `size ∈ {1,2,4,8}`，必须与类型匹配。
- vreg 是 **region 级身份**：一个 `(asm ...)` 是一个独立名字作用域；不同 asm 块不共享 vreg/temp。分配作用域则是所在 BIR 基本块/函数：不同 asm 表达式的 vreg 只要 live range 不重叠，就可以复用同一个物理寄存器。
- `(fixed-reg vreg preg)` 把 vreg 钉到物理寄存器，用于 `ecall`、CSR、以及 `sfp`/`seg`/`slim`/`ap`/`lim` 这些固定寄存器。同块内不得把两个 vreg 钉到同一 `preg`。
- `fixed-reg` 当前只接受 GPR；`x0`、`x1`（`ra`）、`x2`（`sp`）是保留寄存器，不能钉住。`x3`–`x31` 可钉，包括 `s7`–`s11` 的固定角色；角色一致性由使用者保证。fixed vreg 默认 live 到 region 结束，不分析它的最后使用点。
- **vreg 名不得与物理寄存器同名**（`x0`–`x31`、ABI 别名、以及未来的 `f*`/`v*`）；`bind` 里出现 `t0`、`s10` 这类名字直接报错。vreg 名用 `a`、`tmp`、`seg`、`ap` 这类普通符号。
- **指令操作数只能写 vreg**。物理寄存器只能出现在 `fixed-reg` 的第二个参数；指令里出现未声明的物理寄存器（如 `(add a s10 n)`）直接报错。`x0`/`zero` 例外，作为常量零使用。
- 访问上下文寄存器时，先建一个 vreg，再 `fixed-reg`：

```scheme
(asm
  (bind ((temp seg (addr))
         (temp ap  (addr))))
  (fixed-reg seg s7)
  (fixed-reg ap  s10)
  (effects)
  (add ap ap seg))
```

- `temp` 只在当前 asm region 内存在；不能跨 asm 块携带值。跨 region 的值请用 `in`/`out`/`inout` 经过 rt 槽，或在 rt 源码里用 `let` / `define-var`。
- `ecall` 的操作数由块内自行搬到 `a0-a7`；CSR 指令的 `rd`/`rs1` 就是普通 GPR vreg。
- 表达式级 vasm 指令块禁止任何控制转移：普通/压缩分支、跳转、调用、返回，以及 `mret`/`sret` 等特权返回。asm 内部是直线块，控制流只来自 BIR CFG（module 级 `asm` 的 `j` 是另一套语法，见 `12 §2.3`）。

### 5.1.1 A 扩展与 Zicsr

当前直接支持 GPR-only 的 A 扩展和 Zicsr 指令；指令仍用 `riscv-opcodes` 的 **native 操作数顺序**，不是 GAS 顺序。

```scheme
;; A 扩展（suffix .aq/.rl/.aqrl 属于助记符）
(amoadd.d.aqrl rd rs1 rs2)     ; rd=旧值，rs1=地址，rs2=操作数
(lr.d.aq rd rs1)
(sc.d.rl rd rs1 rs2)

;; CSR
(csrr  rd csr)
(csrw  rs1 csr)
(csrrw rd rs1 csr)
(csrrs rd rs1 csr)
(csrrc rd rs1 csr)
(csrrwi rd csr zimm5)
(csrwi csr zimm5)

(fence) (fence.i) (ecall) (ebreak)
```

- CSR 名可用 `riscv-compiler` 的表（如 `mstatus`、`mscratch`），也可用 `0..4095` 整数。
- `lr/sc` 的失败重试不在 asm 块内做；用 BIR `while` 包住 asm 块，`sc` 的状态经 `out`/`inout` 返回。
- 原子/CSR 的寄存器读写仍由 `instruction-effects` 计算；内存/CSR/trap 效果由 `(effects ...)` 声明并在 vasm 校验。
- 向量（V）尚未支持：需要独立的 vector 寄存器类、LMUL 分组、`vl`/`vtype` 状态与 `mstatus.VS` 策略，不能只按 GPR 透传。

### 5.2 effects

```
:memory-read | :memory-write | :memory | :trap
:csr-read | :csr-write | :csr
```

- `:memory` = `:memory-read` + `:memory-write`；`:csr` = `:csr-read` + `:csr-write`。
- 声明必须覆盖指令实际效果，编译器检查；多声明允许。
- AMO 要求 `:memory`；LR 要求 `:memory-read`；SC 要求 `:memory-write`；`fence`/`fence.i` 要求 `:memory`；`ecall`/`ebreak` 要求 `:trap`；CSR 指令要求 `:csr` 或对应的 read/write。

### 5.3 读写扫描

```
uses = { source | mode ∈ {in, inout} }
defs = { source | mode ∈ {out, inout} }
```

用于 liveness 与效果检查；**不是** GC 栈映射。**R8** `rt` 帧由 `layout` 描述符描述；运行时库实现的 GC 可按与 scheme 帧相同的规则读取（`val` 槽 tag 检查，其余 raw 跳过）。`rt` 编译器不插入扫描/safepoint；vasm 的读写集合不参与 GC。编译器另外检查：每个 vreg 首次使用前已初始化、`out`/`inout` 在块尾已赋值、`temp` 不映射到外部变量、effects 与实际指令一致。

### 5.4 物理层校验

`riscv-compiler/tools/instruction-effects`：

```racket
(instruction-effect insn)  (instruction-read-registers insn)
(instruction-write-registers insn)  (effect->data effect)
```

vasm 降到物理指令后逐条计算读写集合，与 vasm 声明的 uses/defs、`fixed-reg`、effects 校验，并计算调用点的 clobber 集合。该接口给出寄存器与 CSR，不含内存位置。

---

