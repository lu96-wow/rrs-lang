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
(struct rt-module      (path structs inits defs))
;; structs : 所有 struct / layout-struct 声明，提升到模块级
;; inits   : 模块体中的顶层表达式，按序执行一次（包装为 rt.__init）
;; defs    : define-var / define-fun

(struct define-var-expr  (type key init))            ; init 可为 #f
(struct define-fun-expr  (key formals ret body))     ; formals = (listof (τ key))
(struct assign-expr      (type key rhs))             ; set!
(struct if-expr          (type test then else))
(struct when-expr        (type test body))            ; 单分支；body 是块，结果恒为 void
(struct while-expr       (type test body))
(struct return-expr      (type value))               ; value 可为 #f（void 函数）
(struct begin-expr       (type exprs))               ; 块：顶层所有 define-var 构成定义区
(struct call-expr        (type target rands))        ; target = define-fun 的 module symbol（静态）
(struct lambda-ptr-expr  (type target))             ; target = define-fun key；产出 code-desc 地址
(struct call-ptr-expr    (type target rands))        ; target : lambda-ptr 表达式；间接调用
(struct prim-app-expr    (type prim rands))          ; 04 §6.2
(struct asm-expr         (type bind effects instrs))
(struct trap-expr        (type code))
(struct var-ref-expr     (type key))
(struct void-expr        (type))                     ; 内部无值占位，不是字面量
(struct literal-expr     (type datum))               ; 整数 / #t / #f
```

- 每个表达式节点有 `type` 字段，由 `parse` 置 `#f`、由 `typecheck` 填满。
- **没有 lambda 表达式节点**：`lambda` 只出现在 `define-fun-expr` 的 RHS 位置，`parse` 直接把它折进 `define-fun-expr`。
- **没有闭包**：`call-expr` 的 `target` 是编译期已知的 `define-fun` key；间接调用走 `call-ptr-expr`，不是闭包调用。`lambda-ptr` 只携带代码，不携带环境。需要上下文的回调显式传 `ctx` 参数（`07 §3.3`）。
- 模块级 `key` 是 `module-symbol` struct `(labels space kind type)`（`12 §3`）；块内局部 `key` 仍是唯一 fixnum/gensym。导入绑定解析到原始 module-symbol，不产生新 key。
- 模块体 = `structs` + `defs` + `inits`；`defs` 的顺序即本模块全局槽的初始化顺序。多个模块按 `12 §8` 的拓扑序初始化（provider 先于 dependent）。

### 2.1 块与作用域

`begin` 是一个块：

- 表面 `define` 在声明位置先归一成 `define-var` / `define-fun`（`07 §3.1`、`0017`）；
  core-expr 与以下各层只认识后两者。
- 该 block 顶层出现的所有 `define-var` 构成**定义区**，不要求连续；
- 定义区名字先全部绑定（letrec 绑定语义），initializer 按源码顺序在声明位置执行；
- 允许在声明前 `set!`；读取尚未初始化的变量仍由 core CFG 的定值分析报错；
- `let` 是它的糖：`(let (((τ x) e) ...) body)` → `(begin (define-var (τ x) e) ... body)`，`x` 由卫生机制产生新 `key`。

**`define-fun` 只在模块级**，块内不能定义函数；块顶层的表面 `define` 只能归一成
`define-var`，否则报错。这与"函数静态、无闭包"一致。

---

## 3. 类型检查

**R9** `typecheck : rt-module → rt-module`，位于 parse 之后、槽分类之前，填满每个节点的 `type`，并检查定值。除受限 `bnum` 属性变量的统一外不做任何推断（`0014`）。导入的类型/值带原始 module-symbol 的 `type` struct（`12 §3`）；跨模块类型相等按 type struct（nominal label chain / 结构），不按文本名。类型引用 `(struct (base Point))` 通过 `label-index-lookup-type` 查表（`12 §3.1`）。

### 3.1 规则

| 形式 | 规则 |
|---|---|
| 字面量整数 | 受限 `bnum` 属性变量；由上下文统一求解，未约束时默认 `s64`；收口后检查值是否落在 `(width, signed?)` 范围内（`07 §2.2`、`0014`） |
| `#t`/`#f` | `bool` |
| `var-ref` | 绑定处声明的类型 |
| `assign` | `rhs` 类型必须等于 `key` 声明类型；结果 `void` |
| `if` | `test : bool`；`type = join(then, else)`；两分支类型必须一致 |
| `when` | `test : bool`；`body` 是块，任意类型；结果 `void` |
| `while` | `test : bool`；`body` 任意；结果 `void` |
| `return` | 有值：类型必须等于 `define-fun` 的返回类型；无值：返回类型必须是 `void` |
| `begin` | 非末项任意（丢弃）；结果 = 末项类型 |
| `call` | `rands` 类型必须与 `define-fun` 的形参类型逐一相等；结果 = 其返回类型 |
| `lambda-ptr` | `target` 是静态 `define-fun`；结果类型 = `(lambda-ptr (τformals ...) τret)` |
| `call-ptr` | `target : (lambda-ptr (τarg ...) τret)`；实参逐一相等；结果 = `τret` |
| `prim-app` | 按 `06 §1.2` 的签名表 |
| `truncate`/`zext`/`sext`/`bitcast` | 目标/源都是 bnum；宽度/符号关系按 `07 §2.3`（`0014`） |
| `trap` | `never` |
| `asm` | 由 `bind` 的 vreg 类型决定；`out` 变量类型必须与结果类型匹配 |

`join`：`join(τ, τ) = τ`；`join(τ, never) = τ`；`join(never, never) = never`；否则走 `unify`。整数属性变量只能绑定 `bnum`，因此 literal 不能在 `if`/`join` 中静默变成 `bool`/`ptr`/`struct`（`0014`）。`never` 是每个类型的子类型（吸收规则见 `07 §3.2`）。

### 3.2 `val` 的限制（**R4**）

- 允许：赋值、传参、返回、`(value-tag v)`、无分配区内的 `(unsafe-borrow v)`。
- 禁止：作为 `+ - * /`、比较、移位、`if`/`while` 的条件、`field-ref`/`index-ref` 的基址或下标、`struct` 字段类型、`array` 元素类型、`define-fun` 的返回类型以外的算术语境。
- `val` 与 `b64`/`ptr` 之间**没有隐式转换**（**R3**）。

### 3.3 定值检查

**R10** 局部变量（帧槽）按前向数据流精确检查：

```
IN[b]  = ⋂ IN[pred]           ; 入口块 = ∅
OUT[b] = IN[b] ∪ defs(b)
读 key 要求 key ∈ IN[b]
while：IN[body] = IN[while]（头），OUT[body] 回代到 IN[while] 求定点
       ⇒ "只在循环体内被赋值"的变量在循环之后不成立
return / trap：终止当前路径，不贡献给后继
```

**局部变量**（块内槽）：

- 块顶层所有 `define-var` 名字先绑定（letrec），不要求连续；
- initializer 按源码顺序在声明位置执行；
- 声明前允许 `set!`；首次写入可按需分配槽，后续 `define-var` 带 `init` 时在声明位置覆盖；
- `define-var` 无 `init` 只分配存储，不构成定值；读取前必须由 `init` 或 `set!` 定值；
- 定值分析按 CFG：`if` 两支都定值才在汇合后定值；`when` 只有 true 分支；`while` 体不保证循环后定值；`return` / `trap` 终止路径；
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
| `ptr`、`lambda-ptr`、`b8..b64`、`s8..s64`、`bool` | `raw` | 不扫描 |
| `void` / `never` | 不占槽 | 无值 |
| `(struct S)` / `(array τ n)` | `raw`，占 `sizeof` 字节 | 见 §4.1 |

- 同一 `key` 若在不同路径上有多个写入，仍需 `join`；但 `rt` 的 `key` 有声明类型，因此结果恒等于声明类型对应的类别。
- `rt` 没有装箱：没有 `boxed?`，`code-expr.free` 恒为空。

### 4.1 聚合类型占位

raw 区内所有槽都按声明类型的真实 `size`/`align` 放置：

```text
raw 区 = 标量/ptr/bool/聚合，按各自 size/align 依次放置
```

**R11** 聚合类型只占 raw 区、按 `align` 对齐；内含 `val` 是类型错误。

- BIR 层的标量值统一为 64 位规范值；`slot-load` 按类型扩展，`slot-store` 按类型截断。
- `layout` 的 `raw-n` 是 `ceil(raw-size / 8)` 的兼容字段；raw 区不被 GC 扫描。
- `frame-size` 按 16 字节对齐。
- `layout` 另外带 **`slot-map : key → (region, offset, size)`**（`03 §1.3` 的 `param-slot[]` 是它在形参上的特化）。`slot-map` 只收录带 key 的局部/参数，供 key 查询；临时槽不进这张表。
- 实现侧的 `frame-layout` 另有全部槽的列表（含临时槽），供寄存器分配与 prologue 使用；它不是 `layout` 描述符的字段，也不改变本节语义。
- GC 完全不扫描 raw 区，因此不需要知道聚合的内部布局（**R4** 已保证聚合内没有 GC 指针）。

### 4.2 `get-addr` 与地址稳定性

`(get-addr x)` 给出局部变量的 `ptr`。因为**段不移动**（**M14**），栈上地址在对象（段）生命期内稳定，所以 `get-addr` 的结果跨 GC 有效。

但 C 语义同样适用：把局部地址传给会保存它的被调方，是程序员的责任；帧销毁后该 `ptr` 悬空。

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
| `(const dst op)` | 立即数 / 符号 / label | 两方 |
| `(mov dst src)` | | 两方 |
| `(load size dst addr off)` / `(store size addr off src)` | `off : imm \| slot` | 两方 |
| `(binop op dst a b)` / `(cmp cc dst a b)` | `op` 含 `divu`/`remu`；`cc` 含 `ltu/leu/gtu/geu` | 两方 |
| `(norm dst src type)` | 按 `type` 的 width/signedness 规范化窄整数 | 两方（`0015`） |
| `(jump l)` / `(br cc l)` / `(label l)` | | 两方 |
| `(call sym new-frame)` / `(tailcall sym new-frame)` | 调用者已建好帧 | 两方 |
| `(call-ptr target new-frame)` / `(tailcall-ptr target new-frame)` | `target : lambda-ptr`；间接调用/尾调用 | 两方 |
| `(ret v?)` | | 两方 |
| `(alloc dst size)` | 分配（safepoint） | 两方 |
| `(box-new dst v)` / `(box-get dst b)` / `(box-set b v)` | | scheme |
| `(closure dst code free…)` | 捕获模式来自 `free-entry` | scheme |
| `(global-get dst sym)` / `(global-set sym v)` | | 两方 |
| `(capture dst prompt)` / `(resume k v)` / `(prompt-push p h)` / `(prompt-pop)` | | scheme |
| `(make-foreign dst p)` / `(foreign-ptr dst v)` | | 两方（编译期内联的 1 条指令） |
| `(asm bind effects instr…)` | 直插 vasm 块 | rt |
| `(trap code)` | `never` | 两方 |

**R13**：BIR 是两个 profile 的唯一共同目标；两者都不能绕过它直接发机器码。

### 5.1 safepoint 判定

**safepoint = 任何可能分配的指令**：

- `(alloc …)`；
- `(call …)`，除非被调标记为 `nofree`（`rt.alloc`/`rt.gc` 之外、且其 body 内无 `alloc` 与 `call` 的纯运行时函数可标 `nofree`）；
- `(capture …)` / `(resume …)`：按 `03 §2` 的第三处 safepoint。

由此 **R6**（无分配区）在 BIR 上是**可判定**的：区内不得出现 safepoint 指令，一次线性扫描即可。

`asm` 不是 safepoint：v1 的 vasm 没有 `call`/`alloc`（`07 §5.1`），因此不会触发 GC。**R14**。

---

## 6. lowering

`lower : rt-module → bir-module`。

| core-expr | 产出 |
|---|---|
| 模块级 `define-var` | 全局槽（key 为 module symbol）；`init` 在 `rt.__init` 中按序 `(global-set sym v)` |
| 块级 `define-var` | `slot-map` 的槽；带 `init` 则一次 `mov`/`store` |
| `define-fun` | 一个 `code`：`code-desc`（`entry`/`frame-size`/`layout-ptr`/`n-param`/`flags`/`name`）+ `layout`，均入 rodata |
| `assign` | `(mov slot v)`；聚合/字段赋值走 `(store …)` |
| `var-ref` | `(mov dst slot)`；全局 → `(global-get)` |
| `if` | `(br)` + 两个 label，汇合于 join label |
| `while` | 头 label + test + `(br)` + body + `(jump head)` + exit label |
| `return` | `(ret v?)` → 返回序列（`04 §4`） |
| `call` | 建帧 6 步（`04 §3`）后 `(jump entry)`；尾位置 → `(tailcall …)`（`04 §5`） |
| `lambda-ptr` | 产出 `code-desc` 地址常量（`(const dst (lambda-desc . label))`） |
| `call-ptr` | 从 `lambda-ptr` 读 `code-desc`，用运行期 `layout` 的 `param-slot[i]` 建帧；尾位置 → `(tailcall-ptr …)` |
| `prim-app` | 按签名展开为 `binop`/`load`/`store`/`call rt.*`；整数按 `0014` 属性选 `divu/remu`、`ltu/leu/gtu/geu`，窄整数插入 `norm`（`0015`） |
| `asm` | 直插 `(asm …)`，`fixed-reg` 绑定 `s7`–`s11` |
| `trap` | `(trap code)` |
| `begin` | 顺序展开 |

- **所有 `rt` 函数都产出 `code-desc` 与 `layout`**，因此它们是普通的 scheme 帧（**R8**、**R12**）。
- 指令选择、寄存器分配、`sp`/`sfp` 的具体编码不在本文。

### 6.1 与 `scheme` 的收敛点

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

已并入 `README §5`（R9–R14）：

| ID | 不变量 |
|---|---|
| R9 | 类型检查在 parse 之后、槽分类之前；每个表达式有确定静态类型；除受限 `bnum` 属性变量统一外不做推断（`0014`） |
| R10 | 局部定值按前向数据流精确检查（含 `while` 定点）；模块级定值只做顺序检查，不跨函数 |
| R11 | 聚合类型（struct/array）只占 raw 区、按 `align` 对齐；内含 `val` 为类型错误 |
| R12 | `rt` 的 `code` 与 `scheme` 的 `code` 同构（同一 `code-desc`/`layout`/帧约定） |
| R13 | BIR 是两 profile 的唯一共同目标（槽级 + label/branch，无虚拟寄存器） |
| R14 | `asm` 块不是 safepoint（v1 vasm 无 `call`/`alloc`） |
