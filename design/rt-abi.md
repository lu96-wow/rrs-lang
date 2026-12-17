# rt ABI：去掉 GC/闭包/高阶控制流后的静态机器层调用约定

> 状态：RA1/RA2 已按“rt 无 GC”收敛：frame layout 只保留统一 raw 槽区，
> `layout`/`code-desc`/value+ptr 扫描/prologue 初始化不属于 rt trunk。
> backend 已接入调用/返回、栈检查、分段栈 overflow/underflow、tailcall、
> inline asm。聚合参数/返回（hidden sret、按值字节复制）已 lower/emit；
> 聚合 tailcall 暂保守 fallback 普通 call+return（仍转发 sret）；完整 scheme↔rt
> 边界包装尚未实现。实现位置：`compiler/core/`。
>
> 与 `rt-overall.md` 的关系：`rt-overall.md` 描述 rt 编译器整体流水线；
> 本文定义 rt 后端的机器层 ABI。冲突时以本文为准，再回写 `rt-overall.md`。

---

## 0. 结论

rt 是类 C 的静态语言：由 scheme 去掉闭包、GC、高阶控制流得到。因此 rt 复用
纯栈/分段栈调用骨架，但不把 scheme 的 GC 帧扫描契约带进 rt 帧。

rt ABI 保留：

- 固定角色寄存器：`sfp/seg/slim/seg-ap/seg-lim` + 单值返回 `rv`；
- 其余 GPR 都是 scratch，没有 callee-saved scratch；
- 24 字节帧头：
  - `SFP[0]` 返回地址；
  - `SFP[1]` no-scan/reserved 标记（rt 写 0）；
  - `SFP[2]` 父帧段内偏移；
- 帧内**单一 raw 槽区**：参数槽、局部槽、聚合槽、sret 槽、spill 槽都只是
  按自然对齐排列的 raw 存储；没有 `ptr/raw/value` GC 分区；
- caller 建帧、纯栈传参、跳转调用；
- callee 从 `SFP[0]/SFP[2]/seg` 返回，caller 不恢复 `sfp`；
- 尾调用原地重建目标帧（参数槽非平凡重叠时 fallback 普通 call+return）；
- 堆上分段栈、64B 段头、溢出分配新段、段底 underflow；
- `sp`/`ra` 不属于 ABI，不使用 C 栈。

rt 自己的差异：

- rt 没有 GC、closure、apply/case-lambda/continuation/prompt/trap；
- rt 没有 closure/arity 运行期检查：直接调用目标编译期确定；`lambda-ptr-call`
  通过运行期 call-descriptor 读取 entry/frame-size/param offsets 完成同签名
  函数的间接调用；
- rt 类型包括 `(ptr τ)`、`addr`、`b8..s64`、`bool`、`lambda-ptr`、`struct`、
  `array`、`val` 等；`val` 只是 8 字节 opaque word，不是 GC 追踪根；
- `struct`/`array` 是值聚合，按字节复制/清零，不参与寄存器分配；
- rt 编译器不插入 `alloc`/safepoint/GC/trap，也不生成 per-frame `layout`；
- `layout`/`code-desc`/GC root 扫描属于可选的 scheme↔rt 边界适配层，不是
  rt ABI 的主干要求。

---

## 1. 非目标

v1 rt ABI 不做：

- C ABI / FFI 兼容：没有 C 参数寄存器、C callee-save、C 栈帧、C struct 分类；
- C 机器栈：不使用 `sp`/`ra` 做 rt 调用返回；
- closure、`apply`、`case-lambda`、continuation、prompt、`trap` 语言形式；
- 动态目标读取和运行时 arity 检查；
- 语言级 GC/safepoint 插入；
- per-frame GC `layout` 扫描；
- 浮点/向量寄存器类（若将来加，作为 raw 值处理）。

---

## 2. 寄存器

### 2.1 固定角色

| 物理寄存器 | 名 | 含义 |
|---|---|---|
| `x22` | `ctx` | 当前 per-process context 指针（共享固定角色；rt 不解释其内容） |
| `x27` | `sfp` | 当前帧基址 |
| `x26` | `seg-ap` | 分段栈 arena 分配指针（运行时提供的栈段 bump 接口） |
| `x25` | `seg-lim` | 分段栈 arena 上限 |
| `x24` | `slim` | 当前段上限 |
| `x23` | `seg` | 当前段基址 |
| `x10` | `rv` | 单值返回寄存器（raw 标量/`val`，由调用签名决定解释） |
| `x0` | zero | 零寄存器 |

- `rv` 是调用/返回边界的单值返回位置，其他位置 `x10` 仍作为普通候选分配
  寄存器使用（`core/registers.rkt` 的 16 个 candidates 包含 `x10`）。
- `x25/x26` 只承担分段栈 arena 的运行时分配接口，不是语言 GC 分配器；rt
  编译器本身不管理堆分配。
- 其余 GPR 全部 caller-clobbered scratch；没有 callee-saved scratch。
- `sp`/`ra` 不是 ABI 角色。
- 候选寄存器：`x8 x9 x10 x11..x21 x28`（15 个；`x22` 固定为 `ctx`）；spill scratch：`x5 x6 x7`；
  emitter scratch：`x29 x30 x31`。
- inline asm 的 `fixed-reg` 可预着色任意可写 GPR `x1..x31`，包括 `x23..x27`
  这些 ABI 固定角色寄存器（供 runtime helper 读写 `seg/slim/seg-ap/seg-lim/sfp`）；
  `x0` 只能作为常量零读，不能钉为 fixed-reg。修改固定角色即修改 ABI 状态，由 runtime
  使用者保证语义；别名（如 `s7..s11`）在 lower 时规范化为 `xN`。

### 2.2 rt 源语言寄存器约束

- raw 标量、`addr`、`(ptr τ)`、`lambda-ptr`、`val` 可参与寄存器分配；
- 聚合（`struct`/`array`/`vector`）和取地址槽走帧槽，不参与寄存器分配；
- asm 块通过 `fixed-reg` 接触任意 GPR 时，必须遵守本 ABI；
- `x1(ra)/x2(sp)` 可作为普通物理寄存器使用，但这不把 `ra/sp` 变成调用 ABI；
- `x0` 不可作为 `fixed-reg`。

### 2.3 caller-saved / callee-saved

rt 默认 ABI 没有 callee-saved scratch：

- 跨调用仍 live 的寄存器值由 caller 按 liveness spill 到 raw 帧槽；
- 聚合/取地址槽始终帧槽；
- 固定角色 `sfp/seg/slim/seg-ap/seg-lim` 由 ABI 全局维护，不是 callee-saved
  scratch；
- `rv` 是返回寄存器，调用后立即读取，不跨调用保存。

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
    | (lambda-ptr (τ ...) τ)
    | (struct <label-chain>)
    | (array τ n)
    | (vector τ n)
```

- `b*`/`s*`：机器整数；
- `addr`、`(ptr τ)`：8 字节 raw 指针/地址；
- `char`：4 字节 raw Unicode scalar；`string`/`bytes`：8 字节 raw handle；
- `(lambda-ptr (τ ...) τ)`：8 字节 call-descriptor 指针；类型携带静态签名，
  同签名函数类型相等；
- `struct`/`array`/`vector`：值聚合，raw 存储；
- `val`：8 字节 opaque word；rt 不解释它、不追踪它，也不因 GC 把它固定在槽里。

注意：backend 的最小类型视图（`core/types.rkt`）认
`bnum/ptr/lambda-ptr/struct/array` + `bool/addr/val/void/never`；rt 前端在 lower
时把 `char` 投影为 `b32`、`string`/`bytes` 投影为 `(ptr b8)`、`vector` 投影为
等长 `array`。

### 3.2 槽分类

所有 rt 帧槽都是 raw 存储：

| rt 类型 | 槽/寄存器 |
|---|---|
| `b8`–`s64`、`bool`、`addr`、`(ptr τ)`、`lambda-ptr`、`char`/`string`/`bytes`、`val` | 可寄存器分配；跨调用 spill 到 raw 槽 |
| `struct`、`array`、`vector` | 不参与寄存器分配；帧槽按字节复制/清零 |
| 取地址局部 | 帧槽，不参与寄存器分配 |

不存在 `ptr` 槽类或 `value` 槽区的 ABI 语义。

### 3.3 `val` 限制

`val` 是 opaque word：

- 可以赋值/传参/返回、`value-tag`、无分配区内的借用；
- 禁止对 `val` 做算术、比较、字段访问/数组下标；
- `val` 不得作为 `struct` 字段或 `array` 元素；
- 需要 raw 观察外部对象时，只能在显式无分配边界内 `unsafe-borrow` +
  `object-as-layout`，不得把 `val` 混进 raw 聚合。

若未来 rt 作为 scheme runtime 被调用，跨越可能存在 scheme GC 的边界时，
由边界层使用显式 root table/handle 管理 scheme 对象；不能把 scheme heap
指针当作 rt `val`/raw 值长期保存并期待 GC 扫描 rt 帧。

### 3.4 槽落位规则

```text
可寄存器分配的 raw 标量/addr/(ptr τ)/lambda-ptr/val -> vreg；跨 call spill 到 raw 槽
struct/array/vector/取地址局部                       -> raw 槽，不参与寄存器分配
隐藏 sret 指针                                       -> raw 槽（一个 8 字节参数槽）
```

---

## 4. 帧布局

### 4.1 帧头

rt 保留 24 字节 3 字 raw 帧头，用于分段栈/返回/可选边界 walker。
（scheme 后续设计已改为 2 字帧头 + 代码侧 live-map，见 `scheme-abi.md`；
两个世界不混排帧，rt 的 3 字 raw 帧保持不变。）

```text
SFP[0]  返回地址（raw code）
SFP[1]  no-scan / reserved 标记（rt 写 0）
SFP[2]  父帧段内偏移（0 = 本段最老帧）
```

- `SFP[1] = 0` 表示 rt raw/no-scan 帧；它不是 `layout` 指针。
- rt 不发射 `layout`/`code-desc` 数据，也没有 prologue 的 value/ptr 区初始化。
- 若可选 scheme 边界 walker 需要区分 rt 帧，只需要识别该 no-scan 标记并跳过
  扫描；返回/父帧定位只依赖 `SFP[0]/SFP[2]/seg`。

### 4.2 帧槽布局

```text
高地址
┌───────────────────────────┐
│ raw 槽区                  │  参数/局部/聚合/sret/spill，全部 raw 存储
├───────────────────────────┤
│ SFP[2] 父帧段内偏移       │
│ SFP[1] no-scan 标记       │
│ SFP[0] 返回地址           │
└───────────────────────────┘ ← SFP
低地址
```

- 槽顺序确定性：
  1. 参数槽按签名顺序（隐藏 sret 指针槽若存在追加在源级参数之后）；
  2. 其余局部/聚合/取地址/spill 槽按 core function 的 slot 顺序；
- 每个槽按自然对齐排列；`frame-size` 为 `align` 的倍数，`align` 至少 8，
  按字段最大自然对齐（没有 C 栈的 16 字节强制要求）；
- 编译期 `frame-layout` 形状：

```scheme
(frame-layout
  (size n) (align n) (header 24)
  (params ((i offset kind width align) ...))   ; kind = raw | sret
  (slots ((slot-id offset) ...)))
```

`frame-layout` 只是编译器内部决定 offset/大小；没有运行时 `layout` 投影。

### 4.3 可选 scheme 边界元数据

`layout`/`code-desc` 如果将来需要给 scheme wrapper/调试工具使用，由独立的
boundary adapter 生成，不属于普通 rt 函数产物：

- scheme 可见入口由 wrapper 提供 closure/arity/签名描述；
- 只有边界 wrapper 帧参与 scheme GC 扫描；
- rt 帧保持 raw/no-scan；进入 rt 前 scheme 根由 root table/handle 固定。

---

## 5. 调用

### 5.1 直接调用（rt 主路径）

`f(arg ...)` 直接调用，目标由编译期确定。设目标函数
`f` 的源级有 `N` 个形参，返回类型决定是否有 `sret` 隐藏参数：

```text
1. 按源码顺序求值实参到调用者自己的槽/寄存器
2. 目标 frame-size / param-slot 编译期已知，无 closure/arity 检查
3. 栈检查：
     sfp + mysize + rsize <= slim
4. 建帧：
     new    = sfp + mysize
     new[0] = 返回地址（调用点 label）
     new[1] = 0（no-scan 标记）
     new[2] = sfp - seg
5. 写参数：
     - raw 标量：按目标 param 槽宽度写 1/2/4/8 字节
     - (ptr τ)/addr/lambda-ptr/val：8 字节写
     - 聚合：从调用者聚合临时槽按字节复制到目标 raw 参数槽
     - 返回聚合：把调用者提供的 sret 返回槽地址写到目标 sret 参数槽
6. sfp = new; jmp f.entry
```

约束：

- 第 3 步到第 6 步之间没有分配/GC/safepoint；实参必须先落到调用者槽里；
- 实参只经帧参数槽传递，没有参数寄存器数量上限/溢出区；
- 聚合传参按字节复制，被调修改独立副本，调用者实参不受影响。

### 5.1b 间接调用（`lambda-ptr-call`）

函数指针值是 **rt call-descriptor** 地址：

```text
align 8
+0              entry - descriptor 的代码地址偏移（8B，位置无关）
+8              frame-size（8B）
+16             abi param offset 0（8B）
+24             abi param offset 1（8B）
...             （源参数之后若有 hidden sret 则最后一个）
```

- descriptor 每个函数一个，由 `emit-module-data` 和数据段 label 生成；
  entry 存相对 descriptor 的偏移，运行时用 `la` 得到 descriptor 地址后相加，
  因此不依赖镜像加载基址。
- core 指令 `(call-ptr src dst target sig args... ret-label)` /
  `(tailcall-ptr src target sig args...)`：`target` 运行期值指向 descriptor；
  `sig` 静态列出每个 ABI 参数的 `(raw width)` / `(agg size)`，最后可含 hidden
  sret 的 `(raw 8)`。
- 建帧前从 descriptor 读 frame-size 做栈检查；fast path 建帧、按 descriptor
  param offset 复制参数、写 `SFP`、读 entry 后间接 `jalr`。
- 栈溢出 slow path 用运行期 frame-size 计算
  `max(4096, align16(64 + callee-size))`，从 `seg-ap/seg-lim` 分配新段并写段头/
  underflow 记录。
- `tailcall-ptr` v1 退化为间接普通 call + 当前帧返回；语义是尾调用，但暂不保证
  O(1) 栈。后续可做动态重叠安全的原地重建。
- 不做 closure/arity/空指针检查；静态签名保证实参形状一致。

### 5.2 聚合返回（hidden sret）

- 若 `f` 返回 `struct`/`array`，源级签名之后追加一个隐藏 raw 指针参数
  `sret : (ptr result-type)`；
- 调用者在自己的 frame 中分配 result 临时槽，把地址写入 `kind = sret` 的参数槽；
- 被调把结果按字节复制到 `sret` 指向的位置；
- 标量/`val` 返回值仍放在 `rv`，聚合返回不经过 `rv`；
- 尾调用把当前函数的 sret 指针继续转发给目标函数；
- **当前状态**：已实现聚合参数按字节复制、hidden sret 参数/返回复制和
  aggregate tailcall 的 sret 转发（含聚合参数时保守 fallback 普通 call+return）。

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
- `rv` 的解释由 callee 返回类型决定。

### 5.4 尾调用

```text
; 目标 frame-size/entry 编译期已知
; 快路径条件：没有非平凡参数槽重叠
; 栈检查：sfp + rsize <= slim
mem[sfp + 8] = 0                   ; no-scan/reserved 标记
mem[sfp + 0] / mem[sfp + 16] 不变    ; 返回地址/父帧偏移属于 caller
参数槽 ← 从实参复制到当前帧的目标参数槽
jmp target-entry                     ; sfp 不变
```

- 参数槽偏移恒 ≥ 24，因此不会覆盖帧头；
- 当前实现检查源/目标参数槽是否非平凡重叠（同位置同宽允许）；若有重叠，或
  目标含聚合参数（源聚合地址与目标槽重叠无法静态证明），fallback 为普通
  `call` + `return`；
- 栈检查失败时分配新段：复制当前 `SFP[0]`/`SFP[2]` 到新段 underflow 记录，
  建立新段第一帧后跳目标；
- 返回聚合时把当前函数的 sret 指针作为隐藏参数转发给目标；
- 尾调用栈空间 O(1)。

### 5.5 与 scheme 的边界

- rt 正常由 rt 调用；`scheme → rt` 的原语/运行时库调用通过独立 adapter/包装；
- rt 函数内部完全按 rt 类型和帧运行，不依赖 scheme closure/arity/GC 扫描；
- 若 rt 函数将来被包装成 scheme closure：
  - closure 的 `code-desc` 指向 boundary wrapper/rt 入口；
  - scheme 侧会做 closure 检查和 arity 检查；
  - rt 函数只接收该包装约定的 raw/`val` 签名，不能把任意 scheme 动态值
    直接当作 raw 标量；
- scheme 对象跨边界需要保活时通过显式 root table/handle，不通过扫描 rt 帧；
- `ecall` 寄存器（`a0-a7`）只属于 syscall asm 封装，不属于 rt ABI。

---

## 6. 栈段、溢出与 underflow

- 段头 64 字节；当前 emit 使用：
  - `seg+0` link（父段基址，0 = 栈底）；
  - `seg+16` limit（段大小，初始段 4096）；
  - `seg+32` flags（初始段 bottom 标记）；
  - `seg+40` underflow 返回地址；
  - `seg+48` underflow 父帧段内偏移；
  - `seg+64` 是第一个帧；
- 段头其余字段保留；没有 GC `owner`/段扫描语义；
- 栈溢出 slow path 从运行时提供的栈段 arena `(seg-ap, seg-lim)` bump 分配新段
  （`max(4096, align(64 + callee-size, 16))`）；这不是语言 GC 堆分配器；
- 新段第一帧 `SFP[0]=underflow_entry, SFP[1]=0, SFP[2]=0`；
- `emit-module` 输出共享 `underflow_entry` / `stack-fault`：
  - underflow 从段头恢复父段 `seg/slim/sfp` 并跳回 `ur.ret`；
  - `link = 0` 或 arena 失败跳 `stack-fault`；
- 运行时库的段管理实现可替换该 arena 接口；rt 编译器 trunk 不实现 GC/通用
  堆分配器。

---

## 7. 与 scheme GC 的接缝

### 7.1 rt 编译器不生成什么

- 不生成语言级 `alloc`/`box`/`closure`；
- 不插入 safepoint 标记；
- 不生成 `trap`/异常/continuation/prompt；
- 不做 GC root map 的 per-instruction 分析；
- 不生成 per-function `layout`/`code-desc`，不初始化 value/ptr 区。

### 7.2 边界规则

1. rt 帧是 raw/no-scan 帧；scheme GC 不扫描 rt 帧槽；
2. rt 函数不在自身帧中保存“需要被 scheme GC 追踪”的 managed heap 指针；
3. 需要跨可能触发 scheme GC 的调用保活 scheme 对象时，使用显式 root table /
   handle / boundary wrapper；
4. moving GC 不会改写 rt 帧中的 raw 值/寄存器；需要稳定访问时由 boundary
   层在无分配区借用或在 GC 后重新取 handle；
5. 不要求 rt 编译器知道 scheme 的 tag/堆区间/types-desc。

---

## 8. 与 scheme ABI 的差异汇总

| 维度 | scheme | rt |
|---|---|---|
| 调用目标 | closure -> `code-desc`；动态读取 entry/layout/arity | 直接调用编译期 label；`lambda-ptr-call` 读 rt call-descriptor（无 arity/GC 信息） |
| 运行时检查 | closure 类型检查 + arity 检查 | 无（静态类型已保证） |
| 参数值 | v1 都是 tagged `value` word | 类型化 raw/`val`/聚合 |
| 参数传递 | 全栈参数槽 | 全栈参数槽（按宽度/字节复制） |
| 返回 | 单值 `rv` | 单值 raw/`val` 在 `rv`；聚合走 hidden sret |
| 帧槽 | `value`/`ptr`/`raw` 分区 + `layout` | 统一 raw 槽区；无 `layout` |
| `val` | tagged Scheme 值，GC 扫描 | opaque 8 字节 word，可寄存器分配 |
| 寄存器分配 | 活值可寄存器；safepoint 必须在 frame home | raw 标量/`val` 可寄存器；聚合/取地址固定帧槽 |
| safepoint | 编译器插入 | 编译器不插入；边界层显式 root |
| GC | runtime 按 scheme frame layout 扫描 | rt 帧 no-scan；GC 不扫描 rt 帧 |
| 分段栈/溢出/underflow | 有 | 共享骨架；段 arena 由运行时提供 |
| 帧头 | 2 字：`SFP[0]` 返回地址、`SFP[1]` 父帧偏移；代码侧 live-map/frame-layout | 3 字：`SFP[0]` 返回地址、`SFP[1]` no-scan/reserved、`SFP[2]` 父帧偏移 |

---

## 9. 不变量

| ID | 不变量 |
|---|---|
| RTA1 | rt 与 scheme 共用帧头骨架、固定角色寄存器、返回序列、分段栈和 underflow 协议 |
| RTA2 | rt ABI 不包含 C 参数/返回/callee-save/C 栈/FFI 规则；`sp`/`ra` 不是 ABI 角色 |
| RTA3 | rt 直接调用目标/frame-size/param slots 编译期确定；`lambda-ptr-call` 在运行期从 call-descriptor 读取 entry/frame-size/param offsets，仍无 closure/arity 检查 |
| RTA4 | rt 参数只经 callee 帧参数槽传递；无参数寄存器上限/溢出区 |
| RTA5 | rt 聚合参数按字节复制到 raw 参数槽；聚合返回使用 hidden sret 指针，追加在源级 formals 之后 |
| RTA6 | rt 所有帧槽都是 raw 存储；`(ptr τ)`/`addr`/聚合/`val` 都不是 GC 扫描分类 |
| RTA7 | raw 标量/`addr`/`(ptr τ)`/`lambda-ptr`/`val` 可寄存器分配；聚合/取地址槽固定帧槽 |
| RTA8 | 帧头固定 24B：`SFP[0]` 返回地址、`SFP[1]` no-scan/reserved（rt 写 0）、`SFP[2]` 父帧段内偏移；rt 不生成 `layout`/prologue GC 初始化 |
| RTA9 | rt 编译器不插入 safepoint/GC/trap；rt 帧不含 GC roots，scheme GC 不扫描 rt 帧 |
| RTA10 | scheme↔rt 边界用显式 root table/handle/adapter 保活 scheme 对象；rt 不把 managed scheme 指针放进 raw 槽期待 GC 追踪 |
| RTA11 | 尾调用原地重建目标帧，转发 sret，参数槽不覆盖帧头；栈空间 O(1) |
| RTA12 | 任何 C/FFI 支持只能通过独立 adapter；不改变上述 rt/scheme 帧与返回协议 |
| RTA13 | 默认 rt ABI 无 callee-saved scratch；跨调用 live 的 raw 标量/`val` 由 caller 按 liveness spill 到 raw 槽 |
| RTA14 | `layout`/`code-desc` 不是 rt 函数 trunk 产物；需要时由可选 boundary adapter 生成 |

---

## 10. 实现位置与状态

| 阶段 | 内容 | 当前状态 |
|---|---|---|
| RA1 | rt ABI 类型/槽分类与 frame layout | 已实现：`core/types.rkt`、`core/frame.rkt`（统一 raw 槽区，无 GC region） |
| RA2 | 固定寄存器/返回序列/调用展开到 emit | 已实现：`core/registers.rkt`、`core/emit.rkt`；`SFP[1]` 写 0 作为 no-scan 标记 |
| RA3 | 聚合参数复制 + hidden sret + tailcall 转发 | 已实现聚合参数按字节复制、hidden sret 返回；聚合 tailcall 转发 sret，聚合参数/重叠时 fallback call+return |
| RA4 | 分段栈 overflow/underflow helper | 已实现 emit 展开与 boot 初始段/arena；200 层递归 QEMU 测试通过；arena 由 `seg-ap/seg-lim` 提供 |
| RA5 | GC layout / prologue value-ptr 初始化 | 已按设计从 rt trunk 移除；rt 帧统一 raw + no-scan 标记 |
| RA6 | rt 运行时库/栈段 arena 服务 | 最小 boot/arena smoke 已实现；完整运行时库待实现 |
| RA7 | 与 scheme 边界/原语包装 | 尚未实现（scheme consumer 仍为设计稿） |

当前代码与本文的落地差异（待后续阶段补齐）：

- 聚合全局初始化/聚合常量 data 发射尚未实现；
- 聚合 tailcall 原地快路径在目标含聚合参数时保守 fallback；
- FPR/floating/vector 寄存器类不在当前 ABI/实现范围内；
- scheme↔rt boundary adapter/root table 尚未实现；
- 完整运行时栈段分配服务（替代 boot smoke 的固定 arena）尚未实现。
