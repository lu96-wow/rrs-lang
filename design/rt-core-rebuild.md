# rt core IR：形状与后端契约

> 状态：**历史归档草案，非规范**。本文是 rebuild 早期版本，已被以下文档取代：
> `rt-overall.md`（总入口）、`rt-syntax.md`/`rt-frontend.md`/`rt-lower.md`（前端）、
> `rt-liveness-regalloc.md`/`rt-spill-plan.md`（后端）、`rt-abi.md`（ABI）、
> `rt-asm.md`（inline asm）。
>
> 文中早期的 `a0` 返回、寄存器角色、无 inline asm、无 tailcall、单组候选/slot
> 逐步处理等结论已经过期；不要据此实现。仅保留作设计思路背景记录。

注：本文最初只定 **rt 核心表示 → 结构图/活跃性图 → 分配后端 → 发射/镜像** 的
契约；当时尚未接入 asm 表达式/tailcall/分段栈，这些内容后来补充在上面的规范文档中。

---

## 0. 结论

### 0.1 表示

```text
text
  → syntax                       frontend
  → typed ast                    rt frontend（只在本层内部使用）
  → core IR                      rt 核心表示；之后只有这一种表示
  → liveness info                结构图 + 活跃性图（只读分析产物）
  → final core IR                分配 + 物化后；无 vreg
  → native                       emit
  → image                        measure → link → encode
```

- **typed ast** 只属于 rt frontend：`parse` / `typecheck` / 定值检查用。
- **core IR** 是唯一下游表示：liveness、RA、spill、emit 都只认它。
- 不设 BIR + MIR 两层。core IR 自己就是“机器形状足够”的低层 IR。
- `typed ast → core IR` 的边界是 `lower`；跨过后不再出现 `if/while/let/field-ref`
  这类语言形式。

### 0.2 核心选择

1. **值用 vreg，内存用 slot/global。**
   - 标量、指针、`val`、布尔、`lambda-ptr` 的值是 `vreg`；
   - 取地址的局部、聚合、参数槽、sret、spill 是 `slot`；
   - 全局是 `global`；
   - 只有 `load` / `store` / `copy-bytes` / `zero-bytes` 能读写内存。

2. **vreg 不是 SSA。**
   - 同一 vreg 可以在多个分支/循环里被定义；
   - 分支汇合不需要 phi；活跃性按“虚拟寄存器”处理；
   - 一个源级标量局部可以就是一个 vreg，不再经过“BIR 槽 → MIR vreg”。

3. **call 在 core IR 里保持高层形状，到 emit 才展开 ABI。**
   - RA 只把 `call` 看成一个带 uses/defs/clobbers 的指令；
   - 建帧、参数复制、返回点、返回值搬移由 emitter 用保留 scratch 完成；
   - 因此 RA 之后不需要再产生新 vreg，也不需要 ABI 展开 pass。

4. **只跑一次 liveness、一次分配。**
   - 不插入 `save/restore` 再重算；
   - 跨 call 存活的 vreg 由活跃性标记，分配阶段直接强制 spill；
   - 分配之后只做 materialize，不产生新 vreg。

5. **帧布局在 materialize 之后一次定稿。**
   - 参数槽、取地址局部、聚合槽先排；
   - 被 spill 的 vreg 再排 spill 槽；
   - call 的“本帧大小”在 emit 时直接取最终 frame-layout，不需要符号帧大小。

6. **所有标量局部都是 vreg（包括 val）。**
   - 不区分“候选槽”；只有取地址局部、聚合、参数槽、sret、spill 是 slot；
   - 标量形参也有一个 vreg，入口从固定 param slot 装入；
   - 被取地址的标量局部/形参才退回 slot 存储；
   - `val` 是 opaque 8 字节 raw word，不是 GC 根，可寄存器分配。

7. **第一阶段使用内部固定布局。**
   - 不解析 layout module，不接 `layout-bind`；
   - text / data 的基址与顺序由 backend 固定生成；
   - rt 不生成 per-frame `layout`/`code-desc`；需要时由可选 scheme boundary adapter
     生成。

8. **rt 无 GC / 无 prologue GC 初始化。**
   - 帧内槽全部是 raw 存储；没有 `ptr/raw/value` 分区；
   - `SFP[1]` 写 0 作为 no-scan/reserved 标记；
   - emitter 不做 value/ptr 区清零或 `undefined` 初始化。

---

## 1. core IR 的数据形状

### 1.1 模块 / 全局 / 函数

```racket
(struct core-module (path globals funcs))

(struct core-global
  (label      ; (module-path … name)
   type
   init))     ; integer | #f  （#f = bss）

(struct core-fun
  (label      ; (module-path … name)
   name       ; 诊断名
   params     ; (listof core-param)
   ret        ; type | #f
   slots      ; (listof slot)，参数/取地址局部/聚合/sret/spill
   entry      ; block label
   blocks
   src))

(struct core-param
  (slot       ; 固定参数槽；调用者按 ABI 写
   type
   name))

(struct core-block
  (label
   instrs
   term       ; core-instr，op ∈ {jump, brz, brnz, ret}
   src))
```

- `params` 的顺序就是 ABI 参数顺序；聚合返回的 hidden sret 作为最后一个参数。
- 参数值不是 `core-param` 的一部分：标量参数在 entry block 用一条
  `load` 产生自己的 vreg；聚合参数直接使用 param slot。
- vreg 清单不存进 `core-fun`：liveness/分配扫描指令得到全部 `c-vreg`，按 id 排序，
  因此 final core IR 不必保留任何 vreg 元数据。
- `slots` 是函数的确定性清单；帧布局、测试都从这里取，不依赖哈希遍历顺序。
- 每个 block 有显式 terminator；不依赖 fallthrough。

### 1.2 操作数

```racket
(struct c-vreg
  (id        ; fixnum，函数内唯一
   type
   kind      ; 'param | 'local | 'temp
   name      ; 源码名或生成名，诊断用
   key))     ; 确定性字符串，排序/测试用
(struct c-slot
  (id        ; fixnum，函数内唯一
   type
   kind      ; 'param | 'local | 'aggregate | 'sret | 'spill
   name))    ; 诊断用
(struct c-global (label type))
(struct c-code   (label))
(struct c-imm    (n))
(struct c-preg   (p))              ; 只在 final core IR 出现，或未来的 fixed 约束
```

不含 `c-label`：block label 与 call 的 `ret-id` 都是函数内唯一 fixnum，
直接作为 term/call 的整数字段，不包装成操作数。

约定：

- pre-RA core IR 的值操作数只出现 `c-vreg` / `c-imm` / `c-slot` / `c-global` / `c-code`；
- `c-preg` 只由 materialize 引入；
- `c-slot` 作为“值”出现时表示 **从槽读值**；作为“地址”出现时表示 **帧地址**。
  指令的语义决定它是哪一种：
  - `load/store/copy/zero` 的地址位置：slot 是帧地址；
  - `binop/cmp/lea/norm/brz` 的值位置：slot 必须先 load，materialize 负责；
  - `call` 参数、`ret`、`store` 的源、`global-set` 的源：slot 可以直接作为
    内存值，emitter 负责 load。

### 1.3 指令

所有指令是 `(struct core-instr (op args src) #:transparent)` 的 `op + args` 形式，
便于 verify、liveness、测试按 `op` 分派。

| op | 形状 | 说明 |
|---|---|---|
| `const` | `(const dst op)` | `dst : vreg`；`op : imm \| code \| global` |
| `mov` | `(mov dst src)` | `dst : vreg`；`src : value` |
| `binop` | `(binop op dst a b)` | `dst : vreg`；`a/b : value`（不允许 slot） |
| `cmp` | `(cmp cc dst a b)` | 同上 |
| `norm` | `(norm dst src type)` | 窄整数规范化 |
| `lea` | `(lea dst base off)` | `base : vreg \| slot`；`off : imm \| vreg` |
| `load` | `(load type dst base off)` | `dst : vreg`；`base : vreg \| slot`；`off : imm` |
| `store` | `(store type base off src)` | `base : vreg \| slot`；`off : imm`；`src : value` |
| `copy-bytes` | `(copy-bytes dst-addr src-addr n)` | 地址：vreg \| slot；`n : imm` |
| `zero-bytes` | `(zero-bytes dst-addr n)` | 同上 |
| `global-get` | `(global-get dst global)` | `dst : vreg` |
| `global-set` | `(global-set global src)` | `src : value` |
| `call` | `(call dst code args ret-id)` | `dst : vreg \| slot \| #f`；args : value；ret-id 是本调用唯一的返回点 label |
| `jump` | term | |
| `brz` / `brnz` | term | `(brz v label)`；`v : vreg \| imm` |
| `ret` | term | `(ret v?)`；`v : value` 或 `#f` |

`core-instr` 只有三个字段：`op`、`args`、`src`。terminator 也是 `core-instr`，
只是 `op` 限定为 `jump/brz/brnz/ret`；`core-block.term` 永远非空。

说明：

- `load/store` 的 `off` 只允许立即数。动态地址先 `lea`/`binop` 算到 vreg，
  再 `load/store`。这样 liveness 不需要追踪“偏移槽”，emitter 也简单。
- `call` 不切 block；`ret-id` 是 emitter 在该调用后放置的 label，用于 `SFP[0]`。
- 没有 `label` 指令；block label 在 block 头，调用返回 label 在 `call` 里。
- 没有 `save/restore`。跨 call 的 vreg 直接 spill。
- 没有 `asm`、没有 `spill`/`reload` 伪指令。

### 1.4 类型

core IR 只接受已经收口的类型。rt frontend 的 typed ast 可以有 `IntVar`，
但 `lower` 之前必须调用 `resolve`；core IR 里不出现 `ivar`。

core IR 需要的类型能力：

- `bnum`：宽度 8/16/32/64、有/无符号；
- `bool`、`addr`、`(ptr τ)`、`(lambda-ptr code)`、`val`、`void`、`never`；
- `struct`、`array`；
- `type-size` / `type-align` / `type-scalar?` / `type-aggregate?`。

`vreg` / `slot` 的类型是唯一宽度来源；`load/store` 的 `type` 必须与地址目标一致。

### 1.5 每个对象携带什么

| 对象 | 携带 | 不携带 |
|---|---|---|
| `core-module` | path、globals、funcs | 源码模块命名空间、require/provide |
| `core-global` | label、type、init | 初始化顺序以外的模块信息 |
| `core-fun` | label、params、ret、slots、entry、blocks、src | 语法形状、作用域、局部宏、vreg 清单 |
| `core-param` | param slot、type、name | 参数值 vreg |
| `core-block` | label、instrs、term、src | fallthrough 约定 |
| `c-vreg` | id、type、kind、name、key | 颜色、spill 槽（分配阶段才产生） |
| `c-slot` | id、type、kind、name | 偏移（frame layout 才确定） |
| `c-global` | label、type | 地址（link 才确定） |
| `c-code` | label | 地址、帧大小（emit/link 才确定） |
| `core-instr` | op、args、src | 机器编码、物理寄存器（final 才出现） |
| `cfg` | entry、blocks、succs、preds、rpo、depths | 活跃集 |
| `live-info` | 活跃集、uses/defs、clobbers、call-live、ranges | 颜色、spill 决策 |
| `alloc-result` | colors、spilled | 新 IR 指令 |
| `frame-layout` | size/align、param offsets、slot offsets（统一 raw 槽区） | 指令 |

---

## 2. core 到底需要什么

core IR 必须保留语言语义，但只保留后端能理解的那部分。

### 2.1 必须保留

| 需求 | core IR 的承载 |
|---|---|
| 控制流 | block + terminator；CFG |
| 标量值 | vreg + 类型 |
| 可变局部 | 非 SSA vreg；取地址时改 slot |
| 参数 | param slot + 入口 load 到 vreg（或聚合 slot） |
| 全局 | `core-global` + `global-get/set` |
| 内存 | `slot` / `global` + 显式 `load/store` |
| 调用 | `call` + code label + args + ret-id |
| 返回 | `ret` + 函数 ret 类型 |
| 聚合 | slot + `copy-bytes` / `zero-bytes`（第二阶段） |
| 地址 | `lea` + `(ptr τ)` vreg |
| 窄整数 | `load/store` 宽度 + `norm` |
| 源位置 | `src` 全链路保留 |

### 2.2 必须消失

| 不再出现 | 原因 |
|---|---|
| scope / hname / 绑定表 | parse 后已经解析成错误或最终 key |
| `if/while/when/let/begin` | lower 成 block + jump/br |
| `field-ref/index-ref/deref/addr-of` | lower 成 `lea` + `load/store` / `copy-bytes` |
| `make/make-zero/array-of` | lower 成临时聚合槽 + 写入/清零 |
| 类型推断变量 | typecheck 后收口 |
| 模块命名空间 / require / provide | 已解析成 global/code label |
| GC/root 语义 | rt 无 GC；`val` 只是 8 字节 opaque raw word |

### 2.3 局部变量的分类规则

lower 时对每个局部/形参做一次分类：

```text
aggregate type           → slot（aggregate）
被 get-addr 取地址        → slot（local / param）
sret                     → slot（sret）
其他标量（含形参）        → vreg
```

- 标量局部即使被 `set!` 多次，也仍是同一个 vreg 的多次 def；非 SSA 支持。
- 标量形参仍然有固定 param slot，但函数体读到的是一个入口 `load` 产生的 vreg；
  ABI 参数槽与函数体值身份分离。
- 取地址的标量局部/形参走内存：读 `load`、写 `store`；`get-addr` 直接拿 slot 地址。
- 聚合参数：param slot，按值复制；函数内用地址。
- 返回值聚合：hidden sret param slot。

这个分类把“槽还是 vreg”从分配阶段前移到 lower，分配后端不再需要判断
“candidate slot”。

---

## 3. 源码 → core IR（lower）

### 3.1 typed ast 的最小形状

rt frontend 内部保留一棵 typed ast，只用于 parse/typecheck/定值检查：

```text
module  : types / globals / funs
fun     : formals / ret / body
expr    : literal | var | assign | if | when | while | begin | return
        | call | lambda-ptr | call-ptr | prim | field/index/deref/addr-of
        | make/zero/array-of | asm（本阶段不做）
```

它不需要进入 `backend/`，也不需要有纯数据序列化形式；`lower` 之后即丢弃。

### 3.2 lower 的职责

1. 建立 block/CFG；
2. 把标量表达式结果落到 vreg；
3. 把取地址/聚合值落到 slot；
4. 把 place 计算成地址 vreg 或 slot；
5. 把 `if/while` 变成显式 jump/br；
6. 把 `call` 保持为 `call`，只解析 code label 与参数；
7. 给每条 core 指令写 `src`；
8. 对 `never`/`return` 终止当前路径；
9. 分配确定性 vreg id / slot id / block label。

### 3.3 控制流

```text
if:
  brz test else
  then: ... jump join
  else: ... jump join
  join:

while:
  jump head
  head: brz test exit
  body: ... jump head
  exit:

return:
  ret value?
```

- 不要求 then 是 fallthrough；block 顺序只是布局提示。
- `if` 作为表达式：结果 vreg 在 then/else 两个分支各 def 一次，join 后使用；
  非 SSA vreg 自然表达“汇合值”。
- `while` 的循环变量：同一 vreg 在 body 中多次 def，活跃区间跨回边。

### 3.4 place / aggregate（第二阶段）

- `field-ref/index-ref/deref`：先算地址 vreg（`lea` / `binop`），标量读 `load`；
- 聚合读：复制到临时聚合 slot，再以 slot 作为值；
- `addr-of`：slot 地址直接作为 `(ptr τ)` 值；或 `lea` 到 vreg；
- `make/make-zero/array-of`：临时聚合 slot + `zero-bytes` / 逐字段 `store`；
- 聚合赋值：`copy-bytes`；
- 聚合传参/返回：slot 地址 + ABI 复制；sret 最后处理。

### 3.5 call 的 lower

```text
(call-expr type target rands)
  → (call dst code args ret-id)
```

- `code` 是编译期已知的 `core-code`；
- `ret-id` 由 lower 分配，函数内唯一；
- 聚合返回时，args 末尾追加 sret 地址（第二阶段）；
- 尾调用本阶段仍 lower 成普通 `call` + `ret`（后续再优化）。

---

## 4. 结构图与活跃性图

### 4.1 结构图（CFG）

```racket
(struct cfg
  (entry
   blocks        ; (listof core-block)
   succs         ; hash label -> (listof label)
   preds
   rpo           ; reverse postorder
   depths))      ; hash label -> natural loop depth
```

- `succs` 由 terminator 决定；
- `preds` 反向；
- `rpo` 用于确定性遍历与后续优化；
- `depths` 用于 spill 代价；不强依赖支配关系，v1 用自然循环。

### 4.2 活跃性输入契约

每个指令必须能回答：

```text
reads : (listof vreg)      ; 本条指令读取的值
defs  : (listof vreg)      ; 本条指令定义的值
clobbers : (listof preg)   ; call 破坏的物理寄存器
```

| op | reads | defs | clobbers |
|---|---|---|---|
| `const` | `()` | `dst` | `()` |
| `mov` | `src` 中的 vreg | `dst` | `()` |
| `binop`/`cmp` | `a,b` 中的 vreg | `dst` | `()` |
| `norm` | `src` 中的 vreg | `dst` | `()` |
| `lea` | `base/off` 中的 vreg | `dst` | `()` |
| `load` | `base` 中的 vreg | `dst` | `()` |
| `store` | `base` + `src` 中的 vreg | `()` | `()` |
| `copy-bytes`/`zero-bytes` | 地址中的 vreg | `()` | `()` |
| `global-get` | `()` | `dst` | `()` |
| `global-set` | `src` 中的 vreg | `()` | `()` |
| `call` | `args` 中的 vreg | `dst`（若 vreg） | 全部 caller-clobbered 分配寄存器 |
| `brz/brnz` | `v` 中的 vreg | `()` | `()` |
| `ret` | `v` 中的 vreg | `()` | `()` |

- slot/global 不进入 vreg 活跃集；它们由内存语义处理。
- `call` 的 `dst` 是 `slot` 时不算 vreg def。
- `call` 的 args 是 `slot` 时不算 vreg use。

### 4.3 liveness 产物

```racket
(struct live-info
  (cfg
   positions      ; vector of live-pos
   live-in        ; hash label -> vreg-set
   live-out
   live-before    ; vector pos -> vreg-set
   live-after
   uses           ; vector pos -> (listof vreg)
   defs           ; vector pos -> (listof vreg)
   clobbers       ; vector pos -> (listof preg)
   call-live      ; hash pos -> vreg-set；call 处“跨调用存活”的 vreg
   ranges         ; hash vreg -> (listof (cons start end))
   ))
```

`call-live` 的定义：

```text
call-live(call at pos) = live-after(call) \ defs(call)
```

即：调用之后还需要、且不是本次调用定义的值。它们跨过 call，必须离开寄存器。

### 4.4 分配如何利用 call-live

当前 ABI 没有 callee-saved 分配寄存器。因此：

```text
任意 vreg ∈ call-live(任意 call)  ⇒ 强制 spill
```

- 不插入 save/restore；
- 不需要 barrier pass；
- materialize 会在它的 def 处写 spill 槽、在 use 处读 spill 槽；
- 未来若引入 callee-saved，只需把这条规则改成“call-live 只能分配到
  non-clobbered 色”，其余不变。

这是本设计最重要的简化之一：**call 是普通指令，clobber 是活跃性/分配的约束，
不是另一个 IR pass。**

### 4.5 ranges

- 位置号是函数内扁平编号；
- 每个 vreg 的 ranges 是若干 `(start . end)`；
- 只在“布局相邻且 CFG 有边”的块边界合并（可选项；v1 不合并也不影响正确性）；
- `call-live` 的 vreg 仍有 ranges，materialize 需要知道在哪些位置读写槽。

---

## 5. 分配后端到底需要什么

### 5.1 输入

```racket
(struct alloc-input
  (fun
   liveness
   vregs          ; 确定性顺序
   candidates     ; 可用物理寄存器（GPR）
   call-live      ; vreg-set
   costs))        ; vreg -> 权重
```

分配后端**不需要**：

- 源码 AST、作用域、模块命名空间；
- `if/while` 等语言形状；
- 聚合内部字段（只需要 size/align）；
- layout 表达式；
- asm 语义。

### 5.2 vreg 的事实

每个 vreg 只需要：

```text
id / type / def 位置 / use 位置 / ranges / 是否跨 call / spill 代价
```

v1 没有：

- precolored vreg；
- 多寄存器类（只有 GPR）；
- move hint / coalescing；
- live range splitting（spill-everywhere 可后补）。

### 5.3 分配结果

```racket
(struct alloc-result
  (colors      ; vreg -> preg
   spilled     ; vreg-set
   ))
```

- 每个 vreg 要么有颜色，要么在 spilled；
- call-live 的 vreg 直接进 spilled；
- 剩余节点做一次图着色；
- 着色失败时，按代价选 victim 进 spilled，再继续（不重算 liveness）。

### 5.4 spill 槽

`spilled` 里的每个 vreg 在 spill 阶段获得一个 raw 槽：

- 所有类型按 size/align 放进统一 raw 槽区（`val` 是 8 字节 opaque word）；
- 同 size/align 且不干涉的 spilled vreg 可复用槽，const 唯一 def 可 remat；
- 槽身份稳定，offset 在 frame layout 阶段确定。

### 5.5 materialize 的职责

materialize 在分配之后运行，输入是：

```text
core IR + liveness + colors + spilled
```

输出是 final core IR：不再有 vreg，操作数只有
`preg / slot / imm / global / code`。block label 仍是整数。

按指令位置分三类处理：

| 上下文 | 允许的最终操作数 | spilled vreg 的处理 |
|---|---|---|
| 普通值位置（`binop/cmp/lea/norm/brz/brnz` 的源） | preg/imm | load 到 spill scratch |
| 目标位置（`binop/cmp/lea/norm/load/global-get` 的 dst） | preg | 用 scratch 计算，再 store 到 spill 槽 |
| 可内存值位置（`call` 参数、`ret` 值、`store` 源、`global-set` 源、`mov/const` 的 dst） | preg/slot/imm | 直接把 vreg 换成 spill 槽 |

- spill scratch 使用保留寄存器 `x5/x6/x7`，不参与分配；
- emitter scratch 使用 `x29/x30/x31`，也不参与分配；
- 一条指令最多有 3 个值操作数，因此 3 个 spill scratch 足够；
- materialize 不产生新 vreg，不需要重跑 liveness。

`mov` / `const` / `call` 的 dst 被 spill 时可以直接写槽，不经过 scratch。

### 5.6 帧布局

materialize 之后一次定稿：

```text
frame header 24B: [0] return addr, [8] no-scan marker (0), [16] parent seg offset
param slots（按 params 顺序，固定偏移）
local/aggregate/sret slots（按 core-fun slot 顺序）
spill slots（按 spill 槽顺序追加）
final size 按最大自然对齐（至少 8）对齐
```

```racket
(frame-layout
  (size n) (align n) (header 24)
  (params ((index offset kind width align) ...))   ; kind = raw | sret
  (slots ((slot-id offset) ...)))
```

- 参数槽偏移必须稳定，因为调用者用 callee 的 param-slot 偏移写实参；
- `slot-offsets` 同时覆盖参数、局部、聚合、sret、spill 槽；
- 帧内没有 `ptr/raw/value` 分区，也没有 GC `layout` 投影；
- `SFP[1]` 写 0 作为 no-scan/reserved 标记；
- call 的“本帧大小”在 emit 时直接读 frame-layout；
- 不再需要旧实现的帧压缩 / `m-code-size` 符号。

---

## 6. ABI 与 emit

### 6.1 固定寄存器

沿用现有 ABI：

```text
s7  seg      s8  slim     s9  lim
s10 ap       s11 sfp
```

- `x29/x30/x31`：emitter scratch；
- `x5/x6/x7`：spill scratch；
- 其余 GPR 中选出分配寄存器（排除固定角色和 scratch）。

### 6.2 call 展开

`call` 在 emitter 中展开，使用保留 scratch，不产生 vreg：

```text
x30 = sfp + self-frame-size
x31 = ret-label              ; store x31, 0(x30)
store x0, 8(x30)             ; SFP[1] no-scan marker
x31 = sfp - seg              ; store x31, 16(x30)

for arg in args:
  x29 = value(arg)           ; preg / slot / imm
  store x29, param-off(x30)  ; 按 callee param type 的宽度

s11 = x30
jump callee

ret-label:
  dst <- a0                  ; 标量返回；聚合走 sret（第二阶段）
```

- `self-frame-size` 是当前函数最终 frame-layout 的大小；
- `param-off` 来自 callee 的最终 frame-layout；
- `ret-label` 已在 core IR 的 `call` 上；
- 参数是 slot 时，emitter 用 x29 load；
- 参数是 imm 时，emitter 用 x29 `li`；
- 没有 ABI 展开 pass，也没有 ABI 临时 vreg。

### 6.3 函数入口与返回

- 入口 block 已有参数 `load`（标量）或聚合 slot 使用；
- rt 无 GC，emitter prologue 不做 value/ptr 区清理或初始化；
- 返回序列沿用固定四条：
  ```text
  ld  x30, 0(s11)
  ld  x31, 16(s11)
  add s11, s7, x31
  jalr x0, x30, 0
  ```
- 标量返回先把值装入 `a0`；聚合返回走 sret（第二阶段）。

### 6.4 final verify

emit 前检查：

- 无 `c-vreg`；
- `c-slot` 的偏移已定；
- `preg` 属于机器寄存器；
- `call` 的目标存在；
- 分支目标存在；
- 帧大小 ≥ 所有槽末尾；
- `ret` 类型与函数签名一致。

---

## 7. 镜像

第一阶段不接 asm module，但 final image 仍需要 boot。

### 7.1 boot

在 `backend/boot.rkt` 直接生成固定原生序列，而不是解析 `boot.asm`：

```text
la   x23(seg), arena
addi x27(sfp), x23, 64
la   x24(slim), arena-end
la   x26(seg-ap), heap
la   x25(seg-lim), heap-end
j    main
```

- `main` 由显式镜像入口/boot 指定；
- `heap`/`heap-end` 是最小分段栈 arena（溢出段 bump 区），不是 GC 堆；
- 这段序列只依赖 boot/data 符号，不依赖 asm consumer。

### 7.2 段与描述符

保留旧的 section 结构，但第一阶段可以固定：

```text
text     : 每个 module 的 code
data     : 有初值的全局 + 常量数据 + 分段栈 arena
```

- rt 不发射 code-desc / layout；可选 scheme boundary adapter 另行生成；
- measure → link → encode 顺序不变；
- 地址由 link 表决定，不在 emit 时写死。

### 7.3 入口

- 镜像入口/boot 约定选择 boot 起点；
- flat image 的 entry 地址来自 link 表；
- 第一阶段只支持统一 raw 帧布局；不生成 scheme GC layout module。

---

## 8. 固定流水线

```text
rt syntax
  → typed ast
  → core IR
  → verify-core
  → cfg
  → liveness
  → allocate（颜色 + spilled）
  → materialize（无 vreg）
  → frame layout
  → verify-final
  → emit（展开 call）
  → collect sections
  → measure
  → link / layout
  → encode
  → flat image
```

关键不变量：

```text
lower 之后不再出现语言形式
liveness 只跑一次
分配只跑一次
materialize 不产生 vreg
emit 之前不再有新指令形状
```

---

## 9. 不变量

| ID | 不变量 |
|---|---|
| IR1 | core IR 不含 scope / 绑定表 / 语言控制形式 |
| IR2 | 标量值是 vreg；内存是 slot/global；只有 load/store/copy/zero 访问内存 |
| IR3 | vreg 非 SSA，但同一 vreg 的所有 def 类型一致 |
| IR4 | 聚合和取地址局部不进入 vreg |
| IR5 | load/store 的偏移只允许立即数；动态地址先 lea/binop |
| IR6 | call 在 core IR 中是普通指令；ABI 只在 emit 展开 |
| IR7 | liveness 是唯一活跃性分析；分配不重算 liveness |
| IR8 | 跨 call 的 vreg 强制 spill，不插入 save/restore |
| IR9 | materialize 之后不再有 vreg |
| IR10 | frame layout 在 materialize 之后一次定稿 |
| IR11 | 每条 core 指令都有 src；label/ret/call 可带 synthetic/derived source |
| IR12 | vreg id、slot id、block label、颜色顺序、spill 选择全部确定性 |

---

## 10. 实施顺序

| 阶段 | 内容 | 验收 |
|---|---|---|
| C1 | `core/ir.rkt` + `verify.rkt` | 手写 IR 校验 |
| C2 | `core/cfg.rkt` + `liveness.rkt` | 直线/分支/循环/调用 live 集 |
| C3 | `regalloc.rkt` + `materialize.rkt` | call-live 强制 spill；final IR 无 vreg |
| C4 | `frame.rkt` + `emit.rkt` | 标量 load/store/call/ret native |
| C5 | `image.rkt` + `boot.rkt` | 固定 boot + flat image |
| C6 | `lang/rt` 最小 frontend | syntax → typed ast → core IR |
| C7 | QEMU | hello/count 级输出 |

C1–C5 可以用手写 core IR 测试，不依赖 rt 语法前端。C6 再补源码路径。

---

## 11. 已拍板的决定

1. **所有标量局部/形参都是 vreg（包括 val）**；只有取地址局部、聚合、param slot、
   sret、spill 是 slot。
2. **第一阶段使用内部固定布局**；不解析 layout module，不接 `layout-bind`。
3. **rt 无 GC**：帧内统一 raw 槽区，`SFP[1]` 写 no-scan 标记 0，不做 GC layout
   投影或 value/ptr 区初始化。
