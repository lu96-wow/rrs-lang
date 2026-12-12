# 08 · 管道：core-expr、类型检查、槽分类、BIR、lowering

> `07` 定义了 `rt` 的表面语法、类型集合与宿主接口。本文定义它**中间那一段**：
> 表面 → core-expr → 类型检查 → 槽分类 → lower → BIR。
>
> `rt` 与 `scheme` 在此**收敛到同一个 `code` 形态与同一套 BIR**，差别只在类型系统与可用形式。

---

## 1. 位置

```
                ┌── scheme ──  surface → expand → parse → static ──┐
                │                                                  ├→ 槽分类 → lower → BIR
                └── rt ──────  surface → parse ────────→ typecheck ┘
```

| 阶段 | `scheme` | `rt` |
|---|---|---|
| 展开（宏、scope、卫生） | ✔ | ✔（复用同一套，绑定器语法不同） |
| 静态展开与常量折叠 | ✔ | ✘ |
| **类型检查** | ✘ | **✔**（本文 §3） |
| 槽分类 | ✔（`02 §2`） | ✔（`02 §2` + **R3**） |
| lower | 本文 §5 的 BIR | 同 |

`rt` 复用前端的 scope / 绑定 / `resolve`（`01 §3`），因此名字到 `key` 的解析规则完全相同；差别只在绑定器写作 `(τ name)`。

---

## 2. core-expr

```racket
(struct rt-module      (path types structs inits defs exports))
;; types   : 所有 struct / layout-struct 声明，提升到模块级
;; structs : 类型名 -> struct type
;; inits   : 模块体中的顶层表达式；非字面量初值待定（T3）
;; defs    : define-var / define-fun
;; exports : provide 列出的名字

(struct define-var-expr  (type key init))            ; init 可为 #f
(struct define-fun-expr  (key formals ret body))     ; formals = (listof (τ key))
(struct assign-expr      (type target rhs))          ; target : place
(struct if-expr          (type test then else))
(struct when-expr        (type test body))            ; 单分支；body 是块，结果恒为 void
(struct while-expr       (type test body))
(struct return-expr      (type value))               ; value 可为 #f（void 函数）
(struct begin-expr       (type exprs))               ; 块：顶层所有 define-var 构成定义区
(struct call-expr        (type target rands))        ; target = define-fun 的 module symbol（静态）
(struct lambda-ptr-expr  (type target))             ; target = define-fun key；产出入口地址
(struct call-ptr-expr    (type target rands key))   ; target : (lambda-ptr f)；key = f（typecheck 填充）
(struct prim-app-expr    (type prim rands))          ; 04 §6.2
(struct asm-expr         (type bind effects instrs))
(struct var-ref-expr     (type key))
(struct void-expr        (type))                     ; 内部无值占位，不是字面量
(struct literal-expr     (type datum))               ; 整数 / #t / #f
;; place / aggregate 节点
(struct field-ref-expr   (type base struct field))
(struct index-ref-expr   (type base array-type index))
(struct deref-expr       (type base target))
(struct addr-of-expr     (type place))
(struct make-expr        (type struct fields))       ; fields : (listof (field-hname expr))
(struct zero-expr        (type))                     ; make-zero
(struct array-of-expr    (type elem exprs))          ; type 是 array 类型
```

- 每个表达式节点有 `type` 字段，由 `parse` 置 `#f`、由 `typecheck` 填满。
- **place** 是 `var-ref` / `field-ref` / `index-ref` / `deref`；`set!` 与 `get-addr` 接受任意 place。
- 聚合表达式（`make` / `make-zero` / `array-of` / 聚合 `field-ref` / `index-ref` / `deref`）在值上下文 materialize 到临时聚合槽；在 place 上下文保留地址。
- **没有 lambda 表达式节点**：`lambda` 只出现在 `define-fun-expr` 的 RHS 位置，`parse` 直接把它折进 `define-fun-expr`。
- **没有闭包**：`call-expr` 的 `target` 是编译期已知的 `define-fun` key；`call-ptr-expr` 的目标由 `(lambda-ptr f)` 静态类型确定，lower 为直接调用，不读运行时描述符。`lambda-ptr` 不携带环境。
- 模块级 `key` 是 `module-symbol` struct `(labels space kind type)`（`12 §3`）；块内局部 `key` 仍是唯一 fixnum/gensym。导入绑定解析到原始 module-symbol，不产生新 key。
- 模块体 = `structs` + `defs` + `inits`；`defs` 的顺序即本模块全局槽的初始化顺序。多个模块按 `12 §8` 的拓扑序初始化（provider 先于 dependent）。

### 2.1 块与作用域

`begin` 是一个块：

- 表面 `define` 在声明位置先归一成 `define-var` / `define-fun`（`07 §3.1`）；
  core-expr 与以下各层只认识后两者。
- 该 block 顶层出现的所有 `define-var` 构成**定义区**，不要求连续；
- 定义区名字先全部绑定（letrec 绑定语义），initializer 按源码顺序在声明位置执行；
- 允许在声明前 `set!`；读取尚未初始化的变量仍由 core CFG 的定值分析报错；
- `let` 是它的糖：`(let (((τ x) e) ...) body)` → `(begin (define-var (τ x) e) ... body)`，`x` 由卫生机制产生新 `key`。

**`define-fun` 只在模块级**，块内不能定义函数；块顶层的表面 `define` 只能归一成
`define-var`，否则报错。这与"函数静态、无闭包"一致。

---

## 3. 类型检查

**R9** `typecheck : rt-module → rt-module`，位于 parse 之后、槽分类之前，填满每个节点的 `type`，并检查定值。除受限 `bnum` 属性变量的统一外不做任何推断（`07 §2`）。导入的类型/值带原始 module-symbol 的 `type` struct（`12 §3`）；跨模块类型相等按 type struct（nominal label chain / 结构），不按文本名。类型引用 `(struct (base Point))` 通过 `label-index-lookup-type` 查表（`12 §3.1`）。

### 3.1 规则

| 形式 | 规则 |
|---|---|
| 字面量整数 | 受限 `bnum` 属性变量；由上下文统一求解，未约束时默认 `s64`；收口后检查值是否落在 `(width, signed?)` 范围内（`07 §2.2`） |
| `#t`/`#f` | `bool` |
| `var-ref` | 绑定处声明的类型 |
| `assign` | `target` 是 place；`rhs` 类型必须等于 target 类型；结果 `void`；聚合整体赋值只允许完全相同的聚合类型 |
| `if` | `test : bool`；`type = join(then, else)`；两分支类型必须一致 |
| `when` | `test : bool`；`body` 是块，任意类型；结果 `void` |
| `while` | `test : bool`；`body` 任意；结果 `void` |
| `return` | 有值：类型必须等于 `define-fun` 的返回类型；无值：返回类型必须是 `void` |
| `begin` | 非末项任意（丢弃）；结果 = 末项类型 |
| `call` | `rands` 类型必须与 `define-fun` 的形参类型逐一相等（聚合按值）；结果 = 其返回类型 |
| `lambda-ptr` | `target` 是静态 `define-fun`；结果类型 = `(lambda-ptr f)` |
| `call-ptr` | `target : (lambda-ptr f)`；实参按 f 的签名逐一相等；结果 = f.ret；lower 为直接 call |
| `prim-app` | 按 `06 §1.2` 的签名表 |
| `field-ref` | base 是 struct place；字段存在；结果 = 字段类型 |
| `index-ref` | base 是 array place；下标 `b64`；结果 = 元素类型 |
| `deref` | `(deref p)` 要求 `p : (ptr S)`；`(deref raw S)` 要求 `raw : addr`；结果为 `S` 的 place |
| `addr-of` | 任意 place；结果 = `(ptr τ)`；不读取存储 |
| `make` | 字段恰好覆盖一次；每个字段类型相等；结果 = struct 类型 |
| `make-zero` | 类型必须是 struct/array；结果 = 该类型 |
| `array-of` | 元素类型相等；长度 = 数组长度；结果 = array 类型 |
| `truncate`/`zext`/`sext`/`bitcast` | 目标/源是 bnum；`bitcast` 也允许 `addr` / `(ptr τ)` / `lambda-ptr` 的 64 位重解释；宽度/符号关系按 `07 §2.3` |
| `asm` | 由 `bind` 的 vreg 类型决定；`out` 变量类型必须与结果类型匹配 |

`join`：`join(τ, τ) = τ`；`join(τ, never) = τ`；`join(never, never) = never`；否则走 `unify`。整数属性变量只能绑定 `bnum`，因此 literal 不能在 `if`/`join` 中静默变成 `bool`/`ptr`/`struct`（`07 §2`）。`never` 是每个类型的子类型（吸收规则见 `07 §3.2`）。

聚合赋值/实参/返回值要求**完全相同的聚合类型**（struct nominal，array 元素+长度）。不同聚合类型即使布局相同也不做隐式转换；跨类型/跨布局复制由用户手动逐字段/逐元素实现。`i-copy-at` 只是同类型整体复制的内部实现，不提供 memmove 语义。

### 3.2 `val` 的限制（**R4**）

- 允许：赋值、传参、返回、`(value-tag v)`、无分配区内的 `(unsafe-borrow v)`。
- 禁止：作为 `+ - * /`、比较、移位、`if`/`while` 的条件、`field-ref`/`index-ref` 的基址或下标、`struct` 字段类型、`array` 元素类型、`define-fun` 的返回类型以外的算术语境。
- `val` 与 `b64`/`ptr` 之间**没有隐式转换**（**R3**）。

### 3.3 定值检查

**R10** 局部变量（帧槽）按前向数据流精确检查；struct 按字段路径，array 作为叶子存储：

```
IN[b]  = ⋂ IN[pred]           ; 入口块 = ∅
OUT[b] = IN[b] ∪ defs(b)
读 key 要求 key ∈ IN[b]
while：IN[body] = IN[while]（头），OUT[body] 回代到 IN[while] 求定点
       ⇒ "只在循环体内被赋值"的变量在循环之后不成立
return / never 尾调用：终止当前路径，不贡献给后继
```

**局部变量**（块内槽）：

- 块顶层所有 `define-var` 名字先绑定（letrec），不要求连续；
- initializer 按源码顺序在声明位置执行；
- 声明前允许 `set!`；首次写入可按需分配槽，后续 `define-var` 带 `init` 时在声明位置覆盖；
- `define-var` 无 `init` 只分配存储，不构成定值；读取前必须由 `init` 或 `set!` 定值；
- struct 的 `set! (field-ref s f)` 只把 `s.f` 标记为定值；读整个 `s` 要求所有字段定值；嵌套 struct 递归；
- array 是叶子存储：元素读写不参与定值分析（未初始化读取是未定义行为）；
- 定值分析按 CFG：`if` 两支都定值才在汇合后定值；`when` 只有 true 分支；`while` 体不保证循环后定值；`return` / `never` 尾调用终止路径；
- 同一 block 内重复 `define-var` 报错；嵌套 block 可遮蔽外层。

**模块级变量**（全局槽）只做**顺序**检查，不跨函数：

- `define-var` 带 `init` → 已定值；
- 省略 `init` → 必须在模块体的定义区被无条件 `set!` 一次，否则读取即报错；被 `layout-bind` 钉到 `kind mmio` 的变量例外，视为外部初始化（`11 §3.7`）。
- 函数体内对全局的读写**假定**调用者已按顺序完成初始化（C 语义）。跨函数的定值由程序员负责，编译器不检查。

**`val` 槽的未初始化**由 `03 §1.4`（**M5**）兜住：prologue 把 value 区填 `undefined`，因此即使漏查也不会让 GC 读到垃圾。

### 3.4 错误报告

类型错误与定值错误一律带 `srcloc`（来自 reader）与出错节点的源码形态。**不做**隐式转换、整数提升、符号混合；不做类型推断（除 `IntVar` 的统一）。

---

## 4. 槽分类

按 `02 §2.2` 的通用规则 + **R3**：

| 静态类型 | 槽类别 | 说明 |
|---|---|---|
| `val` | `value` | tagged word，GC 按 tag 扫描 |
| `addr`、`(ptr τ)`、`lambda-ptr`、`b8..b64`、`s8..s64`、`bool` | `raw` | 不扫描 |
| `void` / `never` | 不占槽 | 无值 |
| `S`（struct） / `(array τ n)` | `raw`，占 `sizeof` 字节 | 值聚合；不参与 RA，见 §4.1 |

- 同一 `key` 若在不同路径上有多个写入，仍需 `join`；但 `rt` 的 `key` 有声明类型，因此结果恒等于声明类型对应的类别。
- `rt` 没有装箱：没有 `boxed?`，`code-expr.free` 恒为空。

### 4.1 聚合类型占位

raw 区内所有槽都按声明类型的真实 `size`/`align` 放置：

```text
raw 区 = 标量/addr/(ptr τ)/bool/聚合，按各自 size/align 依次放置
```

**R11** 聚合类型只占 raw 区、按 `align` 对齐；内含 `val` 是类型错误。

- BIR 层的标量值统一为 64 位规范值；`slot-load` 按类型扩展，`slot-store` 按类型截断。
- `layout` 的 `raw-n` 是 `ceil(raw-size / 8)` 的兼容字段；raw 区不被 GC 扫描。
- `frame-size` 按 16 字节对齐。
- `layout` 另外带 **`slot-map : key → (region, offset, size)`**（`03 §1.3` 的 `param-slot[]` 是它在形参上的特化）。`slot-map` 只收录带 key 的局部/参数，供 key 查询；临时槽不进这张表。
- 实现侧的 `frame-layout` 另有全部槽的列表（含临时槽），供寄存器分配与 prologue 使用；它不是 `layout` 描述符的字段，也不改变本节语义。
- GC 完全不扫描 raw 区，因此不需要知道聚合的内部布局（**R4** 已保证聚合内没有 GC 指针）。

### 4.2 `get-addr` 与地址稳定性

`(get-addr place)` 给出 place 的 `(ptr τ)`。因为**段不移动**（**M14**），栈上地址在对象（段）生命期内稳定，所以 `get-addr` 的结果跨 GC 有效。

但 C 语义同样适用：把局部地址传给会保存它的被调方，是程序员的责任；帧销毁后该指针悬空。

---

## 5. BIR（两 profile 的共同目标）

```
bir-module := (module globals code ...)
code       := (code sym params ret layout fsize blocks)
blocks     := (label: instr ...) ...
operand    := slot | imm | global-sym | code-sym | label
;; global-sym 是 module-symbol struct；模块级函数的 code-sym 是 module-symbol；
;; 嵌套 lambda 的 code-sym 是编译器生成的 code symbol。slot 是帧内槽；label 是 code 内 label。
```

槽级、块结构、有 label 与 branch、**没有虚拟寄存器**（寄存器只在指令选择内部作短生命期 scratch）。

| 指令 | 操作数 | 产出者 |
|---|---|---|
| `(i-const dst op)` | 立即数 / 符号 / label | 两方 |
| `(i-mov dst src)` | | 两方 |
| `(i-load type dst addr off)` / `(i-store type addr off src)` | `off : imm \| slot` | 两方 |
| `(i-copy-at dst src size)` | 两个地址槽指向的内存按字节复制 | 两方（聚合） |
| `(i-zero dst type)` | 聚合槽清零 | 两方（聚合） |
| `(i-addrof dst slot)` / `(i-addr dst base off)` | 帧槽地址 / 指针加偏移 | 两方（place） |
| `(i-binop op dst a b)` / `(i-cmp cc dst a b)` | `op` 含 `divu`/`remu`；`cc` 含 `ltu/leu/gtu/geu` | 两方 |
| `(i-norm dst src type)` | 按 `type` 的 width/signedness 规范化窄整数 | 两方 |
| `(i-jump id)` / `(i-brz a id)` / `(i-brnz a id)` / `(i-label id)` | | 两方 |
| `(i-call dst sym rands ret-id)` / `(i-tailcall sym rands ret-id)` | 调用者已建好帧；聚合参数按值复制 | 两方 |
| `(i-ret v?)` | 标量经 `a0`；聚合经 hidden sret 指针 | 两方 |
| `(i-global-get dst sym)` / `(i-global-set sym v)` | | 两方 |
| `(i-asm bind effects instrs)` | 直插 vasm 块 | rt |
| `(i-spill slot)` / `(i-reload slot)` | RA 边界 | 两方 |
| `(box-new dst v)` / `(box-get dst b)` / `(box-set b v)` | | scheme |
| `(closure dst code free…)` | 捕获模式来自 `free-entry` | scheme |
| `(capture dst prompt)` / `(resume k v)` / `(prompt-push p h)` / `(prompt-pop)` | | scheme |
| `(make-foreign dst p)` / `(foreign-ptr dst v)` | | 两方（编译期内联的 1 条指令） |

**R13**：BIR 是两个 profile 的唯一共同目标；两者都不能绕过它直接发机器码。

### 5.1 rt 没有编译器 safepoint

`rt` 不生成 `alloc`、`capture`、`resume`，也不插入 safepoint、GC root map 或语言级
`trap`。分配器、GC 扫描和 syscall 由 `rt` 运行时库自己实现（`08 §5.1`）。
BIR 的 `call` 只是普通帧调用；`asm` 只是机器效果块。scheme 侧的 safepoint/GC
设计不得反向进入 `rt` lower。

---

## 6. lowering

`lower : rt-module → bir-module`。

| core-expr | 产出 |
|---|---|
| 模块级 `define-var` | 全局槽（key 为 module symbol）；字面量/`lambda-ptr` 初值静态放入 `data`；非字面量初值待定（`T3`） |
| 块级 `define-var` | `slot-map` 的槽；带 `init` 则一次 `mov`/`store` |
| `define-fun` | 一个 `code`：`code-desc`（`entry`/`frame-size`/`layout-ptr`/`n-param`/`flags`/`name`）+ `layout`，均入 rodata |
| `assign` | 标量 `(mov slot v)` / `(store …)`；聚合整体赋值先算地址，再 `(i-copy-at …)` |
| `var-ref` | `(mov dst slot)`；全局 → `(global-get)` |
| `if` | `(br)` + 两个 label，汇合于 join label |
| `while` | 头 label + test + `(br)` + body + `(jump head)` + exit label |
| `return` | 标量 `(ret v?)`；聚合复制到 hidden sret 指向的槽（`04 §4`） |
| `call` | 建帧 6 步（`04 §3`）后 `(jump entry)`；聚合参数复制；聚合返回追加 sret 实参；尾位置 → `(tailcall …)`（`04 §5`） |
| `lambda-ptr` | 产出函数入口地址常量（`(const dst entry-label)`） |
| `call-ptr` | 目标由 `(lambda-ptr f)` 类型确定；直接 lower 为 `(call f …)` / `(tailcall f …)` |
| `prim-app` | 按签名展开为 `binop`/`load`/`store`/`call rt.*`；整数按 bnum 属性选 `divu/remu`、`ltu/leu/gtu/geu`，窄整数插入 `norm` |
| `field-ref` / `index-ref` | scalar：地址 + `load`/`store`；aggregate：地址 + `i-copy-at` |
| `make` / `make-zero` / `array-of` | 临时聚合槽 + 逐字段/元素写入 / `i-zero` |
| `deref` / `addr-of` | 指针 place；aggregate 读时复制到临时槽 |
| `asm` | 直插 `(asm …)`，`fixed-reg` 绑定 `s7`–`s11` |
| `begin` | 顺序展开 |

- **所有 `rt` 函数都产出 `code-desc` 与 `layout`**，因此它们是普通的 scheme 帧（**R8**、**R12**）。
- 指令选择、寄存器分配、`sp`/`sfp` 的具体编码不在本文。

### 6.1 与 `scheme` 的收敛点

两 profile 的定位、差异与共用 ABI 总览见 `00`；本节只列管道层的收敛项。

| 项 | `scheme` | `rt` | 是否共享 |
|---|---|---|---|
| 帧头、`layout`、段 | 同 | 同 | ✔ |
| `code-desc` | 同 | 同 | ✔ |
| 调用/返回/尾调用/溢出/下溢 | 同 | 同 | ✔ |
| BIR | 同 | 同 | ✔ |
| 槽类别规则 | 同（02 §2） | 同（+ 类型决定） | ✔ |
| 值表示 | tagged word | `val` = tagged word | ✔ |
| 类型系统 | 无 | 有 | ✘ |
| 闭包 / box / 延续 / prompt | 有 | 无 | ✘ |
| `asm` | 无 | 有 | ✘ |

**R12**：`scheme` 的 `code` 与 `rt` 的 `code` 同构 —— 同一 `code-desc` 布局、同一 `layout`、同一帧约定。这是"同一个地址空间、同一套 ABI"的落地形式。

---

## 7. 本文新增的不变量

已并入 `README §5`（R9–R14、R18–R19）：

| ID | 不变量 |
|---|---|
| R9 | 类型检查在 parse 之后、槽分类之前；每个表达式有确定静态类型；除受限 `bnum` 属性变量统一外不做推断（`07 §2`） |
| R10 | 局部定值按前向数据流精确检查（含 `while` 定点）；模块级定值只做顺序检查，不跨函数 |
| R11 | 聚合类型（struct/array）只占 raw 区、按 `align` 对齐；内含 `val` 为类型错误 |
| R12 | `rt` 的 `code` 与 `scheme` 的 `code` 同构（同一 `code-desc`/`layout`/帧约定） |
| R13 | BIR 是两 profile 的唯一共同目标（槽级 + label/branch，无虚拟寄存器） |
| R14 | `rt` 编译器不生成 safepoint；`asm` 不参与 GC |
| R18 | 聚合值语义：赋值/传参/返回复制；无隐式 array→ptr 退化 |
| R19 | 聚合槽不参与 RA；`i-copy-at` / `i-zero` 是聚合整体操作 |
