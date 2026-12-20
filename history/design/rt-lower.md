# rt lower：typed AST + storage-plan → core IR

> 状态：v1 已实现并测试（核心 AST/区域 lowering 协议已按 `rt-core-forms.md` 更新）；代码在 `compiler/lang/rt/lower.rkt`，测试在
> `compiler/tests/rt/lower-test.rkt`、`tests/rt/frontend-test.rkt`
> 与 `tests/core/image-qemu-test.rkt`。
> `declare/parse/check/storage` 已在 `lang/rt/` 实现，`frontend.rkt` 把它们与 lower
> 串成单模块分析；当前尚未接入 driver/后端主流程。
> inline asm 的详细契约见 `rt-asm.md`；完整 AST / storage / declarations 字段
> 见 `rt-frontend.md`。

---

## 1. 边界

```text
typed AST + storage-plan + rt-declarations
  -> lower
  -> core IR
```

lower 不做：

- reader / 宏展开 / scope；
- 类型检查 / 类型推断；
- storage 分类（只消费 storage-plan）；
- liveness / RA / spill / ABI / 编码。

前提：

- 名字已经解析成 key；
- 类型已经收口；前端类型在 lower 投影到 backend 最小类型视图
  （`char`→b32，`string`/`bytes`→`(ptr b8)`，`vector`→array）；
- vreg/slot 已由 storage-plan 决定；
- 标量参数在 entry 有显式 load。

---

## 2. 输入数据

字段形状以 `rt-frontend.md` 为准；lower 用到的关键点：

### typed AST

```scheme
(ast tag src type field ...)
```

lower 处理的 tag（typed 核心 AST 以 `rt-core-forms.md` 为准）：

```text
literal var define-var set if when while return block let
call lambda-ptr prim addr-of read make zero array-of vector-literal asm
```

typed AST 中 `begin`/`void` 归一成 `block`/空 `block`；直接 `call` 与间接 `call-ptr` 分开保留。
lower 入口使用 `lower-expr` / `lower-discard` / `lower-tail` / `lower-place`
四上下文 continuation 协议；环境是函数入口一次构建的扁平 `key -> location` 映射。

### place

```scheme
(place var   src type key)
(place field src type base field-key)
(place index src type base index)
(place deref src type ptr explicit-type-or-#f)
```

### storage-plan

```scheme
(storage-plan
  (vregs  ((plan-vreg id key type kind name) ...))
  (slots  ((plan-slot id key kind type name) ...))
  (params ((plan-param index key slot-id) ...))
  (sret   (slot-id ...)))
```

分类由 storage pass 完成：

```text
aggregate / vector type     -> slot(aggregate)
address-taken scalar        -> slot(local | param)
val                         -> vreg(local | param)（opaque 8 字节 raw word）
scalar param                -> param slot + vreg（entry load）
其他 raw scalar             -> vreg
sret                        -> slot(sret)（当前 lower 尚未消费聚合 sret）
module global               -> global label
```

### declarations

lower 需要函数签名/标签与 struct 字段 offset：

```scheme
(rt-declarations
  (path m)
  (funs    ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type) ...))
  (structs ((struct-decl key size align fields) ...))
  ...)
```

`struct-decl.fields` 是 `((field-key offset type) ...)`。

---

## 3. lower 状态

内部状态是显式 accumulator：

```scheme
(lower-state
  (next-vreg next-slot next-block next-ret next-const)
  (vregs-rev slots-rev done-rev consts-rev diags-rev)
  (current-label current-instrs-rev))
```

- `next-*` 单调递增；plan 的 vreg/slot 先装入状态，lower 只追加临时 vreg/槽；
- block label 用 `(block N)`，call ret label 用 `(ret N)`，const label 用
  `(const <fun-label> N)`；
- `done-rev` 是已完成 block 的逆序；输出前反转；
- 所有指令继承 AST 的 src；插入的加载/转换指令用当前表达式 src；
- 输出前 prune 不可达 block。

环境是纯 alist：

```scheme
((key . (loc-vreg id)) ...)
((key . (loc-slot id)) ...)
((key . (loc-global label)) ...)
```

---

## 4. 算法

### lower-fun*

```text
initial state = plan vregs/slots + entry block
env = module globals
for each formal:
  plan param slot
  scalar + plan vreg -> entry load vreg, env = loc-vreg
  else               -> env = loc-slot
hidden sret (设计) -> 追加 sret 参数位置（聚合 sret 尚未实现）
lower-tail body
finish current block（若无 terminator 补 ret）
reverse blocks and prune unreachable
```

### tail

```text
return        -> lower value, emit ret
begin         -> block 内前面的表达式 lower-stmt，末尾 tail
if            -> 两支各自 tail（不需要 join）
when/while    -> lower-stmt 后隐式 ret
tail call     -> 标量直接调用降成 tailcall；lambda-ptr-call 降成 tailcall-ptr
其他          -> lower-expr；按返回类型决定 ret value 或 void ret
```

### if 值上下文

```text
brz test else then
then: v = lower then; mov dst, v; jump join
else: v = lower else; mov dst, v; jump join
join:
```

- `dst` 是非 SSA vreg，在 then/else 各 def 一次；
- 分支已经 return/结束时不跳 join；
- 两支都终止时 join 不可达，由 prune 删除。

### while / when

```text
while:
  jump head
  head: test; brz test exit body
  body: ...; jump head
  exit:

when:
  brz test join body
  body: ...; jump join
  join:
```

### 顺序 let / block define-var

- `let`：逐绑定 `lower init → 写绑定位置 → 扩展 env`，下一个绑定才可见；
- `begin`/`when`/`while`/`let`/函数体是 block：先扫描 block 顶部
  `define-var`，按 storage-plan 预绑定名字到 env，再按源码顺序 lower；
  `define-var` 本身只写 initializer，不改变 env。

### call / tailcall

```text
rands 从左到右 lower
直接调用：由 declarations 查 callee label
call-ptr：target 是运行期 call-descriptor 指针；core 发射 `call-ptr` / `tailcall-ptr` 并携带静态 ABI sig
标量返回：新 vreg dst
ret-label = (ret N)
emit (call src dst (c callee) rands ret-label)
```

- 标量 tail 位置：`(tailcall src (c callee) rands...)`；
- void/never 调用不建 dst；
- 聚合 call/return 使用 hidden sret：caller 传结果槽地址，callee 复制到 sret 指针；
  聚合参数按字节复制；聚合 tailcall 转发 sret。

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
  指针值本身
```

- `addr-of` 直接 lower place 地址；
- `read` 归一成 place 地址 + 标量 load（聚合 read 尚未实现）；
- `set!` 先 lower RHS，再 lower place 地址；标量 var vreg 直接 `mov`，
  slot/global/place 用 `store`；聚合赋值尚未实现。

### literal

- integer / boolean / char：立即数（`char` 投影为 b32）；
- string / bytes：每个 literal 生成确定性 const global，init 记录
  `(bytes (b ...))`，代码里 `const dst (g label)`；
- `layout-ref`：目前 lower 成 0 占位（可选 boundary metadata，不属于 rt trunk）；
- `emit-module-data` 将 `(bytes ...)` global init 发射为 data 字节序列。

### prim

已 lower：

- 编译期查询：`sizeof` / `alignof` / `offsetof` / `array-bytes`（纯常量）；
- `load` / `store`（动态 offset 先算地址）；
- `truncate` / `zext` / `sext` / `bitcast`（必要时插 `norm`）；
- `object-as-layout` / `layout-as-object`；
- 整数算术/比较/布尔：
  `+ - * / rem band bor bxor bnot shl shr sar`、`= != < <= > >=`、
  `land lor lnot`；
- 指针/地址：`ptr-add ptr-sub ptr-diff ptr-null ptr-null?`。

### inline asm

- `in/out/inout`：从 env 找 rt 变量位置，必须是 vreg-backed scalar；
  复用该 vreg 作为 asm bind，不做边界复制；
- `temp`：新建 `kind = asm` 的临时 vreg；
- `fixed`：`fixed-reg` 解析成 `(vreg-id preg)`；
- 调用 `asm-check` 得到 reads/writes 并校验方向/effects/fixed/raw instr；
- 生成 core `asm` 指令，返回第一个 out/inout 的 vreg（否则 `core-i 0`）。

---

## 5. 当前范围

已实现：

- 标量参数/局部/全局；
- `literal` / `var` / `set!` / `define-var`；
- `let` / `begin` / `if` / `when` / `while` / `return`；
- direct call / `lambda-ptr` / `call-ptr` / 标量 tailcall；
- `+ - * / rem band bor bxor shl shr sar`、比较、`land lor lnot`、
  `ptr-*`、编译期查询、load/store、类型转换；
- scalar `field-ref`/`index-ref`/`deref` place 读写；
- char/string/bytes literal 与 const global 描述；
- inline asm（复用 vreg/temp/fixed/effects/analysis）；
- unreachable block prune。

尚未实现（lower 返回 diagnostic）：

- `make` / `make-zero` / `array-of` / `vector-literal`（已实现，使用临时 aggregate slot）；
- 聚合赋值、聚合 read、聚合传参/返回、hidden sret（已实现）；
- 聚合尾返回转发 sret（已实现；聚合参数尾部调用保守 fallback）；
- `layout-ref` 真正地址（当前 0 占位；需要时由可选 boundary adapter 提供）。

---

## 6. 测试

```text
compiler/tests/rt/lower-test.rkt
compiler/tests/rt/frontend-test.rkt
compiler/tests/core/image-qemu-test.rkt   ; typed AST -> lower -> image -> QEMU
```

`lower-test.rkt` 覆盖：常量 main、标量参数 entry load、binop + norm、
direct call、if 值上下文/尾 if/隐式 return、let/set!/while/when、
global get/set、lambda-ptr/call-ptr、scalar field/index/deref store、
unreachable prune、tailcall。

`frontend-test.rkt` 覆盖 reader/expand/declare/parse/check/storage/lower 整条
单模块链路，包括 sequential let、block define-var、char/string/bytes、
struct scalar place、asm、`cond`、错误诊断。

`image-qemu-test.rkt` 额外覆盖：typed AST → lower → core IR → frame/emit →
image → QEMU `OK`，以及 call/frame/return。
