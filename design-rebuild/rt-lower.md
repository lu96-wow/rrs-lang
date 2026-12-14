# rt lower：typed AST + storage-plan -> core IR

> 状态：v1 已实现，代码在 `compiler-rebuild/lang/rt/`，测试在
> `compiler-rebuild/tests/rt/lower-test.rkt`。
> declare/parse/check/storage 仍是下一步；lower 目前先用手写 typed AST +
> storage-plan 验证。
> inline asm 的 lower 契约见 `rt-asm.md`：asm 是分析边界，in/out 直接复用变量 vreg，
> 不在边界复制；`lower.rkt` 已实现 asm，但 typed AST asm 仍由手写数据测试。

---

## 1. 边界

```text
typed AST + storage-plan + declarations
  -> lower
  -> core IR
```

lower 不做：

- reader / 宏展开 / scope；
- 类型检查 / 类型推断；
- storage 分类；
- liveness / RA / spill / ABI / 编码。

前提：

- 名字已经解析成 key；
- 类型已经收口；
- vreg/slot 已经由 storage-plan 决定；
- 每个 vreg 至少有一个 def；
- 标量参数在 entry 有显式 load。

---

## 2. 数据

### typed fun

```scheme
(typed-fun label name formals ret body src)
(typed-formal key type name)
```

### typed AST

```scheme
(ast literal src type datum)
(ast var src type key)
(ast set src type place value)
(ast if src type test then else)
(ast when src type test body)
(ast while src type test body)
(ast return src type value)
(ast begin src type exprs)
(ast let src type bindings body)
(ast call src type callee rands)
(ast lambda-ptr src type target)
(ast call-ptr src type target rands)
(ast prim src type name rands)
(ast void src type)

(binding key type init src)
```

### place

```scheme
(place var src type key)
(place field src type base field-key)
(place index src type base index)
(place deref src type ptr)
```

### storage-plan

```scheme
(storage-plan
  (vregs ((plan-vreg id key type kind name) ...))
  (slots  ((plan-slot id key kind type name) ...))
  (params ((plan-param index key slot-id) ...))
  (sret   (slot-id ...)))
```

分类规则：

```text
aggregate type       -> slot(aggregate)
被 get-addr 取地址   -> slot(local | param)
sret                 -> slot(sret)
scalar param         -> param slot + vreg（entry load）
其他 scalar          -> vreg
module global        -> global label
```

### declarations

```scheme
(rt-declarations
  (path m)
  (funs   ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type init) ...))
  (structs ((struct-decl key size align fields) ...)))
```

`struct-decl.fields` 是 `((field-key offset type) ...)`。

---

## 3. lower 状态

内部状态是显式的：

```scheme
(lower-state
  (next-vreg next-slot next-block next-ret)
  (vregs slots)
  (done current-label current-instrs)
  (diagnostics))
```

- `next-*` 单调递增；
- plan 的 vreg/slot 先进入状态，lower 只追加 temp；
- block label 用 `(block N)`，call ret label 用 `(ret N)`；
- `done` 是已完成 block 的逆序；
- 所有指令带 `src`；
- 输出前 prune 不可达 block。

环境：

```scheme
((key . (loc-vreg id)) ...)
((key . (loc-slot id)) ...)
((key . (loc-global label)) ...)
```

---

## 4. 算法

### lower-fun

```text
initial state = plan vregs/slots + entry block
env = globals

for each formal:
  plan param slot
  scalar + plan vreg -> entry load vreg, env=loc-vreg
  else                -> env=loc-slot

hidden sret -> env special slot

lower-tail body
finish current block
prune unreachable
emit core fun
```

### tail

```text
return   -> lower value, emit ret
begin    -> 非末项 stmt，末项 tail
if       -> 两支各自 tail；不需要 join
let      -> 顺序绑定后 body tail
when/while -> 先 lower-stmt，再隐式 ret
其他     -> lower-expr；ret 非 void 时 emit ret value
```

### if 值上下文

```text
brz test else then
then: v = lower then; mov dst, v; jump join
else: v = lower else; mov dst, v; jump join
join:
```

- `dst` 是非 SSA vreg，在 then/else 各 def 一次；
- 分支 `return` 时不跳 join；
- 两个分支都终止时 join 不可达，由 prune 删除。

### while

```text
jump head
head: test; brz test exit body
body: ...; jump head
exit:
```

### call

```text
rands 从左到右 lower
dst = 标量返回时新 vreg
ret-label = (ret N)
emit (call dst (c callee) rands ret-label)
```

v1 聚合 call/return 报 diagnostic。

### place

```text
var:
  slot   -> lea dst slot 0
  global -> const dst (g label)

field:
  base-address + field offset -> lea

index:
  base + index * stride -> binop + lea

deref:
  pointer value
```

`set!` 先 lower RHS，再 lower place address；标量 var vreg 直接 `mov`，
slot/global/place 用 `store`。

---

## 5. v1 范围

已实现：

- scalar params / locals / globals；
- literal / var / set!；
- let / begin / if / when / while / return；
- direct call / lambda-ptr / call-ptr；
- `+ - * / rem band bor bxor shl shr sar`，比较，`land lor lnot`；
- scalar field/index/deref place 地址。

暂不做：

- aggregate make/zero/array-of；
- aggregate 赋值/传参/返回/sret；
- asm 表达式；
- multi-module；
- pinned/layout-bind。

---

## 6. 测试

```text
compiler-rebuild/tests/rt/lower-test.rkt
compiler-rebuild/tests/core/image-qemu-test.rkt   ; lower -> image -> QEMU
```

`lower-test.rkt` 覆盖：

- 常量 main；
- 标量参数 entry load；
- binop + norm；
- direct call -> 现有后端；
- if 值上下文 / tail if / 隐式 return；
- let / set! / while / when；
- global get/set；
- lambda-ptr / call-ptr；
- scalar field/index/deref store；
- unreachable prune。

`image-qemu-test.rkt` 额外覆盖：

```text
typed AST -> lower -> core IR -> frame/emit -> image -> QEMU OK
```

其中 main 直接调用 lowered callee，验证 lower 的 call/frame/return 路径。
