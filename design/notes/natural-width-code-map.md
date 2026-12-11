# 自然宽度 / RA / BIR 校验：代码地图

> 记录 `0018` 落地后的代码组织：局部设计逻辑、主干流程、数据结构、函数命名。
> 目标不是重复 `07/08/13`，而是回答“这些新增代码分别放在哪、为什么放这、名字怎么起”。

---

## 1. 一句话模型

```text
type       = 用户意图（宽度 + 符号性 + 类型类）
slot       = 存储位置 + type
register   = 64 位 canonical 值
memory     = 按 type.size/align 存储
slot-load  = memory -> canonical（扩展）
slot-store = canonical -> memory（截断），home 保持 canonical
```

所有宽度信息来自 `type`，不在 BIR / RA / backend 里重新猜。

---

## 2. 层与主干流程

```text
surface datum
  │ rt/parse
  ▼
rt core-expr
  │ rt/typecheck
  ▼
typed core-expr
  │ rt/flow
  ▼
flow-core
  │ bir/lower-rt
  ▼
BIR (bir-code / slot.type / bir-code.ret / bir-global.type)
  │ bir/verify          ← 类型/宽度自洽检查
  ▼
BIR
  │ machine/            ← 扁平位置 + CFG liveness + live interval
  │ bir/slot-regs       ← 全函数 RA，home canonical
  ▼
BIR + regs
  │ vasm/               ← i-asm -> asm-region 接入
  │ asm-region/         ← region 局部 vreg、图着色
  ▼
BIR + allocated asm
  │ backend/emit        ← 类型感知 load/store、调用、global、镜像
  ▼
image
```

| 层 | 新增/修改 | 责任 |
|---|---|---|
| `common/type.rkt` | 语义确认 | `bnum width/signed?`、`size/align`、bool |
| `common/frame.rkt` | 自然宽度 | slot 携带 type；真实 size/align；frame 16 对齐 |
| `bir/lower-rt.rkt` | 创建 slot / truncate 修正 | `slot(type)`、`bir-code.ret` |
| `bir/verify.rkt` | 新增 | BIR 类型/宽度校验 |
| `bir/slot-regs.rkt` | 全标量 RA | 候选、canonical home、确定性排序 |
| `vasm/elaborate.rkt` | asm coalesce 修正 | 只有 `out/inout` 与 home 合并 |
| `backend/emit.rkt` | 类型感知访问 | load/store、调用、global、asm、data/bss |
| `driver/*` | 接入 | lower 后调用 verifier |

---

## 3. 数据结构

### 3.1 `type`（`common/type.rkt` / `common/module-symbol.rkt`）

```racket
(struct type (labels kind size align gc info))
```

- `size`：存储字节数。
- `align`：存储对齐。
- 整数：`info = (bnum width signed?)`，`width` 是 bit 数。
- `bool`：`info = (scalar bool)`，`size = 1`。
- `ptr` / `lambda-ptr` / `val`：8 字节。

关键访问器：

```text
type-size         存储字节
type-align        存储对齐
int-type?         是否 bnum
bnum-width        8/16/32/64（bit）
bnum-signed?      是否有符号
type-bool? / type-ptr? / type-lambda-ptr?
type-struct? / type-array? / type-value?
```

### 3.2 `slot`（`common/frame.rkt`）

```racket
(struct slot
  (region      ; 'raw | 'value
   type        ; type struct，宽度唯一真相
   key         ; key | #f（temp）
   temp?
   name
   off
   size        ; 存储字节，来自 type-size
   align)      ; 来自 type-align
  #:mutable)
```

- `region = 'value`：`val`，固定 8B，GC 扫描。
- `region = 'raw`：标量 / ptr / lambda-ptr / bool / 聚合。
- `slot-map : key -> slot` 只收录带 key 的局部/参数；临时槽不进 map。

### 3.3 `frame-layout`

```racket
(struct frame-layout
  (size align ptr-base ptr-n raw-base raw-n val-base val-n
   n-param param-slots flags slot-map slots))
```

- `raw-base = 24`，`raw-n = ceil(raw-size / 8)`（兼容字段；raw 不扫描）。
- `val-base` 之后是 8B value 槽。
- `size` 按 16 对齐。
- `param-slots` 是自然宽度参数槽偏移。

### 3.4 `bir-code` / `bir-global`

```racket
(struct bir-code (label sym params ret layout entry blocks regs))
(struct bir-global (label type init))
```

- `params : (list slot)`。
- `ret : type`；供 verifier 校验 `i-ret` / `i-call`。
- `regs : hash slot -> preg` 或 `#f`，是 BIR RA 结果。
- `bir-global.type` 是全局槽宽度/对齐/加载方式的唯一来源。

### 3.5 BIR 指令中与宽度相关的字段

```racket
(struct i-binop (op dst a b))       ; a/b : slot | integer
(struct i-norm (dst src type))      ; 显式规范化
(struct i-cmp (cc dst a b))
(struct i-load (type dst addr off))
(struct i-store (type addr off src))
(struct i-call (dst sym rands ret-id))
(struct i-call-ptr (dst target rands ret-id))
(struct i-ret (value))
(struct i-asm (bind effects instrs))
```

类型大多从 slot 取；`i-load/i-store/i-norm` 显式带 type；
`i-call` 的返回类型来自 callee 的 `bir-code.ret`；
`i-call-ptr` 的参数/结果来自 target slot 的 `lambda-ptr` 签名。

### 3.6 vasm

```racket
(struct vreg (name type))
(struct vbind (vreg mode source))   ; mode : in | out | inout | temp
(struct vinstr (instr reads writes))
(struct vblock (vregs binds effects instrs fixed))
```

- vreg 的 `type` 用于 asm 边界和 RA 校验。
- `temp` 是 raw 64 位 scratch；`in/out/inout` 才是宽度感知的 rt 接口。

### 3.7 verifier 内部数据

`bir/verify.rkt` 不新增公开 AST；只使用：

```text
by-sym    : code-symbol -> bir-code
by-global : label -> type
```

---

## 4. 函数命名

### 4.1 `common/frame.rkt`

| 函数 | 作用 |
|---|---|
| `layout-add-slot!` | 按 `type-size/align` 分配 raw/value 槽 |
| `layout-add-param!` | 分配参数槽并追加 `params` |
| `layout-add-temp!` | 分配临时槽 |
| `layout-finish!` | 定稿 value 偏移、frame-size、raw-n、slot-map |
| `layout-slot` | key -> slot |

命名规则：`layout-add-*` 分配，`layout-*!` 修改 builder，`layout-finish!` 收口。

### 4.2 `backend/emit.rkt`

| 函数 | 作用 |
|---|---|
| `load-mnemonic` | 类型 -> load 助记符 |
| `store-mnemonic` | 类型 -> store 助记符 |
| `normalize-reg` | 把寄存器值按类型规范到 64 位 canonical |
| `slot-load-mem-at` | base + slot 偏移 -> load |
| `slot-store-mem-at` | base + slot 偏移 -> store |
| `slot-load-mem` / `slot-store-mem` | 默认 base = `s11` |
| `slot-load` | home 优先；否则内存 load |
| `slot-store` | home 规范化；否则内存 store |
| `slot-load-at` / `slot-store-at` | 调用者写 callee 参数槽 |
| `load-scalar-at` / `store-scalar-at` | 地址已在寄存器时使用 |
| `global-type` / `global-align` / `global-size` | 全局布局 |
| `global-value-width` / `global-init-value` / `mask-init-value` | data 初值宽度 |
| `global-type-of` | BIR global 指令 -> type |
| `lambda-ptr-param-types` | 间接调用参数类型 |

命名规则：

- `load-*` / `store-*`：机器访问。
- `*-mnemonic`：类型 -> 指令名。
- `slot-*-at`：带自定义 base 的槽访问。
- `*-scalar-at`：地址已在寄存器。
- `global-*`：全局槽布局/初值。
- `normalize-*`：把值收口到 canonical。

### 4.3 `bir/slot-regs.rkt`

| 函数 | 作用 |
|---|---|
| `register-slot?` | 是否 raw 标量/ptr/lambda-ptr/bool 且非取址 |
| `candidate-slots` | 收集 RA 候选 |
| `slot-order-key` | `off:name`，确定性着色顺序 |
| `color-candidates` | 图着色 |
| `insert-call-spills` | call 点 spill/reload |
| `instr-use-def` / `term-use-def` / `block-live-in` | liveness |

命名规则：

- `*-slot?` / `candidate-*`：候选。
- `*-use-def` / `*-live-in`：数据流。
- `*-order-key`：确定性排序键。
- `insert-*-spills`：RA 插入的伪指令。

### 4.4 `vasm/elaborate.rkt`

| 函数 | 作用 |
|---|---|
| `coalesce-instr` | 给 out/inout 的 vreg 加 region 级 `fixed-reg` |
| `elaborate-vasm` / `elaborate-code` | vasm 主流程：逐 i-asm 调 asm-region |
| `i-asm->region` | raw i-asm -> asm-region |
| `elaborate-region` | region validate -> liveness -> coloring |

关键规则：

```racket
(memq mode '(out inout))
```

`in` 只读，不能和 home 共用寄存器，否则 asm 写 vreg 会破坏 home 的 rt 值。

### 4.5 `bir/verify.rkt`

| 函数 | 作用 |
|---|---|
| `verify-module` | 入口：建 `by-sym` / `by-global`，逐 code 检查 |
| `verify-code` | 参数 + 指令 |
| `verify-instr` | 按指令分派 |
| `verify-const` / `verify-norm` / `verify-cmp` / `verify-binop` | 单类指令规则 |
| `verify-call` / `verify-call-ptr` / `verify-tailcall` / `verify-tailcall-ptr` | 调用 |
| `verify-ret` | 返回类型 |
| `verify-asm` | asm bind |
| `slot-type!` / `storage-width!` / `same-type!` / `same-width!` | 基础断言 |
| `operand-type` / `same-or-imm!` / `b64-or-imm!` / `bool-slot!` | 操作数规则 |
| `no-aggregate!` / `void-or-never?` | 类别规则 |

命名规则：

- `verify-*`：按对象分派的检查函数。
- `*-!`：失败即 `error` 的断言。
- `*-or-imm!`：允许 slot 或立即数。
- `operand-type`：slot -> type；integer -> `#f`。

### 4.6 driver

| 函数/位置 | 作用 |
|---|---|
| `driver/program.rkt` `assemble-program` | lower 后立即 `verify-module` |
| `driver/flow.rkt` lower stage | 单模块 `--emit lower` 也校验 |

---

## 5. 局部设计逻辑

### 5.1 为什么 `slot` 携带 `type`

如果只有 `size`：

```text
b8 和 s8 都是 size=1
```

无法知道 load 用 `lbu` 还是 `lb`，store 后如何规范化。
所以 `slot.type` 是唯一真相，`size/align` 只是派生缓存。

### 5.2 为什么 load/store 在 backend

宽度 -> 机器助记符是目标相关的：

```text
b8  -> lb/lbu/sb
b16 -> lh/lhu/sh
b32 -> lw/lwu/sw
b64 -> ld/sd
bool -> lbu+andi/sb
```

`common/frame` 不应该知道 RISC-V 助记符；`backend/emit` 是唯一做机器映射的层。

### 5.3 为什么 RA 用 canonical home

寄存器是 64 位的，`b8` 没有“8 位寄存器”。  
所以 home 里必须是规范值：

```text
b8  -> 0..255 / -128..127
bool -> 0/1
```

这样：

- home load 不需要再扩展；
- home store 只需按类型收口；
- spill/reload 用内存宽度；
- asm in/out 仍是同一套 canonical 边界。

### 5.4 为什么 `in` 不能与 home coalesce

`in` 的语义是“读 rt 变量”，不是“写回 rt 变量”。  
如果 asm 写这个 vreg 且它与 home 共用寄存器，home 的值会被破坏，但 slot 不会写回。

所以：

```text
out/inout -> 可以 coalesce，out 边界会 slot-store 规范化
in        -> 必须单独寄存器，边界 slot-load 复制
```

### 5.5 为什么 verifier 放在 lower 之后

lower 是“类型信息最后一次完整出现”的地方：

- slot.type 已定；
- bir-code.ret 已定；
- global.type 已定；
- call 形参/返回已定；
- asm bind 已解析。

RA 之后会插入 `i-spill`/`i-reload`，但不再改变类型。  
所以在 lower 后立即校验，错误定位最靠近源头。

### 5.6 `truncate` 为什么特殊

旧实现：

```text
shl 到目标高位 -> 写入窄槽 -> shr/sar
```

自然宽度后，写入窄槽这一步就会截断，第二次 shift 已经丢失高位。  
所以 `truncate` 直接 `i-norm d src target`：

```text
按目标宽度规范化 -> store 截断
```

`zext/sext` 仍按源宽度展开，因为它们是“改变解释/扩展”的操作。

---

## 6. 关键不变量

1. **类型单一来源**：`slot.type` / `bir-code.ret` / `bir-global.type` / `lambda-ptr` 签名。
2. **内存宽度 = type-size**：frame/global/data/bss/字段/数组。
3. **BIR 值 = 64 位 canonical**：load 扩展，store 截断。
4. **home 寄存器 = canonical**：`slot-store` 到 home 必须规范化。
5. **聚合不按值访问**：只能 `get-addr` / `field-*` / `index-*`。
6. **`val` 暂不进入 raw RA**：没有 safepoint 栈映射。
7. **asm `in` 不 coalesce**：避免写坏 home。
8. **确定性**：RA 着色按 `slot-off:name`，spill 列表按 slot 顺序。

---

## 7. 测试

| 测试 | 覆盖 |
|---|---|
| `compiler/tests/rt/width-test.rkt` | 相邻 b8 参数、bool、全局类型、窄槽 RA |
| `compiler/tests/e2e/width-test.rkt` | b8/bool/global/lambda-ptr/asm 的 QEMU 行为 |
| `compiler/tests/rt/bir-verify-test.rkt` | valid lower；mov/binop/ret/cmp 破坏后报错 |
| `compiler/tests/rt/slot-regs-test.rkt` | `in` 不与 home coalesce；spill/reload |
| `compiler/tests/rt/lower-test.rkt` | frame 对齐、slot-map、truncate 相关 lowering |

当前：

```text
703 unit/integration/arch
15 QEMU e2e
```

---

## 8. 当前边界

- `val` 仍留在 value 区；进入寄存器需要 safepoint stack map。
- `struct`/`array` 不参与 RA，只能取地址。
- `temp` vreg 是 raw 64 位 scratch；`in/out/inout` 才是宽度感知接口。
- verifier 不检查 `i-spill`/`i-reload` 之后的状态（它们在 RA 后插入，类型已由 slot 决定）。
- `i-norm` 仍保留为显式规范化；普通算术的截断由 `slot-store` 完成。
