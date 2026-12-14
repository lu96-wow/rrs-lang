# rt ABI：复用纯 Scheme 帧设计的静态机器层调用约定

> 状态：RA1 已落地（slot 分类含 val/value、ptr/raw/value 三区、动态 align、
> param kind/width/align、`frame-layout->layout` 投影）；RA2 已落地收窄版
> （ABI 角色语义名 `rv/sfp/seg/...`、call/return 使用 `rv`；layout 数据保留在
> 编译器但暂不生成到镜像，`SFP[1]` 写 0 占位）。backend 已接入栈检查、
> 分段栈 overflow/underflow（至少 4096B 新段）、tailcall（原地重建 + 重叠
> fallback）；inline asm 已接入。聚合参数/hidden sret、layout 发射、
> prologue value/ptr 初始化、运行时分配器/GC 尚未实现。目标位置是
> `compiler-rebuild/` 的 rt consumer。前提：`scheme-abi.md` 定义了纯 Scheme
> ABI 重构；本文定义 rt 如何**直接复用**这套帧/栈/调用协议，同时保留 rt 作为
> “静态类型 + 指针/数组/值聚合 + 运行时实现语言”的差异。
>
> 与 `rt-overall.md` 的关系：`rt-overall.md` 描述 rt 编译器整体流水线；
> 本文取代其中分散的 ABI/寄存器/帧/调用条款。实现和本文冲突时，以本文为准，
> 再回写 `rt-overall.md`。

---

## 0. 结论

**可以直接复用 scheme 的帧设计，但不把 scheme 的语言级机制复制进 rt。**

共享的纯 Scheme ABI 核心：

- 固定角色寄存器：`sfp/seg/slim/ap/lim` + 单值返回 `rv`；
- 其余 GPR/FPR 全是 scratch，没有 callee-saved scratch；
- 帧头固定 3 字：
  - `SFP[0]` 返回地址；
  - `SFP[1]` `layout` 指针；
  - `SFP[2]` 父帧段内偏移；
- 帧内 `ptr / raw / value` 区域 + frame 级静态 `layout`；
- caller 建帧、纯栈传参、跳转调用；
- callee 执行 `SFP[0]/SFP[2]/seg` 返回，caller 不恢复 `sfp`；
- 尾调用原地重建目标帧；
- 堆上分段栈、64B 段头、溢出分配新段、段底 underflow；
- `sp`/`ra` 不属于 ABI，不使用 C 栈；
- safepoint/GC 的帧扫描契约（`val` tag 检查、`ptr` 无条件、`raw` 跳过）。

rt 自己的差异：

- rt 是静态类型语言：没有 closure 对象、没有动态调用目标读取、没有 arity 检查
  （直接调用和 `lambda-ptr` 调用的目标在编译期确定）；
- rt 有 `(ptr τ)`、`addr`、`b8..s64`、`bool`、`lambda-ptr`、`struct`、`array`
  等 raw 类型/值聚合；它们全部进 `raw` 区，不会被 GC 当作 Scheme 指针扫描；
- rt 有 `val` 类型：tagged Scheme 值，进 `value` 区，GC 按 tag 检查；
- rt 聚合参数/返回值用参数槽按字节复制，聚合返回使用纯 ABI 的 hidden sret
  指针（追加在源级 formals 之后），不是 C ABI 的返回寄存器分类；
- rt 编译器**不插入** `alloc`/safepoint/GC/trap；GC 和分配器由 rt 运行时库实现；
- 但 rt 帧仍然必须有正确的 `layout` 和 `value/ptr/raw` 信息，因为运行时库
  可以在 rt 调用内部触发 GC，此时 GC 会扫描同一分段栈上的 rt 帧。

---

## 1. 非目标

v1 rt ABI 不做：

- C ABI / FFI 兼容：没有 C 参数寄存器、C callee-save、C 栈帧、C struct 分类；
- C 机器栈：不使用 `sp`/`ra` 做 Scheme/rt 调用返回；
- closure、`apply`、`case-lambda`、continuation、prompt、`trap` 语言形式；
- 动态目标读取和运行时 arity 检查；
- 语言级 GC/safepoint 插入（由运行时库自己控制进入 GC 的时机）；
- 浮点/向量寄存器类（若将来加，作为 raw 值处理，不改变本帧 ABI）。

---

## 2. 寄存器

与 `scheme-abi.md §2` 完全一致。

### 2.1 固定角色

| 物理寄存器 | 名 | 含义 |
|---|---|---|
| `x27` | `sfp` | 当前帧基址 |
| `x26` | `ap` | GC 分配指针 |
| `x25` | `lim` | 分配上限 |
| `x24` | `slim` | 当前段上限 |
| `x23` | `seg` | 当前段基址 |
| `x10` | `rv` | 单值返回寄存器（raw 标量或 `val`，由调用签名决定解释） |
| `x0` | zero | 零寄存器 |

- `rv` 是 Scheme/rt 共享的单值返回位置，不是 C 的 `a0/Cretval`；它只在
  call/return 边界承担约定，其他位置 `x10` 仍作为普通候选分配寄存器使用
  （当前 `core/registers.rkt` 的 16 个 candidates 包含 `x10`）。
- 其余 GPR/FPR 全部 caller-clobbered scratch；没有 callee-saved scratch。
- `sp`/`ra` 不是 ABI 角色；v1 可以继续不分配；平台中断/未来独立 FFI adapter
  自行保存。
- `scheme-abi.md §2.3` 的保留设计项同样适用于 rt：`%tc/%trap/%cp/%ac0/...`
  等当前不固定，未来可自由设计，但启用时需同步修订 ABI 和分配约束。

### 2.2 rt 源语言寄存器约束

- rt 的原始标量/`addr`/`(ptr τ)`/`lambda-ptr` 可以参与寄存器分配；
- `val`、`ptr`、聚合、取地址槽走帧槽（见 §3.4），不得在 GC 边界只存在寄存器中；
- asm 块通过 `fixed-reg` 接触 `s7–s11` 等角色寄存器时，必须遵守本 ABI；
- `x0/x1(ra)/x2(sp)` 的 `fixed-reg` 限制沿用现有 rt 规则；这不把 `ra/sp`
  变成调用 ABI。

### 2.3 caller-saved / callee-saved 与性能取舍

rt 与 scheme 共享默认 ABI：**没有 callee-saved scratch**，所有 scratch 都是
caller-clobbered。

- raw 标量/`addr`/`(ptr τ)`/`lambda-ptr` 可以寄存器分配；
- 跨调用仍 live 的寄存器值由 caller 按 liveness spill 到 raw 帧槽；
- `val`/`ptr`/聚合始终帧槽，不需要额外寄存器保存；
- 固定角色 `sfp/seg/slim/ap/lim` 由 ABI 全局维护，不是 callee-saved scratch；
- `rv` 是返回寄存器，调用后立即读取，不跨调用保存。

为什么 rt 也沿用这一选择：

1. **与 scheme 共用同一调用约定**：rt 运行时函数会被 scheme/GC/段管理路径调用，
   统一 clobber 规则避免两套 register-save 协议和 marshal/stub；
2. **GC 可能在任何 rt 运行时调用内部触发**：`val`/`ptr` 必须在帧槽，寄存器
   不能作为 GC root；
3. **callee 轻量**：rt 大量小函数/asm 块不需要统一保存固定 callee-save 集合；
4. **caller 精确 liveness**：只保存跨 call live 的 raw 寄存器值，不是保存全部
   寄存器堆。

性能上：

- 短函数/leaf/动态调用多：caller-save 更合适；
- 长 live range 跨大量小调用：callee-save 可能更省，可用内联、直接调用过程间
  clobber 特化、帧槽布局优化、精确 liveness spill 缓解；
- 若将来证明某条无 GC 热路径必须用 callee-saved，应作为显式扩展 calling
  convention，不改变默认 rt/scheme ABI。

---

## 3. 类型与槽分类

### 3.1 rt 类型

以 `rt-syntax.md §4` 为准，rt 表面类型包括：

```text
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | addr
    | (ptr τ)
    | val
    | bool | void | never
    | char | string | bytes
    | (lambda-ptr f)
    | (struct <label-chain>)
    | (array τ n)
    | (vector τ n)
```

- `b*`/`s*`：机器整数；
- `addr`、`(ptr τ)`：8 字节 raw 指针/地址；
- `char`：4 字节 raw Unicode scalar；`string`/`bytes`：8 字节 raw handle；
- `lambda-ptr f`：8 字节 raw 代码入口地址，目标函数由类型携带；
- `struct`/`array`/`vector`：值聚合，raw 存储；
- `val`：Scheme tagged word，可能持有可移动 GC 堆指针；
- 聚合内不允许 `val` 字段/元素。

注意：backend 的最小类型视图（`core/types.rkt`）目前只认
`bnum/ptr/lambda-ptr/struct/array` + `bool/addr/val/void/never`；rt 前端在 lower
时把 `char` 投影为 `b32`、`string`/`bytes` 投影为 `(ptr b8)`、`vector` 投影为
等长 `array`。

### 3.2 槽分类

| rt 类型 | 槽类 | GC |
|---|---|---|
| `b8`–`s64`、`bool` | `raw` | 永不扫描 |
| `addr` | `raw` | 永不扫描 |
| `(ptr τ)` | `raw` | 永不扫描（typed pointer 不是 GC 指针） |
| `lambda-ptr f` | `raw` | 永不扫描 |
| `char` / `string` / `bytes` | `raw` | 永不扫描；前端投影为 raw scalar |
| `struct`、`array`、`vector` | `raw` 存储 | 不参与寄存器分配；整体按字节复制/清零 |
| `val` | `value` | 读 low-bit tag，仅 `000` 追踪 |
| 内部 `ptr` 槽（可选） | `ptr` | 已知 managed scheme heap 指针，无条件追踪 |

注意区分：

- **`(ptr τ)` 是 raw typed pointer**，放在 `raw` 区，不被 GC 当作 Scheme 堆指针；
- **`ptr` 槽类**是 `scheme-abi.md`/`scheme-gc.md` 的 GC 槽类，只用于“可证明是
  managed scheme heap 指针”的内部位置（例如运行时 root table）；rt 源语言默认
  不产生 `ptr` 槽，布局描述里 `ptr` 区可以为空。

### 3.3 `val` 限制

沿用原设计：

- `val` 只能赋值/传参/返回、`value-tag`、无分配区内的借用；
- 禁止对 `val` 做算术、比较、字段访问/数组下标；
- `val` 不得作为 `struct` 字段或 `array` 元素；
- 需要 raw 观察 scheme 对象时，只能在无分配区里显式 `unsafe-borrow` +
  `object-as-layout`，不得把 `val` 混进 raw 聚合。

### 3.4 槽落位规则

```text
raw 标量/addr/(ptr τ)/lambda-ptr  -> 可寄存器分配；跨 call spill 到 raw 区
struct/array/vector/取地址局部      -> raw 区 slot；不参与寄存器分配
val                                -> value 区 slot；不参与寄存器分配
内部 ptr 槽（若有）                -> ptr 区 slot；不参与寄存器分配
```

理由：

- rt 编译器不插入 safepoint；若 `val` 只存在寄存器中，运行时库在任意调用点
  触发 GC 时无法找到它；
- 把 `val`/`ptr` 固定在帧槽后，只要 rt 帧有正确 `layout`，GC 可在任何由
  runtime 调用的 GC 入口精确扫描；
- raw 标量不是根，可以在寄存器/raw spill 槽里任意分配。

---

## 4. 帧布局

### 4.1 帧头

和 scheme 完全一致：

```text
SFP[0]  返回地址（raw code）
SFP[1]  layout 指针（raw, rodata）
SFP[2]  父帧段内偏移（0 = 本段最老帧）
```

帧头固定 24 字节，所有槽偏移都包含这 24 字节。

### 4.2 区域

```text
高地址
┌───────────────────────────┐
│ value 区                  │  tagged Scheme 值（val）；tag 检查扫描
├───────────────────────────┤
│ raw 区                    │  rt 标量/addr/(ptr τ)/struct/array；永不扫描
├───────────────────────────┤
│ ptr 区                    │  已知 managed heap 指针（内部/root）；无条件扫描
├───────────────────────────┤
│ SFP[2] 父帧段内偏移       │  raw
│ SFP[1] layout 指针        │  raw, rodata
│ SFP[0] 返回地址           │  raw, code
└───────────────────────────┘ ← SFP
低地址
```

- rt 的参数槽/局部槽按类型落区：
  - raw 标量、`addr`、`(ptr τ)`、`lambda-ptr`、聚合 -> `raw` 区；
  - `val` -> `value` 区；
  - 隐藏 sret 指针 -> `raw` 区（一个 8 字节参数槽）。
- 槽顺序确定性：
  1. 参数槽按签名顺序；
  2. 隐藏 sret 指针槽（如果返回聚合）追加在源级参数之后；
  3. 局部/聚合/sret/取地址槽按源码声明/首次出现顺序；
  4. spill 槽最后追加。
- `frame-size` 为 `layout.align` 的倍数；`align` 至少 8，按 raw 字段最大自然
  对齐（没有 C 栈的 16 字节强制要求）。
- prologue 对 `value` 区和 `ptr` 区填 `undefined`/安全值，除非编译器证明
  全定值（`all-value-init`）。这样 GC 在任何 runtime 调用点扫描都不会把未初始化
  垃圾当堆指针。

### 4.3 运行时 `layout` 描述符

与 scheme 共享形状，rt 额外需要 raw 区字节数：

```scheme
(layout
  (size     <bytes>)             ; 总大小，含 24B 头
  (align    <bytes>)             ; 帧对齐
  (ptr      (base count))        ; ptr 区，8 字节/槽；rt 可为 0
  (raw      (base size count))   ; raw 区，字节数 size；count = ceil(size/8)
  (val      (base count))        ; value 区，8 字节/槽
  (n-param  <source-arity>)      ; 源级形参数
  (params   ((i offset kind width align) ...))
  (flags    (sret? all-value-init? has-raw? ...)))
```

- `params` 包含源级参数槽；聚合返回时隐藏 sret 指针槽
  `kind = sret`，位于源级参数之后；
- `i` 从 0 递增；`offset` 相对 `SFP`；
- `kind ∈ {raw, value, ptr}`；rt 聚合参数 `kind = raw`，用字节数复制；
- `width` 对 raw 标量有意义（1/2/4/8），聚合用 `align`/`size` 从函数签名读取；
- `params` 和 `raw/val/ptr` 足以让 caller 写实参、GC 扫帧、tail call 复制参数。

编译期内部还可以有更丰富的 `frame-layout`（含每个 slot id 的 offset），但
运行时/GC 只依赖上面的 `layout` 描述符。当前 `core/frame.rkt` 已实现
`frame-layout->layout` 投影，但镜像尚未发射 layout 数据；emit 暂时把 `SFP[1]`
写成 0 占位。

### 4.4 `code-desc`

rt 与 scheme 同构：

```scheme
(code-desc
  (entry       <code-label>)
  (frame-size  <bytes>)
  (layout-ptr  <layout-label>)
  (n-param     <source-arity>)
  (flags       (sret? variadic? ...))
  (name        <debug-name>))
```

- rt 直接调用时，caller 从编译期声明/目标 label 已经知道 layout 与 frame-size，
  不需要运行时读 `code-desc`；
- 仍需生成 `code-desc`，用于：
  - 被运行时/GC/exception 调试识别；
  - 未来被包装成 scheme 可见 procedure 时提供统一描述；
  - 保持 rt/scheme `code` 同构（同一 ABI）。

---

## 5. 调用

### 5.1 直接调用（rt 主路径）

`f(arg ...)` 或 `(lambda-ptr-call p arg ...)` 的目标由编译期确定。设目标函数
`f` 的源级有 `N` 个形参，返回类型决定是否有 `sret` 隐藏参数：

```text
1. 按源码顺序求值实参到调用者自己的槽（val/raw/aggregate 各自落槽）
2. 目标 layout / frame-size / param-slot 均编译期已知，无 closure/arity 检查
3. 栈检查：
     sfp + mysize + rsize <= slim
4. 建帧：
     new    = sfp + mysize
     new[0] = 返回地址（调用点 label）
     new[1] = 目标 layout
     new[2] = sfp - seg
5. 写参数：
     - raw 标量：按目标 param 槽宽度写 1/2/4/8 字节
     - (ptr τ)/addr/lambda-ptr：8 字节写
     - val：8 字节 tagged word 写到 value 参数槽
     - 聚合：从调用者聚合临时槽按字节复制到目标 raw 参数槽
     - 返回聚合：把调用者提供的 sret 返回槽地址写到目标 sret 参数槽
6. sfp = new; jmp f.entry
```

约束：

- 第 3 步到第 6 步之间没有分配/GC/safepoint；实参必须先落到调用者槽里；
- 实参只经帧参数槽传递，没有参数寄存器数量上限/溢出区；
- 聚合传参按字节复制，被调修改独立副本，调用者实参不受影响；
- `rt` 编译器不做语言级 GC 检查；但若第 5 步的复制序列中间有 runtime 调用，
  必须先在调用者槽里准备好实参，且不留下半填新帧。

### 5.2 聚合返回（hidden sret）

- 若 `f` 返回 `struct`/`array`，源级签名之后追加一个隐藏 raw 指针参数
  `sret : (ptr result-type)`；
- 调用者在自己的 frame 中分配 result 临时槽，把地址写入 `kind = sret` 的参数槽；
- 被调把结果按字节复制到 `sret` 指向的位置；
- 标量/`val` 返回值仍放在 `rv`，聚合返回不经过 `rv`；
- 尾调用把当前函数的 sret 指针继续转发给目标函数；
- 这是纯 Scheme/rt 的返回区约定，不是 C ABI 的寄存器/内存分类。
- **当前状态**：前端/后端尚未实现聚合参数复制与 hidden sret（lower/emit 对
  聚合调用/返回返回 diagnostic）；本节的调用序列是 ABI 契约。

### 5.3 返回

所有 rt 函数返回固定四条：

```text
r = mem[sfp + 0]
p = mem[sfp + 16]
sfp = seg + p
jr  r
```

- 单值 raw 标量或 `val` 在 `rv`；
- 聚合返回先复制到 sret，再执行四条返回；
- `p = 0` 表示回到本段最老帧，交给 underflow entry；
- caller 不恢复 `sfp`，不保存/恢复任何 callee-save scratch；
- `rv` 的解释由 callee 返回类型决定：raw 返回值按机器宽度截断/扩展，`val`
  按 tagged word 原样返回。

### 5.4 尾调用

```text
; 目标 layout/frame-size/entry 编译期已知
; 快路径条件：没有非平凡参数槽重叠
; 栈检查：sfp + rsize <= slim
mem[sfp + 8] = layout-placeholder（当前写 0；正式 layout 待发射）
mem[sfp + 0] / mem[sfp + 16] 不变    ; 返回地址/父帧偏移属于 caller
参数槽 ← 从实参复制到当前帧的目标参数槽
jmp target-entry                     ; sfp 不变
```

- 参数槽偏移恒 ≥ 24，因此不会覆盖帧头；
- 当前实现检查源/目标参数槽是否非平凡重叠（同位置同宽允许）；若有重叠，
  fallback 为普通 `call` + `return`（语义仍是尾调用但使用新帧）；
- 栈检查失败时分配新段：复制当前 `SFP[0]`/`SFP[2]` 到新段 underflow 记录，
  建立新段第一帧后跳目标；
- 返回聚合时把当前函数的 sret 指针转发给目标（聚合 sret 落地时启用）；
- 尾调用栈空间 O(1)；详见 `rt-spill-plan.md §3.1` 与 `core/emit.rkt`。

### 5.5 与 scheme 调用的边界

- rt 正常由 rt 调用；`scheme → rt` 的原语/运行时库调用可以是普通调用（同一
  帧/返回 ABI），但是否允许直接跨界由 profile/module 规则决定
  （`scheme-abi.md` 中的 `scheme → rt` 通过原语/运行时库包装）；
- 如果 rt 函数将来被包装成 scheme closure：
  - closure 的 `code-desc` 指向 rt 函数入口；
  - scheme 侧会做 closure 检查和 arity 检查；
  - rt 函数只能接收该包装约定的 `val`/raw 参数签名，不能把任意 scheme
    动态值直接当作 raw 标量；
- `rt` 的 `ecall` 寄存器（`a0-a7`）只属于 syscall asm 封装，不属于 rt ABI。

---

## 6. 栈段、溢出与 underflow

完全复用 `scheme-abi.md §5`：

- segment 是 `flags.immobile` 的 GC 对象，64 字节段头：
  - `link`（GC 字段，父段指针）
  - `owner`（冻结时 = continuation，GC 字段）
  - `limit` / `used` / `flags`
  - `ur.ret-addr` / `ur.parent-sfp` / `reserved`
  - `seg + 64` 是第一个帧；
- `rt.stack.overflow` 是普通 rt 函数，使用同一 ABI；它分配新段、写
  underflow 记录、建立新段第一个帧并跳转目标；
- 返回经过 `underflow_entry` 时用段头恢复父段的 `seg/slim/sfp` 并跳回；
- `rt` 与 `scheme` 共用同一分段栈；不存在独立 rt 机器栈；
- 运行时库实现的分配器/GC 也在同一段栈上运行；GC 入口读取固定寄存器
  `seg/sfp`，自身使用 raw-only 帧，不把 scheme heap 指针放在 raw 槽。

---

## 7. GC 接缝

### 7.1 rt 编译器不生成什么

- 不生成语言级 `alloc`/`box`/`closure`；
- 不插入 safepoint 标记；
- 不生成 `trap`/异常/continuation/prompt；
- 不做 GC root map 的 per-instruction 分析；
- 不实现分配器或标记/复制算法。

### 7.2 rt 编译器必须生成什么

为了让运行时库自己实现的 GC 能工作，rt 帧仍需：

1. `SFP[1]` 指向 `layout`；
2. `layout` 正确区分 `ptr/raw/value` 区；
3. `val` 和内部 `ptr` 槽不参与寄存器分配，始终在帧槽；
4. 调 runtime 前所有 live `val` 已在自己的槽中（rt 源语言中 `val` 天然 slot）；
5. prologue 初始化 `value`/`ptr` 区为 `undefined`/安全值（或证明全定值）；
6. `value` 区槽由 GC 按 tag 扫描：只有 tag `000` 是堆指针；`raw` 区完全跳过。

### 7.3 GC 入口与 rt 帧

```text
runtime GC 入口（rt 函数或 asm 入口）
  - 与 scheme 共用 ABI
  - 读取固定寄存器 seg/sfp
  - 扫描 scheme/rt 段链上的所有帧：
      layout(SFP[1]) -> ptr/raw/value
  - 扫描 scheme globals / constants / prompt / continuation / root table
  - 使用 Cheney to-space scan/alloc，不分配 scheme heap
  - 完成后更新根槽、ap/lim
```

- GC 运行在 rt 帧上时，GC 自身的帧/局部只使用 raw 槽；
- rt 运行时中如果要把 scheme heap 指针跨调用保存，必须放进：
  - 类型为 `val` 的帧槽，或
  - 显式 root table / `ptr` 槽；
- 不得把 managed scheme heap 指针放进 `addr`/`(ptr τ)` raw 槽后期待 GC 追踪；
- 不得使用 C `setjmp/longjmp/cchain`；控制流始终在分段栈上。

### 7.4 无分配区与借用

- `val` 与 raw 内存的互看通过显式 `unsafe-borrow`/`object-as-layout`，只在
  无分配区（不调用可能触发 GC 的路径）内有效；
- 无分配区期间不发生 moving GC，因此借用 raw 地址稳定；
- 离开无分配区前不得保留 raw 借用指针；后续需要时重新从 `val` 借用或复制到
  `val`/root table。

---

## 8. 与 scheme ABI 的差异汇总

| 维度 | scheme | rt |
|---|---|---|
| 调用目标 | closure -> `code-desc`；动态读取 entry/layout/arity | `define-fun`/`lambda-ptr` 编译期确定；直接 label |
| 运行时检查 | closure 类型检查 + arity 检查 | 无（静态类型已保证） |
| 参数值 | v1 都是 tagged `value` word | 类型化：raw 标量/`addr`/`(ptr τ)`/聚合/`val` |
| 参数传递 | 全栈参数槽 | 全栈参数槽（raw/value 分区，按宽度/字节复制） |
| 返回 | 单值 `rv`；以后多值扩展 | 单值 raw/`val` 在 `rv`；聚合走 hidden sret |
| 聚合 | v1 堆对象；未装箱聚合以后设计 | `struct`/`array` 值聚合，raw 槽按字节复制，hidden sret |
| 槽分类 | `value`/`ptr`/`raw` | raw 标量/`addr`/`(ptr τ)`/聚合；`val`->value；内部可选 `ptr` |
| 寄存器分配 | 活值可寄存器；safepoint 必须在 frame home | raw 标量可寄存器；`val`/`ptr`/聚合固定帧槽 |
| safepoint | 编译器在 `#%app`/分配/`resume` 插入 | 编译器不插入；运行时库在需要时进入 GC |
| GC | 由 runtime 实现，按 scheme 帧扫描 | 同一 runtime GC；rt 帧同样按 layout 扫描 |
| closure/box/continuation/prompt | 有（scheme 语言能力） | 无语言级支持 |
| 分段栈/溢出/underflow | 有 | 完全相同协议，共用实现 |
| C 栈/FFI | 不属于 ABI | 不属于 ABI |

---

## 9. 不变量

| ID | 不变量 |
|---|---|
| RTA1 | rt 与 scheme 共用同一帧头、固定角色寄存器、返回序列、分段栈和 underflow 协议 |
| RTA2 | rt ABI 不包含 C 参数/返回/callee-save/C 栈/FFI 规则；`sp`/`ra` 不是 ABI 角色 |
| RTA3 | rt 直接调用/lambda-ptr 调用的目标、layout、frame-size 在编译期确定；无 closure/arity 运行期检查 |
| RTA4 | rt 参数只经 callee 帧参数槽传递；无参数寄存器上限/溢出区 |
| RTA5 | rt 聚合参数按字节复制到 raw 参数槽；聚合返回使用 hidden sret 指针，追加在源级 formals 之后 |
| RTA6 | `(ptr τ)`/`addr`/标量/`struct`/`array`/`lambda-ptr` 是 raw 槽；`val` 是 value 槽；`ptr` 槽只用于 managed scheme heap 指针 |
| RTA7 | `val`/`ptr`/聚合槽不参与寄存器分配，始终在帧槽；raw 标量可寄存器分配 |
| RTA8 | rt 帧必须有 `layout`；`value`/`ptr` 区在 prologue 安全初始化（或证明全定值） |
| RTA9 | rt 编译器不插入 safepoint/GC/trap；运行时库进入 GC 时按 layout 扫描同一分段栈上的 scheme/rt 帧 |
| RTA10 | rt 运行时不得把 managed scheme heap 指针保存在 raw 槽并期待 GC 追踪；需要保存时用 `val`/`ptr`/root table |
| RTA11 | 尾调用原地重建目标帧，转发 sret，参数槽不覆盖帧头；栈空间 O(1) |
| RTA12 | 任何 C/FFI 支持只能通过独立 adapter；不改变上述 rt/scheme 帧与返回协议 |
| RTA13 | 默认 rt ABI 无 callee-saved scratch；跨调用 live 的 raw 标量由 caller 按 liveness spill 到 raw 槽；`val`/`ptr`/聚合固定帧槽 |

---

## 10. 实现位置与状态

| 阶段 | 内容 | 当前状态 |
|---|---|---|
| RA1 | rt ABI 类型/槽分类与 frame layout 契约 | 已实现：`core/types.rkt`、`core/frame.rkt`、`frame-layout->layout` |
| RA2 | 固定寄存器/返回序列/调用展开到 emit | 已实现：`core/registers.rkt`、`core/emit.rkt`；`layout` 尚未发射、`SFP[1]` 写 0 占位 |
| RA3 | 聚合参数复制 + hidden sret + tailcall 转发 | tailcall 已实现（原地重建 + overlap fallback）；聚合 sret 尚未实现 |
| RA4 | 分段栈 overflow/underflow helper | 已实现 emit 展开与 boot 初始段/堆；200 层递归 QEMU 测试通过；尚无独立 `rt.stack.overflow` 函数 |
| RA5 | `val`/`ptr` 槽 layout 扫描 + prologue 初始化 | layout 投影已实现；镜像 layout 与 prologue value/ptr 初始化尚未实现 |
| RA6 | rt 运行时库：分配器/GC/段管理按本 ABI 实现 | 尚未实现 |
| RA7 | 与 scheme 边界/原语包装 | 尚未实现（scheme consumer 仍为设计稿） |

当前代码与本文的落地差异（待后续阶段补齐）：

- 镜像层尚未发射 `layout`/`code-desc`，`SFP[1]` 写 0；
- 聚合参数/返回/hidden sret 尚未 lower/emit；
- prologue 尚无 value/ptr 区初始化；
- 运行时 GC/分配器/段管理 helper 未实现；当前栈溢出由 emit 内联序列 + boot
  固定段/堆 smoke 承担；
- FPR/floating/vector 寄存器类不在当前 ABI/实现范围内。
