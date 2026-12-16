# rt 结构化核心 AST 与区域 lowering 协议

> 状态：**主体已实现（v1）**。typed AST 核心节点、`block`/`when`/`while`、`call`
> 归一、扁平 lower env、四入口 CPS region lowering、同质原语可变参数、`prim`
> 操作数的 `(type τ)`/`(field-key fk)` 包装、集中节点访问器与通用 child/place
> 遍历、穷尽 dispatch 均已落地。storage/check 的默认遍历直接消费 datum 层的
> child/place 视图；optimize 仍按节点语义重建表达式（优化规则本身不可表驱动）。
> 本稿与 `rt-frontend.md` / `rt-lower.md` 同步描述当前契约。

---

## 0. 结论

1. **typed AST 是 rt 的结构化语义核心。**
   - 只有一棵表达式树；`void` / `never` 是类型，不另设 statement AST。
   - `when` 是独立核心形式，不是 `if + begin + void` 的语法糖。
   - `block` 是统一块节点；`begin` 表面形式、函数体、`let` body、`when`/`while`
     body 都归一成 `block`。
   - 名字在 typed AST 前已解析成 key；后端/lower 只认 key。
2. **核心形式各自独立实现 check/lower handler。**
   - 不做覆盖所有形式的统一“原子语义表”。
   - 只有同质原始算子（算术/位运算/比较/转换等）用表描述签名、核心 op、
     折叠规则。
   - 节点字段/构造器/命名访问器可由节点定义宏生成；这是代码生成，不是语义表。
3. **lower 用显式上下文 + 编译期 continuation。**
   - `lower-expr`（值）、`lower-discard`（丢弃值/效果）、`lower-tail`（尾位置）、
     `lower-place`（位置）。
   - `never` 表达式不调用 continuation；`return`/永不返回的分支自然终止。
   - `when` 是单臂 guard 区域；`if` 值上下文才建立结果 join；`if` 尾位置不建 join；
     `while` 是循环区域。
4. **lower 的 key→location 环境是扁平的、不可变的。**
   - storage-plan 已为函数内所有 formal/let/define-var 分配 vreg 或 slot；
   - key 唯一且无闭包，所以 lower 开始时一次建好整个函数的 `key -> loc` 映射，
     `let`/block 不再扩展 env，只按源码顺序写预分配位置。
5. **dispatch 必须穷尽，不允许静默 fallback。**
   - check / storage / optimize / lower 对核心 tag 未覆盖时诊断或内部错误；
   - 不用 `[else e]` / `[else '()]` 悄悄漏掉新节点。

---

## 1. typed AST 公共形状

```scheme
(ast <tag> <src> <type> <field> ...)
```

- `src`：`#f | (src source start end)`；
- `type`：收口后的 rt 前端类型，不含 `ivar`、不含 `#f`；
  `type` 定义沿用 `compiler/lang/rt/types.rkt`：
  `(bnum w signed?) | bool | void | never | addr | val | char | string | bytes |
   (ptr τ) | (lambda-ptr (τ ...) τ) | (struct key) | (array τ n) | (vector τ n)`；
- 所有 value/type/function 名字已解析成 key/label；
- struct 字段已解析成 `field-key`；
- `let` 绑定为：
  ```scheme
  (binding <key> <btype> <init-ast> <src>)
  ```
- 节点内部字段用**命名访问器**访问（由字段表生成/集中定义），禁止在各 pass 里
  手写 `(ast-ref e 3)` 这类下标；阶段边界仍可投影回本形状的 s-exp 以便 golden。

---

## 2. 核心节点字段

### 2.1 值/数据形式

| tag | 字段（`src type` 之后） | 说明 |
|---|---|---|
| `literal` | `datum` | datum = integer / boolean / `(char n)` / `(string b ...)` / `(bytes b ...)` / `(layout-ref name kind)`；`type` 已收口，整数已做范围检查 |
| `var` | `key` | 读变量；`type` 为绑定类型 |
| `prim` | `name operands` | operands 元素：`(ast ...)` 表达式，或 `(type τ)` 类型参数，或 `(field-key fk)` 字段参数；只用于同质原语和少量带类型实参的原语 |
| `call` | `label rands` | 直接调用；`label` 是静态 code label；`rands` 是表达式列表 |
| `call-ptr` | `target-expr rands` | `lambda-ptr-call` 的间接调用；target 是运行期 call-descriptor 值 |
| `lambda-ptr` | `label` | 函数指针常量；类型是目标函数签名 `(lambda-ptr (τ ...) τ)` |
| `read` | `place` | 读 place；标量 `load`，聚合值语义复制到临时聚合存储 |
| `addr-of` | `place` | 结果类型 `(ptr place-type)`；被取地址标量由 storage-plan 保证落在 slot |
| `make` | `struct-type fields` | `fields` = `((field-key expr) ...)`，源码顺序；`struct-type` 是结果类型 |
| `zero` | `target-type` | 结果类型 = target-type，聚合清零 |
| `array-of` | `elem-type elems` | 结果类型 `(array elem-type n)` |
| `vector-literal` | `elem-type elems` | 结果类型 `(vector elem-type n)` |
| `asm` | `bind fixed effects instrs` | 结果类型 = 第一个 `out`/`inout` 的类型，否则 `void`；escape hatch |

### 2.2 逻辑/控制/绑定形式

| tag | 字段（`src type` 之后） | `type` | 说明 |
|---|---|---|---|
| `block` | `exprs` | 最后一项类型；空 block 为 `void` | 顺序求值；**直接位于本 block 的 `define-var` 对整个 block letrec 绑定**；非最后一项按 discard 求值 |
| `let` | `bindings body` | `body` 的类型 | 顺序绑定：第 i 个 init 只看到前面绑定；`body` 通常是 `block` |
| `define-var` | `key btype init-or-#f` | `void` | 绑定类型是 `btype`（不是节点 `type`）；`init` 在声明位置求值；`#f` 表示仅声明位置/不写值 |
| `set!` | `place value` | `void` | 聚合赋值要求 place/value 类型完全相同；求值顺序见 §3.4 |
| `if` | `test then else` | `join(then-type, else-type)` | 分支惰性：只求值一支；值/尾上下文 lowering 不同 |
| `when` | `test body` | `void` | 单臂 guard 区域；`test` 必须 `bool`；`body` 是 `block`，整体按 discard 求值 |
| `while` | `test body` | `void` | 循环区域；`test` 必须 `bool`；`body` 是 `block`，按 discard 求值 |
| `return` | `value-or-#f` | `never` | 函数 ret 为 `void` 时 `value-or-#f` 为 `#f`，否则为匹配 ret 类型的表达式；聚合返回走 hidden sret 复制 |

说明：

- 不再需要单独的 `begin` tag：表面 `begin`、函数体、`let`/`when`/`while` 的 body
  统一为 `block`。
- 不再需要单独的 `void` tag：空 `block` 的结果是 unit/`void`；lower 用专门的
  `unit` 操作数表示 void 结果，它不能进入要求真实值的消费位置。
- `call-ptr` 在 typed AST 保留为独立节点；check 只检查签名/实参，不解析静态目标。

### 2.3 place 子语言

```scheme
(place var   src type key)
(place field src type base field-key)
(place index src type base index-ast)
(place deref src type ptr-ast)
```

- `place.type` 是该位置**存储的值的类型**；
- raw AST 中 `deref` 的显式类型标注只用于 check 收口；typed place 不再保留；
- field 的 `base` 必须是 struct 类型 place，`field-key` 已按声明解析；
- index 的 `base` 必须是 array/vector place，`index-ast` 类型为 64 位无符号整数
  （与现有 check 规则一致）。

---

## 3. 类型与求值规则

### 3.1 `block`

1. 检查前，把直接出现在 `exprs` 中的 `define-var` 的 `key -> btype` 加入本 block
   env（letrec）；嵌套 block 内的声明不外泄。
2. 从左到右检查 `exprs`：
   - 非最后一项在 **discard 上下文**检查：不要求类型，任何类型（包括 value/void/
     never）都允许，值丢弃；
   - 最后一项按调用者传入的 expected 检查；空 block 类型 `void`。
3. 任一非最后项类型为 `never` 时，后续表达式静态上仍检查，但 lower 终止当前路径
   后不再为后续表达式生成指令。

### 3.2 `let`

- 顺序：对每个 binding：
  1. 用 `btype` 作为 expected 检查 `init`；
  2. 再把 `key -> btype` 加入 env；
  3. 下一个 binding 才可见它。
- 与 block-level `define-var` 的 letrec 不同，`let` 不做同组前向绑定。
- `body` 类型即整个 `let` 类型。

### 3.3 `if` / `when` / `while`

- `if.test` 必须 `bool`；
  - 两臂类型 `join`：`never` 与 `T` join 为 `T`；两臂相同/兼容组合收口；无隐式转换；
  - 有 expected 时把 expected 下传给两臂，再验证结果。
- `when.test` / `while.test` 必须 `bool`；
- `when.body` / `while.body` 是 `block`，整个 body 按 discard 检查；
- `when` / `while` 结果恒为 `void`。

### 3.4 `set!`

- `place` 类型与 `value` 类型必须相同；聚合要求完全相同的聚合类型；
- 求值顺序固定：**先求值 rhs，再求值 place 的地址子表达式（place 内从左到右），
  最后 store/copy**（与当前 lower 行为一致）；
- 结果 `void`。

### 3.5 表达式求值顺序与丢弃

- `block`、`let`、`call` 参数列表、`make` 字段、`array-of`/`vector-literal` 元素、
  `set!` 按上述顺序从左到右；
- `if` 只求值选中分支，`when` 仅在 test 为真时求值 body，`while` 每次为真求值 body；
- 丢弃表达式的值在语言层合法（非最后 block 项、`when`/`while` body）；
  `void` 仍是类型，但丢弃不要求显式 `void`。

---

## 4. lower 协议

### 4.1 不可变输入与状态

```scheme
(lower-ctx
  (decls       rt-declarations)
  (plan        storage-plan)
  (fun-label   <label>)
  (ret-type    τ))

;; 函数级扁平环境；lower 期间不变
;; key -> (loc-vreg id type)
;;      | (loc-slot id type)
;;      | (loc-global label type)
(lower-env ((key . loc) ...))
```

`lower-env` 在函数入口一次建立：

- formals + storage-plan 中全部本地 vreg/slot；
- 模块 globals；
- scalar formal 的 entry load 由函数入口代码生成，env 直接指向其 plan vreg；
- 因为 key 唯一、无闭包，`let`/block 不需要在 lower 中扩展 env。

状态是显式线程化的 accumulator；handler 不读写全局变量。

```scheme
(lower-state
  (supply
    (next-vreg next-slot next-block next-ret next-const))
  (current-label)          ; #f 表示当前 block 已终止/关闭
  (current-instrs-rev)
  (closed-blocks-rev)
  (consts-rev)
  (diags-rev))
```

block builder helper（均返回新状态；实现内部可用 mutable struct 封装，但 handler
只经这些 helper 操作状态）：

```text
new-block!      st [hint] -> (values label st')
start-block!    st label  -> st'          ; 要求当前无 open block
emit!           st instr  -> st'          ; 要求 block open
terminate!      st term   -> st'          ; 写入 terminator，关闭当前 block
jump-if-open!   st label  -> st'          ; open 则 emit jump；已终止则原样返回
block-open?     st        -> boolean
```

### 4.2 四个 lowering 入口

```scheme
;; 值/表达式上下文：正常完成时调用 k 交付操作数；never 路径不调用 k。
;; k : operand state -> state
(lower-expr    ctx env st ast k) -> state

;; discard 上下文：不消费值；正常完成后继续。
(lower-discard ctx env st ast)   -> state

;; 尾位置：必须把当前路径交给 return / tailcall / 终止状态；无 continuation。
(lower-tail    ctx env st ast)   -> state

;; place：求值位置子表达式并交付地址；子表达式 never 时不调用 k。
;; k : addr state -> state
(lower-place   ctx env st place k) -> state
```

约定：

- **continuation 是否被调用**承载正常完成/不可达：
  - `return`、以及所有路径都 `never` 的表达式不会调用 `k`；
  - handler 调用 `lower-expr` 后直接返回它的结果；后续逻辑写在 `k` 内，
    因此路径终止时自然短路。
- **操作数/片段**：
  - 标量值：核心操作数（vreg/imm/global/code 等，若拿到 slot 按现有规则先
    materialize load）；
  - 聚合值：**指向存储的地址片段**（slot 地址或 `(ptr τ)` vreg）；聚合的复制发生
    在绑定、赋值、传参、返回等值语义边界；
  - `void` 结果：专用 `unit` 片段，`lower-discard` 忽略它，真实值消费位置不会收到它；
  - place 地址：`(addr-v id) | (addr-s slot-id) | (addr-g label)`；经 helper 转成
    `load/store/lea` 接受的地址操作数。
- `lower-discard` 对控制形式走特化，不一律套 `lower-expr` 再丢结果：
  - `block`/`let` 传播 discard；
  - `if` 两臂都 `lower-discard` 后汇合，**不分配结果 vreg / 聚合结果槽**；
  - 其他值表达式用 `(lower-expr ... (lambda (_op st) st))`。
- `lower-tail` 特化传播尾位置：
  - `block`：非最后项 discard，最后项 tail；
  - `let`：写绑定后 body tail；
  - `if`：两臂分别 tail，**不建 join**；
  - `return`：直接返回；
  - `call`/`call-ptr`：标量尾位置分别生成 tailcall / tailcall-ptr，否则 call / call-ptr；
  - 其他（含 `when`/`while`）：`lower-expr` 后为 void 函数生成 void 返回。
- 传入 continuation 调用之后若返回的 state 当前 block 已关闭，调用者不再发射指令；
  顺序处理（block/let/bindings）遇到关闭即停止。

### 4.3 各控制/绑定形式的 lowering

#### `block`

```text
lower-expr(block exprs, k):
  []      -> k(unit, st)
  非空    -> 对 e1..e(n-1): lower-discard；若 block 已关闭则返回 state
             最后 en: lower-expr(en, k)

lower-discard(block exprs):
  对每个 e: lower-discard(e)，若已关闭则停止

lower-tail(block exprs):
  []      -> emit void ret（仅 void 函数合法）
  非空    -> 前 n-1 个 lower-discard；若关闭则返回；
             最后 en: lower-tail(en)
```

`define-var` 是 block 内普通一项：lower 时其 location 已从 flat env 查到；有 `init`
则先 `lower-expr(init, k-write-loc)`；无 `init` 不发射指令；整体结果 `unit`。
`block` 的 letrec 绑定只影响 check 可见性与 storage-plan 预分配，lower 不需要
`prebind`/扩展 env。

#### `let`

```text
lower-let-bindings(bindings):
  对每个 binding b（顺序）:
    lower-expr(b.init,
      lambda (v st):
        写 b.key 的预分配 location:
          loc-vreg   -> mov
          loc-slot   -> 标量 store / 聚合 copy-bytes
        继续下一个 binding
  )

lower-expr(let bs body, k):
  写完全部 bs 后 lower-expr(body, k)

lower-discard(let bs body):
  写完全部 bs 后 lower-discard(body)

lower-tail(let bs body):
  写完全部 bs 后 lower-tail(body)
```

任一 init 为 `never` 时不调用后续 continuation，已终止 state 直接返回，后续 binding
与 body 不生成指令。

#### `if`：值上下文

```text
lower-expr(if test then else, k):
  分配结果目标 dst：
    scalar   -> new-vreg(result-type)
    aggregate-> new temp aggregate slot（结果以该槽地址交付）
    void     -> 无 dst（走 discard 特化，见下）

  创建 then-l, else-l, join-l
  lower-expr(test,
    lambda (test-v st):
      emit branch:
        常量 bool -> 直接 jump 选中臂（沿用现有 constant-branch-term）
        否则     -> brz test, else-l, then-l
      两臂分别:
        start-block 臂 label
        lower-expr(arm,
          lambda (v st):
            scalar    -> mov dst v
            aggregate -> copy-bytes dst v size
            emit jump join-l
        )
      若至少一条可达路径正常完成:
        start-block join-l
        k(结果操作数: scalar=(v dst) / aggregate=dst 地址)
      否则（选中路径全为 never）:
        不启动 join、不调用 k，返回已终止 state

  不可达 block 由统一 prune 删除。
```

#### `if`：discard 上下文

```text
lower-discard(if test then else):
  lower-expr(test, lambda (test-v st):
    创建 then-l, else-l, join-l
    emit branch
    then: start-block; lower-discard(then); jump-if-open join-l
    else: start-block; lower-discard(else); jump-if-open join-l
    若至少一条路径可正常完成: start-block join-l
    返回 state
  )
```

不分配结果 vreg / 聚合槽。若结果类型为 `never`（两臂都 never），不启动 join，
state 保持终止。

#### `if`：尾上下文

```text
lower-tail(if test then else):
  lower-expr(test, lambda (test-v st):
    创建 then-l, else-l
    emit branch
    then: start-block; lower-tail(then)
    else: start-block; lower-tail(else)
    返回 state
  )
```

没有 join，也没有结果目标；两臂各自产生 terminator。

#### `when`

`when` 是单臂 guard 区域，无结果目标：

```text
lower-expr(when test body, k):
  lower-expr(test, lambda (test-v st):
    创建 body-l, exit-l
    emit-brz st src test-v exit-l body-l
    start-block body-l
    lower-discard(body)
    jump-if-open! exit-l
    start-block exit-l
    k(unit)
  )
```

- body 内若已 `return` 或全部终止，`jump-if-open!` 不补 jump；
- false 路径保证 exit 有前驱，因此 exit 可达，`k(unit)` 一定被调用；
- v1 不对 `when` 做常量 test 跳转折叠（保持结构简单）；不可达 block 仍由 prune
  清理。

#### `while`

```text
lower-expr(while test body, k):
  创建 head-l, body-l, exit-l
  emit-jump head-l
  start-block head-l
  lower-expr(test, lambda (test-v st):
    emit-brz st src test-v exit-l body-l
    start-block body-l
    lower-discard(body)
    jump-if-open! head-l
    start-block exit-l
    k(unit)
  )
```

- `while` test 不折叠常量；始终保留 `brz` 到 exit，保证 exit 有前驱、循环语义
  明确；
- body 内的 `return` 终止当前路径，不影响退出块存在。

#### `return`

```text
lower-expr(return value-or-#f, k):
  按函数 ret-type:
    void -> emit ret #f
    聚合 -> 把 value 聚合值复制到 sret 指向存储，emit ret sret/void 按现有 ABI
    标量 -> lower-expr(value, lambda (v st): emit ret v)
  不调用 k；返回已终止 state
```

`return` 在 `lower-tail` 中同样直接处理。

#### `set!`

```text
lower-expr(set! place value, k):
  lower-expr(value, lambda (v st):
    lower-place(place, lambda (addr st):
      聚合 -> copy-bytes addr v size
      标量 -> store addr 0 v
      k(unit)
    )
  )
```

对应固定求值顺序：rhs 先，place 地址后，再写。

#### `place`

```text
lower-place(place, k):
  var:
    env 查到 loc：
      loc-slot   -> k(addr-s id)
      loc-global -> k(addr-g label)
      loc-vreg   -> 内部错误（标量被取地址/作为 place 时 storage-plan 应为 slot）
  field:
    lower-place(base, lambda (addr st):
      用声明 offset emit lea 到新 vreg -> k(addr-v id)
    )
  index:
    lower-place(base, lambda (addr st):
      lower-expr(index, lambda (idx st):
        emit binop mul idx stride -> off vreg
        emit lea base + off -> addr vreg
        k(addr-v id)
      )
    )
  deref:
    lower-expr(ptr-ast, lambda (p st):
      ensure-addr-vreg -> k(addr-v id / 原地址)
    )
```

`read`：标量 `load` 到新 vreg；聚合先把 place 指向的字节复制到临时聚合槽，
再交付该槽地址（值语义，避免读结果与源存储别名）。
`addr-of`：`lower-place` 得到地址，按 `(ptr τ)` 值交付；标量变量必须在 slot。

---

## 5. 各 pass 的职责边界

| pass | 输入 | 输出 | 是否认识核心形式语义 |
|---|---|---|---|
| parse | macro-module + declarations | raw rt-module | 认识形状/binder；不做类型 |
| check | raw + declarations | typed rt-module | 独立 per-tag 规则；双向 expected；穷尽 dispatch |
| optimize | typed | typed | 只做纯原语折叠/不可变 let 常量传播；不重写控制结构（常量 `if` 分支留给 lower/prune） |
| storage | typed | storage-plan | 按类型/address-taken 分配 vreg/slot；不依赖控制流之外细节 |
| lower | typed + decls + plan | core-module | 本稿 §4 协议；每类形式独立 handler |

- storage / optimize 的节点遍历由节点定义宏生成默认 `children`/`places` 或由
  节点自身实现协议；不再手写与节点列表平行的多份 `case`。
- 同质原语表（`prim-spec`）只服务：
  ```text
  (name arity arg-roles type-rule core-op fold-rule effect)
  ```
  其中带类型实参、内存、聚合、控制的原语仍实现自己的 check/lower 分支，
  不强行塞进表。

---

## 6. 与现状的差异 / 迁移点

1. ✔ `lang-lib/rt-default-syntax.rt` 里移除了 `when` 宏；`when` 由 parse/check/lower
   核心路径处理；`unless` 保留为宏 `(when (lnot test) body ...)`。
2. ✔ `ast-begin` 归并为 `ast-block`；函数体、`let` body、`when`/`while` body 均构造
   `block`（`ast-begin` / `ast-void` 仅保留为构造器兼容别名）。
3. ✔ `ast-define-var` 的节点 `type` 固定为 `void`，声明类型放入 `btype` 字段；
   storage/check/lower 读 `btype`。
4. ✔ typed AST 保留 `call-ptr`；raw `lambda-ptr-call`
   仍以 `call` 节点携带目标表达式进入 check，由 check 收口成 label。
5. ✔ `lower-define-var` / `lower-let` / `lower-block` 不再 `prebind-block` /
   `env-extend`；lower 入口一次构建扁平 `lower-env`。
6. ✔ 四个入口（`lower-expr`/`lower-discard`/`lower-tail`/`lower-place`）已落地；
   control/binding/call/return/place 使用 continuation 协议；`return` 类型收口为
   `never`，不调用 continuation，终止路径不再发射后续指令。
   - 叶子原语/聚合 helper 保留旧的 4 参值返回适配层；终止状态下直接短路。
7. ✔ check/storage/optimize/lower 的核心 tag 静默 fallback 已改为显式诊断/error；
   新增 tag 未处理会失败。
8. ✔ 节点命名访问器、datum 层中央 child/place 遍历已补齐；`prim` 操作数统一为
   表达式 `ast` / `(type τ)` / `(field-key fk)`；storage/check 默认遍历改用中央视图，
   optimize unsafe 扫描/place 遍历也使用中央视图（仅 optimize 节点重建保留逐节点
   语义处理）。

---

## 7. 可变参数原语（primitive arity class）

用户函数仍是固定签名；“参数个数可变”只属于**原语算子**，由原语 spec 声明，
不影响函数调用 ABI。

### 7.1 为什么不把 `(+ a b c)` 在 parse 阶段展开成嵌套二元

保留 n 元 `prim` 节点，到 lower 再折成二元 core op：

- 保留源形状与操作数位置，类型/arity 诊断可指向第 i 个操作数；
- 类型检查一次对所有操作数统一（固定类型下就是 same-type + expected）；
- optimize 可直接按整个算子折叠常量，不需要先拆成中间节点；
- 求值顺序在 typed AST 中保持为一个原语应用；
- core IR 仍是二元 `binop` / `cmp`，不改变后端和 ABI。

### 7.2 原语 spec 的 arity 分类

原语表只描述同质原始算子；每个条目增加 arity class：

```text
(prim-spec
  (name +)
  (arity 2 #f)                 ; min=2, max=#f 表示无上限
  (arity-kind fold-left)       ; fold-left | chain | all-equal | fixed
  (arg-family bnum)            ; bnum | bool | comparable | fixed-role-list
  (result-family same-as-arg)  ; same-as-arg | bool | fixed-type
  (core-op add)                ; 或 lower 规则
  (fold fold-int-nary)         ; 可选常量折叠
  (effect pure))
```

首批 `arity` 分类：

| 算子 | arity | kind | 类型规则 | 语义 |
|---|---|---|---|---|
| `+ * band bor bxor` | `2..#f` | `fold-left` | 所有操作数 same bnum，结果同类型 | `(((a op b) op c) ...)` |
| `- / rem` | `2..#f` | `fold-left` | 同上 | 左结合 |
| `land lor` | `2..#f` | `fold-left` | 所有操作数 `bool`，结果 `bool` | 严格左结合，**不短路** |
| `< <= > >=` | `2..#f` | `chain` | 所有操作数 same comparable | `(a < b) && (b < c) && ...` |
| `=` | `2..#f` | `all-equal` | 所有操作数 same comparable | 相邻相等链；相等关系传递，等价于全相等 |
| `!=` | `2..2` | `fixed` | 现有二元规则 | 暂保持二元，避免“相邻不等/全不等”歧义 |
| `neg bnot lnot` | `1..1` | `fixed` | 现有规则 | 一元 |
| `shl shr sar` | `2..2` | `fixed` | 首操作数 bnum，次数须 64 位无符号 | 保持二元 |
| `ptr-add ptr-sub ptr-diff` | `2..2` | `fixed` | 现有规则 | 保持二元 |
| `load store sizeof alignof offsetof array-bytes` | 固定 | `fixed` | 现有规则 | 带类型/字段实参 |
| `truncate zext sext bitcast object-as-layout layout-as-object` | 固定 | `fixed` | 现有规则 | 转换 |
| `make-foreign foreign? foreign-ptr value-tag unsafe-borrow` | 固定 | `fixed` | 现有规则 | foreign/value 操作 |

约定：

- 一元/零元不做算术 identity（`(+)`、`(+ a)` 报 arity 错误）；一元取反继续用
  `neg`/`bnot`/`lnot`。这样固定类型下不会产生“空 `+` 是什么宽度”的歧义。
- `fold-left` 的每一步都按相同类型规范化（与二元形式一致，无隐式提升）；
- 所有原语参数仍然**严格从左到右求值一次**。比较链、`land/lor` 多参都不引入
  短路控制流；短路控制由 `if`/`when` 表达。

### 7.3 类型检查

对 n 元 `fold-left` / `chain` / `all-equal`：

1. 若上下文 expected 能确定操作数类型（例如 `+` 的 expected 是 bnum，或比较链
   的每个操作数经首项/immediate 收口），把该 expected 下传；
2. 否则统一所有操作数类型：整数 literal 仍是 `ivar`，最后未收口默认 `s64`
   （与现有规则一致）；
3. 收口后验证该原语要求的 family：
   - 算术/位运算：同一个 bnum 宽度和符号；
   - `land/lor`：bool；
   - 比较：两个同为同宽 bnum，或同为相同 type 的 `char/string/bytes`；
4. literal 范围检查在 finalize 后逐个执行；
5. 错误信息带操作数下标，例如：`+ operand 2 has type s32, expected s64`。

### 7.4 lower

`fold-left`：

```text
lower-expr(prim +(a b c ...), k):
  lower-expr(a, k1)
  lower-expr(b, k2)
    acc = emit-binop(add, a, b)        ; 新临时 vreg
  for 后续每个 operand c_i:
    lower-expr(c_i, k_i)
      acc = emit-binop(add, acc, c_i)  ; 新临时 vreg，结果类型同 operand
  最后 k(acc)
```

- 操作数严格从左到右 lower；任一操作数路径 `never` 时不再发射后续 binop；
- 每一步用新临时 vreg，保持单 def 简单性；不做跨步寄存器复用优化（后续可选）；
- 结果的类型/规范化和现有二元 `lower-prim` 完全一致。

`chain`（`< a b c`）：

```text
lower a -> va
lower b -> vb
c1 = emit-cmp(cc, va, vb)              ; bool
lower c -> vc                          ; 保持操作数求值顺序 a,b,c
c2 = emit-cmp(cc, vb, vc)
result = emit-binop(land, c1, c2)
```

- 每个操作数只求值一次；所有操作数都求值（严格求值，无短路）；
- `=` 同 chain，但比较用 `eq` 且比较相邻对；相等传递保证等价于全相等；
- 结果均为 `bool`。

### 7.5 optimize

- n 元纯原语只有**全部操作数为 literal** 时才整体折叠（与当前二元折叠策略一致）；
- `fold-left` 按左结合逐项折叠，每步按目标类型规范化；除法零、越界移位保持不折叠；
- `chain`/`all-equal` 全 literal 时按严格语义折叠；混合 literal/非 literal 不在
  optimize 做部分重排；
- 折叠失败/不适用时原样保留 n 元 `prim`，交给 lower 链式展开。

---

## 8. 验收用例（形状/CFG 级）

- `block`：空 block = `void`；非最后项丢弃；中间 `define-var` letrec 可见性；
  非最后项 `return` 后不生成后续指令。
- `let`：顺序可见性（init 不见自身/后续）；标量 vreg、address-taken slot、聚合
  slot 三种写入；init 为 `return` 时短路。
- `if`：
  - 标量值：then/else 写同一 dst，join 后使用；
  - 聚合值：then/else copy 到同一临时聚合槽，join 交付槽地址；
  - discard：不分配 dst；
  - tail：两臂各自 terminator，无 join；
  - 一臂 `never`：join 只由另一臂进入；
  - 两臂 `never`：不生成可达 join，外层 continuation 不调用。
- `when`：body 正常完成生成 jump exit；body `return` 不补 jump；嵌套 `when`/`if`；
  body 内 `define-var`。
- `while`：head/test/body/backedge/exit；body `return`；循环内 `let`/`when`。
- `return`：void/标量/聚合返回；出现在表达式子位置时短路后续 lowering。
- `set!`：rhs 先于 place 地址求值；标量 store / 聚合 copy-bytes；index 副作用顺序。
- 穷尽性测试：列出所有 typed AST tag，要求 check/storage/optimize/lower 都有
  明确处理；新增 tag 未处理时测试失败。
- 可变参数原语：
  - `(+ 1 2 3)` 常量折叠为 `6`；`(+ x y z)` lower 为两次 `binop add`，结果类型一致；
  - `(- 10 3 2) = 5`、`(/ 20 2 2) = 5` 左结合；`(/ 1 0 2)` 不在 optimize 折叠；
  - `(< a b c)` 生成相邻比较 + `land`，所有操作数严格求值一次且顺序从左到右；
  - `(= a b c)` 相邻 `eq` 链；`!=` 三元报 arity 错误；
  - `(+ s32-x s64-y z)` 报类型错误并指出操作数位置；
  - `land`/`lor` 多参不短路（带调用副作用的参数全部执行）；
  - 操作数为 `return`/`never` 时后续 fold 步骤不生成。
- 确定性：vreg/slot/block/ret/const id 与 block 输出顺序不依赖 hash 遍历。
