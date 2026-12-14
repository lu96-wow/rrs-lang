# rt 重建：总体设计

> 状态：总体设计稿，待评审。目标是 `compiler-rebuild/`。
> 本文只定**主干、边界与数据契约**；控制/函数、数据、后端各有一份细稿。
> `rt-core-rebuild.md` 是上一版“core IR + 后端”草案，保留作参考；本文件是新的入口。

---

## 0. 结论

`rt` 重建后只保留四种自己拥有的表示：typed ast、core IR、final core IR、asm。
syntax 来自宏前端，image 是后端产物。

> 当前实现进度：typed AST / storage-plan / lower v1 已在
> `compiler-rebuild/lang/rt/` 落地；declare/parse/check/storage 尚未实现。
> lower 现在先用手写 typed AST + storage-plan 验证，细节见 `rt-lower.md`。

```text
syntax                 宏前端产出
  -> typed ast         rt：名字已解析、类型已收口
  -> core IR           唯一的代码表示；block + terminator + vreg/slot
  -> final core IR     RA/materialize 之后；无 vreg
  -> asm               final IR 展开后的汇编 s-exp
  -> image             section → layout → link → encode
```

四条总原则：

1. **一个边界只出一种表示。** 不存在 `core-expr → flow-core → flow-cfg → BIR → MIR`
   这样同一条控制流被反复改写的链路。
2. **所有跨阶段数据都是 s-exp。** tagged list、symbol、integer、boolean、proper
   list；可打印、可 diff、可直接做 golden。Racket struct 只允许出现在纯算法内部，
   不能成为阶段之间的契约。
3. **阶段是纯函数。** `input -> (values output diagnostics)`；状态作为显式
   accumulator 传递，不用全局 parameter、可变 hash、`set!` 累积。
4. **确定性是正确性的一部分。** 所有遍历顺序、id 分配、spill 选择、寄存器候选、
   section 顺序都显式固定；不依赖 hash 迭代顺序。

后端采用：

```text
core IR -> cfg -> liveness -> allocate -> materialize -> frame -> emit
```

一次 liveness、一次分配；call 是普通指令，跨 call 活值直接 spill；
没有 barrier/save-restore/ABI 展开 pass；call 的 ABI 只在 emit 时展开。

### 0.1 宏前端只做宏

本文把 `compiler-rebuild/macro`（原 `frontend/`）明确定义为 **宏前端**（macro frontend）。
完整的边界、数据形状和迁移步骤见 `macro-frontend.md`。

| 宏前端拥有 | 宏前端不拥有 |
|---|---|
| reader / syntax object / srcloc | value/type/label 的命名空间 |
| scope set / hygiene / introduction scope | value/type/label 的 binding identity |
| 宏展开 / 宏定义 / phase store | 语言 module interface / 导出类型 |
| 宏 require/provide / 宏依赖图 | 运行时 value/type 依赖图 |
| 把未知语言形式原样保留 | 语言属性/attribute、核心类型、函数签名、协议 |

宏前端输出 `macro-program`：

```scheme
(macro-program
  (source-order ...)
  (modules
    ((path . (macro-module path lang syntax macro-bindings macro-protocol macro-interface)) ...))
  (module-graph ...)   ; shared syntax-level require/provide graph
  (macro-graph ...)    ; macro-relevance projection
  (phase-store ...))
```

`syntax` 是完整展开后的模块体：宏已经展开，语言形式仍是 opaque syntax；
scope/hname 只覆盖宏绑定和 hygiene 所需的身份。`macro-bindings` / `macro-exports`
只描述宏 space，不包含 value/type/label 的信息。

由此：

- `require` / `provide` 形式可以同时被宏前端和语言核心看到；宏前端只产生自己的
  **宏投影**：在 macro interface 里存在就进入投影，不存在就不进入，不做跨 space
  猜测，也不报其他 space 的缺失。语言核心自己产生 value/type/label 投影。
- `replace` 也按投影分开：宏前端只替换宏投影；value/type/label 的投影由 rt 处理，
  原 `replace` 形式保留在 syntax。
- 语言核心（rt）从 `syntax` + `common/scope` 自己建立 value/type/label 环境；
  它不消费 frontend 的 `namespace`、`declaration`、`export-event`、
  `module-interface` 等数据。
- 现有 frontend 里的 value/type/label 字段可以暂时保留用于过渡，但 rt 不依赖；
  目标形态是宏前端只输出宏数据。
- `syntax-property` 对宏前端是 opaque 数据：它可以传递，但不定义/解释语言属性。

---

## 1. 目标与非目标

### 1.1 目标

- 保留旧 `rt` 的语言意图：Scheme 语法 + C 内存模型；静态强类型；无 GC、无闭包、
  无捕获；用于写 Scheme 运行时本身。
- 保留旧 ABI 意图：caller 建帧、栈传参、`SFP[0]` 返回、`s7`–`s11` 固定角色、
  聚合按值复制、hidden sret。
- 让每个 pass 都能单独用数据测试：hand-written typed ast、hand-written core IR、
  hand-written cfg/live sets。
- 让宏前端、语言核心、lower、后端可以并行实现，只要遵守数据契约。

### 1.2 非目标（v1 明确不做）

- `scheme` consumer、闭包、box、GC safepoint、continuation、prompt。
- 浮点、向量扩展 V、多寄存器类。
- 尾调用优化（core IR 保留位置，v1 先 lower 成普通 call + ret）。
- live range splitting、coalescing、move hint、PGO。
- 完整 layout module / 动态链接；v1 使用固定段布局。
- 完整 `asm` module；表达式级 `asm` 作为单独切面接入。

---

## 2. 旧实现的问题

这里不是否定旧实现的功能，而是列出重建必须消除的结构问题。

| 问题 | 旧实现 | 后果 |
|---|---|---|
| 表示过多 | `core-expr → flow-core → flow-cfg → BIR → MIR` | 控制流被 lower 多次；每层都要重复处理 `if/while/call/return` |
| AST 可变类型 | `type` 字段先 `#f`，后 `set-expr-type` | 类型检查变成对同一棵树的原地修改；中间态不可打印、不可 golden |
| 名字解析分散 | declare / binders / parse / typecheck 各自带环境 | scope/hname 规则重复；错误位置不一致 |
| 隐式上下文 | `current-src` parameter、可变 ctx/hash | 结果依赖调用顺序；难做纯测试 |
| 分配后重写 | spill 循环重新生成 vreg、重算 liveness | 压力放大、轮数不可控、正确性难解释 |
| ABI 与 RA 耦合 | barrier / save / restore / ABI 展开 pass | call 不是普通指令；分配后还产生新指令形状 |
| 顺序不确定 | hash 遍历、集合遍历 | 测试输出和 spill 选择不稳定 |

重建不搬这些结构；只保留语言语义和 ABI 语义。

---

## 3. 设计原则

### 3.1 纯 pass

每个 pass 的签名固定为：

```text
pass : input × options -> (values output (listof diagnostic))
```

- 不读全局状态，不修改输入。
- 诊断是数据：`(diagnostic who message src form)`。
- 只有 driver 边界把 diagnostics 变成 `exn:fail`。
- 需要“下一个 id”时，id 是输入状态的一部分，随输出返回。

### 3.2 s-exp 数据

所有阶段产物使用 tagged list：

```scheme
(tag field ...)
```

约定：

- 空表是 `'()`；不使用 Racket vector 作为公开数据形状（算法内部可用 bitset/vector）。
- 节点需要来源时，`src` 是显式字段：`#f` 或 `(src file start end)`。
- 每个产物都有 `->datum`；因为本身就是 s-exp，`->datum` 通常是 identity。
- 字段位置由各数据页固定；新增信息先加字段/加 pass，不在阶段里查旁路表。
- 名字身份用 hname 的 datum 形式；不把 Racket 对象、闭包、hash 放进契约。

### 3.3 显式状态

lower / typecheck / allocate 都需要状态，但状态是显式数据：

```scheme
(state next-id done current ...)
```

状态随 fold 传入传出；不使用 `set!`、parameter、可变 table。这样任何一个中间步骤
都可以单独断言。

### 3.4 确定性

- 所有列表保持源码顺序或显式排序。
- id 从 0 单调递增，分配顺序固定。
- 寄存器候选是固定列表，不按 `hash-keys` 顺序。
- spill victim 的 tie-break 用 `(cost, depth, id)`。
- block 顺序、slot 顺序、section 顺序都由数据决定。

### 3.5 来源

- syntax 阶段保留 srcloc。
- parse 把 srcloc 写进 AST 节点；lower 把 AST 节点的 src 写到 core 指令。
- RA/materialize 插入的 load/store 继承被替换指令的 src。
- emit 把 src 变成 asm 的 source mark；后续可生成 code-map。

---

## 4. 总体流水线

```text
text
  └─ 宏前端 reader/expander/hygiene
       └─ macro-program（expanded syntax + macro env）
            └─ rt declare
                 ├─ 建立 value/type/label 环境、接口、导入导出
                 ├─ 为语言定义分配 hname（模块 letrec）
                 └─ 运行时 value/type 依赖图 + rt declarations
                      └─ rt parse
                           └─ raw ast（名字已是 hname）
                                └─ rt check
                                     └─ typed ast（类型收口）
                                          └─ rt storage-plan
                                               └─ rt lower
                                                    └─ core IR
                                                         ├─ core verify
                                                         └─ backend
                                                              ├─ cfg
                                                              ├─ liveness
                                                              ├─ allocate
                                                              ├─ materialize
                                                              ├─ frame layout
                                                              └─ emit
                                                                   └─ asm
                                                                        └─ sections/layout/link/encode
                                                                             └─ image
```

| 阶段 | 输入 | 输出 | 负责 | 不负责 |
|---|---|---|---|---|
| `macro frontend` | text + module forms | `macro-program` | reader/syntax/scope/hygiene、宏展开、宏 require/provide、宏图 | value/type/label 语义、类型、语言属性 |
| `rt declare` | `macro-program` 中一个 module 的 syntax + macro env | `rt-declarations` + `rt-env` + runtime graph | value/type/label 声明、binding、import/export、模块 letrec | 宏展开、函数体、控制流 |
| `rt parse` | syntax + rt-env | `raw-ast` | 局部 binder 解析（参数/let/块级 define-var）、解析语言形式、名字 → hname/key | 类型推断、存储分类 |
| `rt check` | raw-ast + declarations | `typed-ast` | 类型检查、literal 收口、place 形状 | CFG、寄存器 |
| `rt storage` | typed-ast | `storage-plan` | aggregate / address-taken / param / sret 分类 | 帧偏移、颜色 |
| `rt lower` | typed-ast + storage-plan | `core IR` | 结构化控制流 → block/term、标量 → vreg、内存 → slot/global | 活跃性、颜色 |
| `core verify` | core IR | core IR | 形状、类型、块、操作数校验 | 优化 |
| `cfg` | core IR | `cfg` | succ/pred/rpo/depth | 修改 IR |
| `liveness` | core IR + cfg | `live-info` | live-in/out、uses/defs、call-live | 颜色、spill |
| `allocate` | live-info + vregs + costs | `allocation` | colors + spilled | 修改 IR、重算活跃性 |
| `materialize` | core IR + live-info + allocation | `final core IR` | 消除 vreg、插入 spill 访存 | 新 vreg、新块 |
| `frame` | final core IR + slots | `frame-layout` | 参数/局部/spill/value 区偏移 | 指令形状 |
| `emit` | final core IR + layout | `asm` | 指令选择、call 展开、返回序列 | 地址链接 |
| `image` | asm + layout | 字节/镜像 | section → measure → link → encode | 语言语义 |

关键边界：

```text
parse 之后没有 scope
lower 之后没有语言形式
materialize 之后没有 vreg
emit 之后没有 core IR 操作数
```

---

## 5. 数据契约总表

### 5.1 `rt-declarations`

模块级只读签名，供 parse/check/lower/emit 共用：

```scheme
(declarations
  (path app)
  (types    ((hname . type) ...))
  (structs  ((hname . (struct-shape ...)) ...))
  (globals  ((hname . (global-sig ...)) ...))
  (funs     ((hname . (fun-sig ...)) ...))
  (exports  ((space name hname kind type) ...)))
```

`fun-sig`：

```scheme
(fun-sig hname name ((param type name) ...) ret flags)
;; flags : (listof 'export | 'rt-entry)
```

签名必须在 parse 前全部存在。函数体可以前向引用；模块级名字是 letrec。

### 5.2 `raw-ast` / `typed-ast`

统一节点前缀：

```scheme
(ast tag src field ...)
```

`raw-ast` 的类型字段允许 `#f`；`typed-ast` 的每个表达式节点类型非 `#f`。
parse 只认语言形式；check 只认 `raw-ast`。

表达式类别：

```scheme
(ast literal src type datum)
(ast var src type key)
(ast set src type place value)
(ast if src type test then else)
(ast when src type test body)
(ast while src type test body)
(ast return src type value)          ; value = #f 表示 void return
(ast begin src type exprs)
(ast let src type bindings body)     ; 顺序绑定；不是 lambda 糖
(ast call src type callee rands)
(ast lambda-ptr src type target)
(ast call-ptr src type target rands) ; target 由类型确定
(ast prim src type name rands)
(ast make src type fields)
(ast zero src type)
(ast array-of src type elems)
(ast asm src type bind effects instrs)
```

place 是独立数据：

```scheme
(place var src type key)
(place field src type base field-hname)
(place index src type base index)
(place deref src type ptr)
```

`get-addr` / `field-ref` / `index-ref` / `deref` 在 parse 时归一到 place + load/store
语义；check 只需要对 place 做类型规则。

### 5.3 `storage-plan`

```scheme
(storage-plan
  (vregs ((key type name) ...))
  (slots ((key kind type name) ...))
  (params ((key slot-kind) ...))
  (sret (key slot-kind) ...))
;; slot kind : param | local | aggregate | sret | spill
```

由 typed ast 的**纯扫描**得到：

- 标量局部/形参 → vreg；
- 聚合、取地址标量、参数槽、sret → slot；
- 形参标量仍保留 param slot，入口 load 成 vreg；
- 聚合形参直接是 param slot。

lower 只消费 plan，不再现场判断“这个变量要不要 slot”。这样存储分类可以单独
golden 测试。

### 5.4 `core IR`

```scheme
(module path globals funs)
(global label type init)
(fun label name params ret vregs slots entry blocks src)
(param slot-id type name)
(vreg id type kind name key)
(slot id type kind name)
(block label instrs term src)
```

- `vregs` / `slots` 是函数内确定性清单；指令只引用 id。
- `kind ∈ {param, local, temp, asm, fixed}`；`slot kind ∈ {param, local, aggregate, sret, spill}`。
- `entry` 是 block label。
- 每个 block 有显式 terminator；没有 fallthrough 约定。
- `vreg` 非 SSA：同名 vreg 可以在多个分支/循环里多次 def；不需要 phi。

指令统一是：

```scheme
(op src operand ...)
```

值操作数：

```scheme
(v id)        ; vreg
(s id)        ; slot；语义由指令位置决定
(g label)     ; global
(c label)     ; code
(i n)         ; integer immediate
(p preg)      ; 只有 final core IR 出现
```

指令集合（v1）：

```text
const dst op
mov   dst src
binop op dst a b
cmp   cc dst a b
norm  dst src type
lea   dst base off
load  type dst base off
store type base off src
copy-bytes dst-addr src-addr n
zero-bytes dst-addr n
global-get dst global
global-set global src
call  dst code args ret-label
asm   bind effects instrs
```

terminator：

```text
jump label
brz  value zero-label nonzero-label
brnz value nonzero-label zero-label
ret  value?
```

规则：

- `load/store` 的 `off` 只能是立即数；动态地址先 `lea` / `binop`。
- `slot` 出现在值位置表示“从槽读值”；出现在地址位置表示“帧内地址”。
  指令语义决定是哪种；materialize 负责把需要的槽读成 preg。
- 聚合参数/返回用地址值传递，不用“内存值”隐式复制。
- `brz/brnz` 都带两个显式目标，不依赖 block 布局或 fallthrough。
- 没有 `label` 指令；返回 label 是 `call` 的字段，block label 在 block 头。
- 没有 `spill` / `reload` 伪指令；spill 在 materialize 阶段变成普通 `load/store`。

### 5.5 `final core IR`

与 core IR 同形状，但：

- `vregs` 为空；指令里不再出现 `(v id)`；
- 值操作数是 `(p preg)` / `(s id)` / `(i n)` / `(g label)` / `(c label)`；
- 保留 `slots`（偏移由 `frame-layout` 填）；
- 指令形状不再变化。

`final` 是 emit 的唯一输入。

### 5.6 `asm`

```scheme
(asm
  (label L)
  (insn mnemonic operand ...)
  (label R)
  (insn ...))
```

`insn` 的 operand 是 `preg | imm | (sym label) | slot-off`。伪指令（`li`、`la`）
在 asm 内部保留，由最终 encoder 展开或由 emit 直接展开。

---

## 6. 控制流与函数

### 6.1 模块环境

`rt declare` 是语言核心的 module environment pass，不依赖宏前端的 value/type 数据：

1. 从 `macro-program` 的 syntax 扫描 module body，收集所有 `struct` /
   `layout-struct` / `define-var` / `define-fun` / `provide` 产生的语言定义请求；
2. 为 value/type/label 名字生成 rt 自己的 `def-req`，按 `common/scope` 的
   defined-sym/hname 规则分配身份；
3. 安装全部本地 binding（letrec：body 解析前名字已存在）；
4. 解析 rt 自己的 value/type/label require/provide，建立 `rt-interface`，
   resolve imports；
5. 生成 `rt-declarations`、`rt-env` 和运行时 value/type 依赖图。

身份与宏前端的关系：

- 宏前端有自己的 macro `defined-table`，只覆盖宏定义；
- rt 有 value/type/label 的 `defined-table`；
- 两者不共享数据，只共享 `common` 里的 scope/hname 规则；
- 宏引入的名字已经带 introduction scope，rt 按同一规则得到 `x.1` 这类
  defined-sym，不需要宏前端替它分配 value/type 身份。

规则：

- 模块内名字只跟环境有关，跟源码位置无关；函数可以前向引用。
- 名字冲突是错误；`(replace ...)` 是唯一遮蔽方式。
- parse 只通过 `rt-env` 查 hname；找不到是 diagnostic，不回退到 spelling。
- parse 内部先做一次局部 binder 解析：参数、`let`、块级 `define-var` 引入局部
  scope，引用解析成 `key`。这一步只作用于 syntax，不产生独立的阶段数据；
  raw ast 里已经只有 hname/key。
- parse 之后不再有 scope；typed ast/core IR 只含 hname/key。

### 6.2 语言形式

控制/函数相关形式：

| 形式 | 语义 |
|---|---|
| `(define-fun f ((τ x) ...) τ body ...)` | 模块级静态函数；无捕获 |
| `(define-var (τ x) [init])` | 模块级或块级存储 |
| `(lambda ((τ x) ...) τ body ...)` | 只允许作 `define-fun` 的 RHS |
| `(let (((τ x) e) ...) body ...)` | 顺序绑定；当前帧新增局部；不是 lambda 糖 |
| `(if test then else)` | 三支必需；`join(then, else)` |
| `(when test body ...)` | 结果恒 `void` |
| `(while test body ...)` | `test : bool`；结果 `void` |
| `(return [e])` | 从最内层 `define-fun` 返回 |
| `(begin e ...)` | 顺序求值；最后一项为结果 |
| `(set! place e)` | 写 place；聚合整体复制 |
| `(f arg ...)` | 直接调用；f 在编译期确定 |
| `(lambda-ptr f)` | 8 字节代码地址；类型携带目标函数 f |
| `(lambda-ptr-call p arg ...)` | p 的类型决定目标 f；发射普通 call |
| `(cond ...)` | `rt-syntax` host macro；展开为 `if`/`let`/`begin` |

不提供：

- 一等函数、闭包、捕获、`apply`、`case-lambda`；
- 语言级 `trap`、异常、continuation；
- 隐式数值提升、混合宽度、混合符号；
- 隐式聚合↔指针转换。

### 6.3 类型与函数签名

v1 类型：

```text
bnum(width, signed?)       ; 8/16/32/64
bool | void | never
addr
(ptr τ)
(lambda-ptr f)
val
(struct label)             ; nominal 值聚合
(array τ n)                ; 值聚合
```

- 前端类型保留身份；检查使用 `check-core`。
- `addr` / `b64` 检查 core 相同，但前端身份不同。
- 聚合只按完全相同的类型赋值/传参/返回。
- `never` 吸收：`join(τ, never) = τ`。
- `void` 不能存储、不能作值操作数。

函数签名：

```scheme
(fun-sig hname name ((τ x) ...) ret flags)
```

- 参数顺序就是 ABI 顺序。
- 聚合返回值追加 hidden sret 参数；它不进源码签名。
- 聚合参数按值复制；被调拿到独立副本。
- `lambda-ptr` 的目标函数由类型唯一确定，不做运行时 descriptor 查找/arity 检查。

### 6.4 lower：函数式 CFG 构造

lower 不递归改写同一棵树，而是用显式 builder 状态：

```scheme
(lower-state
  (next-vreg next-slot next-label next-ret)
  (done-blocks current-label current-instrs))
```

核心函数：

```text
lower-fun  : typed-fun × storage-plan -> core-fun
lower-expr : typed-expr × env × state -> (values operand state)
lower-stmt : typed-expr × env × state -> state
```

`env` 是 hname/key → location 的纯 alist：

```scheme
(loc-vreg id) | (loc-slot id) | (loc-global label)
```

规则：

- `literal`：立即数直接返回 `(i n)`；需要地址的 literal 由常量池分配 label。
- `var`：返回 vreg 或 slot 的读值；标量局部直接是 vreg。
- `set!`：标量写 vreg；slot/global 写 store。
- `if`：
  ```text
  brz test else then
  then: ... jump join
  else: ... jump join
  join:
  ```
  if 表达式的结果 vreg 在 then/else 各 def 一次；join 后使用。
- `when`：test 为假跳 join；body 后跳 join；结果 `void`。
- `while`：
  ```text
  jump head
  head: brz test exit body
  body: ... jump head
  exit:
  ```
- `return`：emit `ret`，然后开一个无前驱的新 block 继续接收后续指令；
  不可达块由 CFG prune 删除。这样 lower 不需要在表达式返回类型上做特殊分支。
- `begin`：顺序 lower，最后一项的值作为结果。
- `let`：按顺序 lower init；绑定位置来自 storage-plan；body 在新 env 下 lower。
- `call`：解析 callee hname，参数按位置 lower；聚合参数 lower 成地址；聚合返回
  额外追加 sret 地址。`ret-label` 由 lower 分配。
- `call-ptr`：目标由 `(lambda-ptr f)` 类型取 f，然后与直接调用同路径。
- `never`：不产生值；后续代码进入不可达块。

lower 完成后跑一次纯 CFG prune：

```text
reachable = reachable(entry)
keep blocks in label order where label ∈ reachable
```

不重排、不合并块。

### 6.5 core IR 的控制流不变量

- 每个 block 恰好一个 terminator。
- 所有 block label 函数内唯一；所有 vreg/slot id 函数内唯一。
- 分支目标存在；call 目标存在；ret 与函数签名一致。
- 每个 vreg 的每次 def 类型一致。
- 每个 vreg 至少有一个 def（形参 vreg 在 entry block def）。
- slot 不参与 vreg 活跃集；内存语义由指令决定。

### 6.6 call ABI

core IR 的 `call` 保持高层形状：

```scheme
(call dst callee args ret-label)
```

RA 只把它看成带 uses/defs/clobbers 的普通指令。emit 才展开：

```text
x30 = sfp + self-frame-size
x31 = ret-label              ; store x31, 0(x30)
x31 = callee-layout          ; store x31, 8(x30)
x31 = sfp - seg              ; store x31, 16(x30)

for arg in args:
  x29 = value(arg)           ; preg / slot / imm
  store x29, param-off(x30)  ; 宽度来自 callee 参数类型
  ; 聚合参数：从地址逐字节复制到 param slot

sfp = x30
jump callee

ret-label:
  dst <- a0                  ; 标量返回；聚合返回已经写入 sret
```

要点：

- `self-frame-size` 来自当前函数最终 layout；
- `param-off` 来自 callee 最终 layout；
- 参数按 callee 签名宽度写入；
- 标量返回值在 `a0`；聚合返回值由 hidden sret 写入，不经过 `a0`；
- 没有 ABI 展开 pass，也没有 ABI 临时 vreg。

v1 的 `return` 固定四条：

```text
ld   x30, 0(s11)
ld   x31, 16(s11)
add  s11, s7, x31
jalr x0, x30, 0
```

返回聚合时，先把结果复制到 sret 指针，再执行这四条。

---

## 7. 数据设计

### 7.1 类型与布局

类型是纯数据：

```scheme
(type bnum width signed?)
(type ptr pointee)
(type lambda-ptr target)
(type struct label)
(type array elem n)
(primitive bool | void | never | addr | val)
```

布局函数是纯函数：

```text
type-size  : type -> natural
type-align : type -> natural
type-scalar? / type-aggregate?
field-offset : struct × field -> natural
array-stride : type -> natural
```

- `struct`：自然布局，字段按声明顺序，逐个对齐；总大小向上对齐到最大 align。
- `array`：`stride = align(sizeof(τ), alignof(τ))`；`size = stride * n`；
  `align = alignof(τ)`。
- `layout-struct`：显式 size/align/offset；仍产生 nominal struct。
- 聚合里不允许 `val`。
- `val` 是 8 字节 tagged word；编译器不当指针用，也不扫描。

### 7.2 存储分类

分类只在 `rt storage` 做一次：

```text
aggregate type             -> slot(aggregate)
被 get-addr 取地址         -> slot(local | param)
sret                       -> slot(sret)
scalar param               -> param slot + entry load 成 vreg
其他 scalar                -> vreg
```

细节：

- 标量局部即使多次 `set!`，仍是同一个 vreg 的多次 def。
- 取地址的标量局部/形参走内存：读 `load`、写 `store`、地址直接取 slot 地址。
- 聚合参数是 param slot；函数内用地址。
- 聚合返回是 hidden sret param slot。
- 聚合槽不参与寄存器分配。
- spill 槽在分配后追加，不影响源级分类。

### 7.3 place 与聚合

place 只有四种：

```text
var / field / index / deref
```

`get-addr` 的规则：

- `(get-addr x)`：标量/聚合局部 → slot 地址；
- `(get-addr (field-ref p f))`：`base + offset(f)`；
- `(get-addr (index-ref a i))`：`base + i * stride`；
- `(get-addr (deref p))`：`p` 本身。

聚合操作：

- `(make S (f e) ...)`：临时聚合 slot + 逐字段 store；
- `(make-zero S)`：临时聚合 slot + `zero-bytes`；
- 聚合赋值：`copy-bytes`；
- 聚合传参：地址 + callee 参数槽逐字节复制；
- 聚合返回：hidden sret + `copy-bytes`；
- `array-of`：临时聚合 slot + 逐元素 store。

v1 的聚合复制是前向字节复制，不提供 memmove；部分重叠由用户避免。

### 7.4 字面量与全局

- integer / boolean：立即数；类型由 check 收口。
- `char`：如果 v1 支持，作为整数/独立 atom，由类型层定；不隐式转换。
- string / bytes / vector literal：lower 分配 rodata 常量 label，类型层决定
  mutable/immutable 与内存表示。
- `#%...` 是编译器求值形式，不是宏；reader 产生，rt parser 求值成 atom。
- 全局：

  ```scheme
  (global label type init)
  ;; init : (zero) | (imm n) | (addr label) | (code label)
  ```

  有初值进 `data`，`(zero)` 进 `bss`。
- 常量池、全局标签、code label 都由 lower 分配；地址由 link 决定。

### 7.5 帧布局

最终 layout 在 materialize 之后一次定稿：

```text
frame header 24B
  [0]  返回地址
  [8]  layout 指针
  [16] 父帧段内偏移

raw region
  scalar/aggregate param slots（按 params 顺序）
  local / aggregate / sret slots
  raw spill slots

value region
  val param slots
  val local/spill slots

final size 16B aligned
```

参数槽的顺序始终按签名；每个参数具体落在 raw 区还是 value 区由它的类型决定。
`params` 表把签名下标映射到最终 offset，caller 用它写实参。

```scheme
(frame-layout
  (size align header)
  (params ((param-index offset) ...))
  (slots ((slot-id offset) ...))
  (raw (base size count))
  (val (base size count)))
```

- 参数槽偏移稳定；caller 用 callee layout 写实参。
- `slot-offsets` 覆盖参数、局部、聚合、sret、spill。
- `val` 槽全部在 value 区；GC 只扫描 value 区，raw 区跳过。
- emitter prologue 把 value 区初始化为 `undefined`（如果函数有 val 槽）。
- 帧压缩/槽复用是后续优化，不改变指令里的槽身份。

### 7.6 GC 接缝

- `rt` 编译器不生成分配、safepoint、root map。
- 帧由 layout 描述；运行时库自己实现的 GC 可按 `val` tag 扫描。
- `val` 只允许赋值/传参/返回/借用；禁止算术、比较、字段访问。
- 编译器不解释 `val` 的指针语义。

---

## 8. 后端

> 实现细化以 `rt-liveness-regalloc.md` 为准。本文只保留流程与语义；
> 该文把活集、干涉图、分配、spill 槽、materialize 的数据形状改成 dense id +
> bitset + 显式 s-exp，并把逐位置 `live-before/after` 降为派生视图。

### 8.1 CFG

CFG 是 core IR 的只读派生数据：

```scheme
(cfg entry blocks succs preds rpo depths)
```

- `succs` 由 terminator 决定；
- `preds` 反向；
- `rpo` 用于确定性遍历；
- `depths` 是自然循环嵌套深度，用于 spill 代价。

CFG 不修改 IR；后续 pass 只读。

### 8.2 liveness

每个指令提供纯函数：

```text
reads(instr)    -> (listof vreg-id)
defs(instr)     -> (listof vreg-id)
clobbers(instr) -> (listof preg)
```

规则：

- slot/global 不进入 vreg 活跃集。
- `call` 的 `dst` 是 vreg 时算 def；是 slot 时不算。
- `call` 的 args 是 slot 时不算 use。
- `call` clobbers 全部候选分配寄存器（本 ABI 没有 callee-saved）。
- `brz/brnz` 读 value 中的 vreg；两个目标都进入 `succs`，不按 block 顺序推断。
- `ret` 读 value 中的 vreg（若有）。

数据流：

```text
live-out[b] = ∪ live-in[s] for s ∈ succ[b]
live-in[b]  = use-before-def[b] ∪ (live-out[b] − defs[b])
```

`use-before-def[b]` 是块内第一次 def 之前的 use（upward-exposed），不是块内全部 use。

- 按 rpo 逆序迭代到不动点；
- live set 内部用 bitset（每个 vreg 一位），公开视图可以是排序列表；
- 一次计算，不在 RA 后重算。

产物：

```scheme
(live-info
  (cfg cfg)
  (nvregs n)
  (live-in ((block . bitset) ...))
  (live-out ...)
  (call-live (vreg-id ...)))
```

`live-before/after`、`uses/defs`、`ranges` 不再进 `live-info`；它们是对 core IR
做一次反向 fold 的派生视图。具体形状与算法见 `rt-liveness-regalloc.md §3.3、§5`。

`call-live`：

```text
call-live(call at pos) = live-after(call) − defs(call)
```

本 ABI 的分配规则：

```text
vreg ∈ 任意 call-live  ⇒  强制 spill
```

不插入 save/restore；它在 def 处写 spill 槽、在 use 处读 spill 槽。

### 8.3 寄存器角色

固定角色：

| 寄存器 | 用途 |
|---|---|
| `x0` | zero |
| `x1` | ra（v1 不使用） |
| `x2` | sp（v1 不使用） |
| `x3/x4` | gp/tp（保留） |
| `x5/x6/x7` | spill scratch |
| `x23` | s7 = seg |
| `x24` | s8 = slim |
| `x25` | s9 = lim |
| `x26` | s10 = ap |
| `x27` | s11 = sfp |
| `x29/x30/x31` | emitter scratch |

候选分配寄存器（固定顺序）：

```text
x8  s0
x9  s1
x10 x11 x12 x13 x14 x15 x16 x17   a0-a7
x18 x19 x20 x21 x22               s2-s6
x28 t3
```

共 16 个。全部 caller-clobbered（本 ABI 没有 callee-saved scratch）。

### 8.4 allocate

输入是独立的 `ra-problem` 数据（`rt-liveness-regalloc.md §3.4`）：

```scheme
(ra-problem
  (nvregs n)
  (candidates (x8 ... x28))
  (adj ((neighbor-id ...) ...))
  (fixed ((v preg) ...))
  (forbidden ((v (preg ...)) ...))
  (forced (v ...))              ; call-live，已经离图
  (spillable (v ...))
  (unspillable (v ...))
  (cost (weight ...))
  (moves ((dst src) ...)))      ; mov 的软 coalescing hint
```

步骤：

1. 干涉图由独立 `interference` pass 构造：每个位置连
   `defs × (live-after ∪ defs)`，不连 `live-before`；`forced` 节点不进图。
2. 预着色节点：`fixed`（asm `fixed-reg`）留在图里参与度数，但不进 simplify 栈。
3. simplify/select：
   - 反复选择 `degree < k` 的节点压栈；
   - 没有低度节点时，选可 spill 的 victim，加入 `spilled`，从图中删除；
   - 没有可 spill 节点 → 返回 diagnostic，不空转。
4. select 逆序弹栈，取第一个不与邻居/固定色冲突的候选色。

性质：

- 单图、线性更新度数、无重建；
- 不重算 liveness；
- spill 只是“节点离开图”；
- victim tie-break：`(cost, -degree, id)`；
- 每个 vreg 要么有颜色，要么在 spilled。

代价：

```text
cost(v) = Σ_{use/def} 4^min(block-depth, 5)
```

跨 call 的值已经被强制 spill，不参与颜色竞争。

### 8.5 materialize

输入：

```scheme
(core IR, live-info, allocation, spill-map)
```

输出 final core IR：

- 已着色 vreg → `(p preg)`；
- spilled vreg 的 `value` / `addr` use → 在该指令前 `load` 到 scratch；
- spilled vreg 的 `dst` def → 在该指令后用 scratch 计算并 `store` 到 spill 槽；
- `dst-mem`（`mov` / `const` / `call`）和 `mem-value`（`call` 参数、`ret`、
  `store` 源、`global-set` 源）直接换成 spill 槽；
- 插入的 load/store 只用 preg，不产生新 vreg。

操作数角色表见 `rt-liveness-regalloc.md §4`；`spill-map` 见 §3.6。

spill scratch：

- v1 只用固定保留的 `x5/x6/x7`，不参与分配；
- 按 `op-schema` 的操作数顺序选择，不用空闲分配寄存器；
- 一条指令最多 3 个需要 scratch 的值位置，因此三个 scratch 足够；
- emitter scratch `x29/x30/x31` 不与 spill scratch 混用；
- spill-everywhere / 段常驻是后续独立 `spill-plan` pass，不塞进 v1 materialize。

不变量：

- materialize 只做局部替换，不改变块/terminator；
- 插入的 load/store 继承原指令 src；
- final IR 不再有 vreg。

### 8.6 frame layout

materialize 之后一次计算：

- 先排 param slots（按 params 顺序）；
- 再排 local/aggregate/sret slots；
- 再排 spill slots（raw/value 分区）；
- 最后 16 字节对齐。

参数偏移必须稳定；caller 用 callee layout。槽对象身份不变，只填 offset。

### 8.7 emit

emit 把 final core IR 变成 asm：

- 普通 ALU/load/store/branch 直接一对一选择；
- `brz/brnz` → `beq/bne` + zero，两个目标分别是 taken/not-taken；
- `jump` → `j`；
- `call` → 上文 §6.6 的展开；
- `ret` → 标量装 `a0` + 四条返回；聚合复制到 sret + 四条返回；
- `copy-bytes/zero-bytes` → 循环或 inline 序列；
- 立即数超出范围时 `li` 展开；
- 每条 asm 带 source mark。

emit 不分配寄存器、不改变活跃性、不产生 core IR 指令。

### 8.8 表达式级 asm

> 实现契约以 `rt-asm.md` 为准。关键点：asm 是分析边界，不是分配边界；
> `in/out/inout` 直接复用变量 vreg，不做边界复制；`temp` 才新建 vreg；
> `fixed-reg` 只钉 `temp`；fixed 的活跃范围是整个 asm，用 asm 局部干涉团表达。

表达式级 `asm` 作为独立切面：

- `(asm bind effects instrs)` 是一条 core 指令；
- bind 的 `in/inout` 提供 uses，`out/inout` 提供 defs；
- asm vreg 是 region 局部身份，不跨 asm 块；
- `(fixed-reg v p)` 产生预着色、不可 spill 的节点；
- 指令操作数只允许 vreg；物理寄存器只经 `fixed-reg`；
- 效果声明必须覆盖实际指令；校验在 asm 校验 pass；
- RA 把 asm vreg 纳入同一张图；
- emit 原样发出 asm 指令，不再做 ABI/分配。

A1–A6 已按 `rt-asm.md` 落地：core asm 指令、verify、asm clique/fixed 预着色、
spill scratch、materialize 的 preg 替换、emit 的 `raw` item、image 透传；QEMU `AOK`
已跑通。parse/check/storage 尚未迁移，typed AST asm 目前仍由手写数据测试。

---

## 9. 验证与测试

每个边界都有 verify：

| pass | 校验 |
|---|---|
| `rt check` | 每个表达式类型非 `#f`；place 形状；聚合类型完全相等 |
| `storage` | 每个 binding 只出现一次；slot/vreg 分类与类型一致 |
| `core verify` | block/terminator、id 唯一、vreg 类型一致、操作数位置、call 目标 |
| `cfg` | succ/pred 对称、rpo 覆盖所有可达块 |
| `liveness` | 每个位置 use/def 属于 vreg 表；call-live 定义一致 |
| `allocation` | 每个 vreg 有颜色或在 spilled；固定色不冲突；不可 spill 节点未进 spilled |
| `final verify` | 无 vreg；slot 有 offset；preg 合法；call/branch 目标存在 |
| `emit` | asm 操作数合法；帧大小覆盖所有槽 |

测试层次：

1. **数据 golden**：raw ast、typed ast、storage-plan、core IR、cfg/live-info、
   allocation、frame-layout、asm；全部是 s-exp，直接 `equal?`。
2. **单 pass 测试**：手写 core IR 测 liveness/RA/materialize，不依赖前端。
3. **前端测试**：syntax → declare → parse → check；错误诊断。
4. **端到端**：examples + QEMU。

确定性测试：

```text
同一输入连续跑两次 -> equal? 的数据；
不同 hash seed 下输出不变；
spill victim / scratch / register 顺序固定。
```

---

## 10. 文件与实施顺序

建议文件布局：

```text
compiler-rebuild/common/        ; syntax/scope/reader/module-spec/module-graph
compiler-rebuild/macro/         ; 宏前端：model/binding/interface/expand/host-module

compiler-rebuild/lang/rt/
  api.rkt          ; 门面
  datum.rkt        ; s-exp 形状、构造器、校验、pretty
  declare.rkt      ; value/type/label 环境、接口、def-req、letrec、imports
  parse.rkt        ; syntax -> raw ast；局部 binder 解析，名字 -> hname
  check.rkt        ; raw ast -> typed ast；纯 substitution 状态
  types.rkt        ; type 数据、check-core、size/align/layout
  storage.rkt      ; typed ast -> storage-plan
  lower.rkt        ; typed ast -> core IR；函数式 builder
  verify.rkt       ; typed ast / core IR 校验
  prims.rkt        ; 原语表（纯数据）
  prelude?         ; cond 已在 lang/rt/syntax.rkt host module

compiler-rebuild/core/
  api.rkt          ; 后端门面
  bitset.rkt       ; s-exp bitset
  types.rkt        ; 类型 s-exp + size/align
  ir.rkt           ; core IR 形状/构造/查询
  schema.rkt       ; 指令操作数角色表
  cfg.rkt
  liveness.rkt
  interference.rkt ; live-info -> ra-problem
  allocate.rkt     ; simplify/select
  spill.rkt        ; spill-map
  materialize.rkt
  pipeline.rkt     ; 纯组合，保留所有中间数据
  registers.rkt
  verify.rkt
  frame.rkt        ; 下一步
  emit.rkt
  asm.rkt
  riscv-api.rkt    ; refs 下 RISC-V 后端的唯一导入点
  image.rkt        ; asm/data -> core-flow -> build -> flat image
  boot.rkt         ; QEMU boot / UART OK
```

RISC-V 后端不复制进本树：

```text
refs/racket-s-compiler/riscv/riscv-compiler/api.rkt
refs/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/
```

`core/` 的 B1–B9（core IR、cfg、liveness、interference、allocate、spill、
materialize、frame、emit、image/boot）已经以手写 IR + QEMU 测试跑通；
其中 image 已切到 refs 下 RISC-V 后端的 `core-flow`。
下一层是长跳转/分支松弛、hole/bss、section/layout 描述符和 code-map。

实施顺序：

| 阶段 | 内容 | 验收 |
|---|---|---|
| R1 | `datum.rkt` + `types.rkt` + core IR 形状 | 手写 core IR golden |
| R2 | `core verify` + cfg | 手写 CFG |
| R3 | liveness | 直线/分支/循环/call live 集 |
| R4 | allocate + materialize | call-live 强制 spill；final 无 vreg |
| R5 | frame + emit + 固定 boot | 手写 IR 跑 QEMU |
| R6 | declare + parse + check + lower（标量/控制/调用） | hello/count 端到端 |
| R7 | 数据切面：ptr/addr、全局、struct/array、place、literal | value-struct 样例 |
| R8 | 表达式级 asm | fixed-reg/ecall 样例 |
| R9 | 与 runtime 固定源文件、多模块、layout-bind | app.rt 端到端 |

当前 `compiler-rebuild/core/` 已完成 R1–R4、R5 的最小 QEMU 闭环
（frame/emit + 固定 boot + core-flow layout/check/bind/encode + flat image），
以及 R8 的表达式级 asm（A1–A6）。
长跳转/分支松弛、hole/bss、code-map 仍在下一步。

R1–R5 不依赖 rt 语法；R6 才接前端。这样后端可以先独立稳定。

---

## 11. 不变量

| ID | 不变量 |
|---|---|
| RT1 | parse 之后没有 scope；typed ast/core IR 只含 hname/key |
| RT2 | lower 之后没有 `if/while/let/field-ref` 等语言形式 |
| RT3 | 标量是 vreg；内存是 slot/global；只有 load/store/copy/zero 访问内存 |
| RT4 | vreg 非 SSA，但同一 vreg 的所有 def 类型一致 |
| RT5 | 聚合和取地址局部不进入 vreg |
| RT6 | load/store 偏移只允许立即数；动态地址先 lea/binop |
| RT7 | call 是普通指令；clobber 是活跃性/分配约束；ABI 只在 emit 展开 |
| RT8 | liveness 只算一次；allocate 不重算 liveness |
| RT9 | 跨 call 的 vreg 强制 spill；不插入 save/restore |
| RT10 | materialize 不产生新 vreg；final IR 无 vreg |
| RT11 | frame layout 在 materialize 之后一次定稿 |
| RT12 | 每条指令有显式 src；插入指令继承原指令 src |
| RT13 | 所有 id、颜色、spill、scratch、section 顺序确定 |
| RT14 | 阶段只交换 s-exp 数据；不传闭包/可变表/半成品 |
| RT15 | 诊断是数据；只有 driver 边界抛异常 |

---

## 12. 待确认

以下决定已经按推荐值写进本文；实现前需要确认：

1. **单一 core IR**：不再有 BIR/MIR 两层。RA 直接消费 core IR，final core IR
   只换操作数。推荐：保留。
2. **`let` 是顺序绑定**（局部声明块），不是 Scheme 的并行 `let`。推荐：保留旧行为，
   文档里明确写“顺序”。
3. **聚合参数用地址传递**：core call 的聚合实参是 `(ptr τ)` 地址，emit 按 callee
   layout 复制；不是“slot 内存值”隐式约定。推荐：采用。
4. **标量返回值在 `a0`**；聚合返回走 hidden sret。推荐：保留旧 ABI。
5. **候选寄存器 16 个**（`x8,x9,x10-17,x18-22,x28`）；`x5-7` spill scratch，
   `x29-31` emitter scratch。推荐：采用。
6. **call-live 强制 spill**，不做 callee-saved、不做 save/restore。推荐：v1 采用。
7. **分配算法**：单图 simplify/select + spill；不重算 liveness；spill 逐次
   load/store。推荐：v1 采用，splitting 后补。
8. **literal 范围**：v1 先 integer/boolean；char/string/bytes/vector 在数据切面
   R7 接入。推荐：按此顺序。
9. **表达式级 asm**：core IR 预留，R8 接入；v1 不阻塞主路径。推荐：按此顺序。
10. **尾调用**：v1 不优化，`call` + `ret`；core IR 保留 `tailcall` 扩展位。
    推荐：先正确后优化。
