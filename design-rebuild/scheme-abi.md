# scheme ABI：纯 Scheme 调用约定、帧与栈

> 状态：设计稿，尚未实现。目标位置是 `compiler-rebuild/` 的 scheme consumer。
> 本文只定义 **纯 Scheme ABI**：不继承 C ABI、FFI ABI、C 栈或 C callee-save 约定。
> rt 与 scheme 共用同一套帧/调用/段协议；scheme 额外拥有 closure、safepoint、
> GC、continuation 与 prompt。物理寄存器与展开序列以 `rt-abi.md` 为准，
> 在本 ABI 下仍然成立，只是语义上不再借用 C ABI 的名字。

---

## 0. 结论

纯 Scheme ABI 的形态：

```text
寄存器：
  s11 sfp   当前帧基址
  s10 ap    分配指针
  s9  lim   分配上限
  s8  slim  当前段上限
  s7  seg   当前段基址
  x10 rv    单值返回寄存器（Scheme 自己的返回寄存器，不是 C a0/Cretval）
  其余 GPR/FPR 全部 scratch；没有 callee-saved scratch
  sp/ra 不属于 Scheme ABI

帧：
  SFP[0] 返回地址
  SFP[1] layout 指针
  SFP[2] 父帧段内偏移
  ptr / raw / value 三区

调用：
  caller 求值实参到自己的槽
  caller 读目标描述符、arity 检查、栈检查
  caller 在 new = sfp + self-frame-size 建帧
  实参按 callee layout 写入参数槽（纯栈传参）
  sfp = new; jmp entry

返回：
  r = SFP[0]
  p = SFP[2]
  sfp = seg + p
  jr r
  单值结果在 rv

栈：
  堆上分段栈；溢出分配新段；段底 underflow；
  延续复制整段，零重定位。

GC：
  safepoint 上活值全部在帧槽；寄存器不是 GC root；
  frame 级静态 layout 描述 ptr/raw/value 区；
  不扫描任何机器栈。
```

核心原则：

1. **没有 C ABI。** 不定义 C 参数寄存器、C 浮点参数寄存器、C 返回寄存器、
   C callee-save 规则、C 栈帧布局、C 结构体/varargs 分类。
2. **没有 C 栈。** Scheme 调用/返回不使用 `sp`、`ra`、`jal`、`ret`，只用
   Scheme 分段栈、`sfp` 和跳转。
3. **调用者建帧，被调用者按帧头返回。** caller 负责栈检查和推进 `sfp`；callee
   通过 `SFP[2]` 恢复 caller 的段内位置。
4. **实参只走帧槽。** 没有参数寄存器个数上限，也没有溢出区。
5. **活值只在帧槽进入 safepoint。** 没有 callee-saved scratch，也没有跨调用
   由被调保存的寄存器。
6. **需要 C/FFI 时单独做 adapter。** C 兼容层不反向污染 Scheme ABI。

---

## 1. 与 Chez 的取舍

### 1.1 保留的纯 Scheme 部分

- `%sfp` 作为 Scheme frame pointer，`SFP[0]` 放返回地址。
- Scheme 调用/返回用 jump，而不是机器 `call/ret`。
- caller 建帧、栈传参、帧内槽表达局部变量。
- 堆上分段栈，溢出时分配新段，返回经过 underflow。
- continuation 由冻结的栈段链表示，复制整段零重定位。
- safepoint 上活值全部落在帧槽，寄存器不承载 GC root。

### 1.2 去掉 C 语义并保留功能项

这里“删除”指**从 ABI 中删除 C 兼容语义**，不是永久禁止相应功能。
每个被去掉的 Chez 寄存器及其原功能都在 §2.3 登记为**保留设计项**；
当前不强占寄存器，未来可以根据纯 Scheme 需求自由设计。

| Chez 中的设计 | 处理 |
|---|---|
| `%Carg1..%Carg8`、`%Cfparg1..%Cfparg8`、`%Cretval`、`%Cfpretval` | 去掉 C 参数/返回语义；功能项保留，见 §2.3 |
| C ABI 的 `a0–a7` / `fa0–fa7` 参数约定 | 去掉 C 语义；物理寄存器作为普通 scratch |
| C callee-save 标记与保存恢复 | 从 Scheme ABI 删除；没有 callee-saved scratch |
| C 栈 `sp`、`ra`、16 字节 C 帧、helper 保存 `ra` | 从 Scheme ABI 删除；`sp`/`ra` 功能项保留给平台/FFI adapter |
| `asm-foreign-call` / `asm-foreign-callable` | 不进 Scheme ABI；若将来需要，放独立 adapter |
| 结构体 eightbyte/寄存器分类、varargs C 规则、by-reference 规则 | 从 Scheme ABI 删除 |
| `S_call_help` / `S_return` / `setjmp` / `longjmp` / `cchain` | 不属于纯 Scheme ABI；其“跨边界控制”功能保留待设计 |
| FFI callable 的 C 栈布局 | 从 Scheme ABI 删除 |
| `%ac0` 作为 C 内核调用计数 | 当前不固定；argc/多值计数功能保留，见 §2.3 |
| `%ret` 寄存器 | 当前不固定；返回地址固定在 `SFP[0]`，叶子函数返回地址优化作为保留功能 |

说明：`SFP[1]` 的 `layout` 指针和 `SFP[2]` 的段内父帧偏移是纯 Scheme 选择；
Chez 的 per-return-point `rp-header`/live mask 不搬进来。v1 使用 frame 级静态
layout，代价是死槽保守保活；以后需要精确回收时再增加 per-safepoint live map，
不改变调用/帧 ABI。

### 1.3 冻结的基础 ABI 与帧

基础 ABI 和帧布局采用前述 **Chez 去掉 C/FFI 兼容后的纯 Scheme 形态**，v1 冻结为：

- 固定角色：`sfp/seg/slim/ap/lim` + 单值返回 `rv`；其余 scratch，无 callee-save；
- 帧头固定 3 字：`SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧段内偏移；
- 帧内 `ptr/raw/value` 三区，frame 级静态 `layout`；
- caller 建帧、纯栈传参、`sfp = new; jmp entry`；
- callee 通过 `SFP[2]` 恢复 `sfp`，返回序列固定为 `SFP[0]/SFP[2]/seg/jr`；
- 堆上分段栈、溢出建新段、段底 underflow、continuation 纯字节复制零重定位；
- safepoint 上活值全在帧槽、寄存器不是 GC root。

保留设计项（§2.3）的变化不得破坏以上基础帧与返回协议；新增寄存器角色或
寄存器化协议时，必须显式修订本 ABI 文档并同步寄存器分配候选表。

---

## 2. 寄存器

### 2.1 固定角色

| 物理寄存器 | 名 | 含义 |
|---|---|---|
| `x27` | `sfp` | 当前帧基址（绝对地址） |
| `x26` | `ap` | GC 分配指针 |
| `x25` | `lim` | 分配上限 |
| `x24` | `slim` | 当前段上限 |
| `x23` | `seg` | 当前段基址 |
| `x10` | `rv` | 单值 Scheme 返回寄存器 |
| `x0` | zero | 零寄存器 |

- `x10` 在物理上沿用 `rt-abi.md` 的单值返回位置；名字与语义由 Scheme ABI
  定义为 `rv`，不是 C 的 `Carg1/Cretval`。它只在返回边界承担约定，其他时候可以
  作为普通候选寄存器/scratch 使用。
- `rv` 不需要 callee-save：返回后调用者立即读取，之后可以覆盖。
- 没有其他固定角色寄存器。

### 2.2 scratch 与保留

- 其余 GPR/FPR 全部是 caller-clobbered scratch；被调可以任意破坏。
- **没有 callee-saved scratch**；跨调用活值由寄存器分配器放到帧槽。
- `sp`（`x2`）与 `ra`（`x1`）**不属于 Scheme ABI**。
  - v1 的 boot/后端可以继续不分配它们（与现有 rt 实现一致）；
  - 将来若平台中断入口或独立 FFI adapter 需要，由对应边界显式保存，不改变
    Scheme 调用约定。
- 后端内部可以保留短生命期 scratch（例如现有实现中的 `x5/x6/x7` spill scratch、
  `x29/x30/x31` emitter scratch）；这是实现细节，不是 Scheme ABI 的固定角色。
- Chez 中承担 `gc`、`trap`、`cp`、`argc`、`ret`、C 参数/返回、机器栈等功能的
  寄存器当前**不固定到角色**，但全部登记为 §2.3 的保留设计项；未来可以自由设计
  是否寄存器化、用哪个物理寄存器，以及对应的协议。

### 2.2.1 为什么没有 callee-saved scratch（性能取舍）

纯 Scheme ABI 没有 callee-saved 通用寄存器：

- **有 caller-saved 语义**：所有 scratch 寄存器都可被 callee 破坏；caller 只在调用点
  保存“跨调用还 live”的值；
- **没有 callee-saved scratch**：callee 不做保存/恢复寄存器的 prologue/epilogue；
- **固定角色寄存器不是普通 callee-saved scratch**：`sfp/seg/slim/ap/lim` 是由双方
  按 ABI 协议维护的全局角色，不分配给普通变量。

设计原因：

1. **safepoint/GC 要求活值在帧槽**：safepoint 上所有 `value`/`ptr` 活值必须在
   home slot，寄存器不是 GC root；即使有 callee-saved GC 指针也必须在 safepoint
   前 spill，收益被抵消。
2. **continuation 复制的是栈段**：capture/resume 要求纯字节复制、零重定位、
   不遍历帧；callee-saved 寄存器会引入独立的寄存器现场保存/恢复问题。
3. **callee 轻量**：没有 callee-save prologue/epilogue；尾调用直接原地重建帧；
   动态 closure 调用也不需要区分不同 callee 的保存集合。
4. **caller 知道精确 liveness**：调用点只保存真正跨调用 live 的值，不保存整个
   寄存器堆；`val`/`ptr`/聚合本来就在帧槽，固定角色和 `rv` 不需要跨调用保存。

成本模型：

```text
caller-save 成本
  = 每个调用点 live-across-call 的寄存器值数量 × (store + load) + 帧槽

callee-save 成本
  = 每个 callee 实际用到的 callee-saved 寄存器数量 × (prologue store + epilogue load)
  + 固定 callee-save 集合带来的寄存器压力
```

两者是权衡：

- 短函数/leaf、动态调用多、closure/continuation/GC 密集：caller-save 更自然；
- 单个值跨大量小而频繁的调用长期存活、且没有 safepoint 的场景：callee-save
  可能减少重复 spill/reload；
- 不改变 ABI 的缓解手段：精确调用点 liveness spill、内联 primitive/小函数、
  尾调用优化、直接调用的过程间 clobber 特化、帧槽布局优化、rt 中 raw 标量
  继续寄存器分配；
- 若将来测量证明某条无 GC 热路径确实需要 callee-saved，应作为**显式扩展 calling
  convention** 引入，而不是修改默认纯 Scheme ABI。

### 2.3 被去掉/隔离的寄存器功能：保留设计项

以下记录 Chez 中这些寄存器的原始用途，以及在本纯 Scheme ABI 下的当前状态。
“保留”表示：**现在不占用、不赋予固定 ABI 语义，但功能本身保留，未来可自由
设计**；若启用固定角色，需要更新本表、寄存器候选表和 Liveness/RA 约束。

| Chez 寄存器/角色 | 原功能 | 本 ABI 当前状态 | 未来可自由设计方向 |
|---|---|---|---|
| `%tc` (`x8/s0`) | Thread Context：线程/运行时全局状态根 | 不固定；当前可作为普通 scratch | 多线程/线程局部状态寄存器；或继续放模块全局/内存 |
| `%trap` (`x27/s11`) | 信号/GC/中断 trap 计数 | 不固定；当前可作为普通 scratch | 抢占式中断/轮询计数；协作式 safepoint 不需要时可继续不占用 |
| `%eap` | 分配区结束指针 | 由 `lim` (`s9`) 承担 | 若拆分分配区/多区域，可重新定义独立 end 寄存器 |
| `%esp` | Scheme 栈段上限 | 由 `slim` (`s8`) 承担 | 若支持多栈/嵌套段，可重新定义独立 stack limit |
| `%ac0` (`x19/s3`) | 参数个数/调用结果计数 | 不固定；v1 单值/固定 arity | `apply`/变参/多值返回的 `argc`、`nrv` 协议 |
| `%ac1` | 调用/运行时通信、结果辅助 | 不固定；当前可作为普通 scratch | 多值结果、内核/运行时调用通信 |
| `%cp` (`x22/s6`) | 即将调用的 closure/procedure | 不固定；调用目标在槽中读取 | 快速 closure 调用寄存器、调用点缓存 |
| `%xp` (`x20/s4`) | scratch/closure/continuation 通信 | 不固定；当前可作为普通 scratch | 调用/多值/continuation 协议的专用寄存器 |
| `%yp` | scratch/caller 帧基址通信 | 不固定；当前可作为普通 scratch | 多帧/continuation 恢复辅助 |
| `%ts` (`x5/t0`) | scratch、memmove/协议临时 | 后端 scratch；非 ABI 固定角色 | 可继续作 scratch，或给运行时协议专用 |
| `%td` (`x21/s5`) | scratch、返回地址/多值通信 | 不固定；当前可作为普通 scratch | 多值返回、continuation/resume 辅助 |
| `%ret` | 返回地址寄存器（叶子函数优化） | 不采用；返回地址固定在 `SFP[0]` | 叶子过程返回地址寄存器优化；不能改变 `SFP[0]` 基本链 |
| `%Carg1..%Carg8` (`x10–x17`) | C 整数参数/返回值 | 去掉 C 语义；物理寄存器为 scratch（`x10` 仅借作 `rv`） | 若做 FFI adapter，只在 adapter 边界使用；Scheme ABI 不恢复 C 语义 |
| `%Cfparg1..%Cfparg8` (`f10–f17`) | C 浮点参数/返回值 | 去掉 C 语义；FPR 作为普通 scratch/暂未使用 | 未来 unboxed float/向量 ABI 可自由规划 FPR 角色 |
| `%Cretval`/`%Cfpretval` | C 返回值别名 | 去掉别名；`rv` 是 Scheme 自己的单值返回 | 多返回值/浮点返回值协议可另行设计 |
| `%sp` (`x2`) | C 机器栈指针 | 不属于 Scheme ABI；v1 不分配 | 平台中断入口或独立 C/FFI adapter 使用 |
| `%ra` (`x1`) | C/helper 返回地址 | 不属于 Scheme ABI；v1 不分配 | 平台调用/中断/C adapter 使用；Scheme 内部仍用 `SFP[0]` |
| `%cond` (`x29/t4`) | 条件/进位/溢出结果 scratch | 后端 scratch；非 ABI 固定角色 | 可作为后端固定 scratch 或重新分配 |
| `%scratch0/%jump` (`x30/t5`) | 长跳转/长调用目标 scratch | 后端 scratch；非 ABI 固定角色 | emitter 约定可调整，不影响 ABI |
| `%scratch1` (`x31/t6`) | 地址计算/内存拷贝 scratch | 后端 scratch；非 ABI 固定角色 | 同上 |
| `%fpscratch` (`f7/ft7`) | 浮点 scratch | 当前 v1 scheme 不用浮点 | 未来浮点/向量后端 scratch |
| `%fp1..%fp6` (`f0–f5`) | Chez 可分配 FP 变量寄存器 | 当前无 Scheme 浮点 ABI；不固定 | 未来 unboxed float/向量分配池可参考 |
| `S_call_help`/`S_return`/`cchain` | C↔Scheme 跨界控制与 `setjmp/longjmp` | 不属于纯 Scheme ABI | 若未来有 FFI，做独立 adapter；其跨边界控制可独立设计 |
| `rp-header`/live mask | 返回点级 GC 元数据 | 当前用 frame 级静态 `layout` | 未来可加 per-safepoint live map；不改变基础帧头 |

说明：

- 这些功能项是**保留设计空间**，不是“以后必须照 Chez 补回来”。
- 当前不占用寄存器的项（`%tc`/`%trap`/`%cp`/`%ac0` 等）如果未来要寄存器化，
  直接从 scratch/未分配池中选一个物理寄存器并修订本 ABI 即可。
- `%sp`/`%ra`/C 参数寄存器只有在独立 C adapter 或平台入口内部才有 C 语义；
  不得反向成为 Scheme 调用的参数/返回/callee-save 规则。

---

## 3. 值、槽和帧

### 3.1 值模型

- Scheme 的 `value` 是一个 8 字节 tagged word。
- 帧槽按 GC 扫描方式分三类：
  - `value`：GC 按 tag 检查，只把合法堆指针当指针；
  - `ptr`：raw 指针，GC 无条件扫描；
  - `raw`：纯标量/不透明数据，永不扫描。
- Scheme 过程参数与返回值在 ABI 层都是 `value` word（v1）。
- v1 scheme 不按 C ABI 对聚合做寄存器分类；即使以后支持未装箱聚合，也只通过
  frame 参数槽/返回区按字节复制，不引入 C 的 eightbyte 规则。

### 3.2 帧头

每个帧固定 3 个字：

```text
SFP[0]  返回地址（raw code）
SFP[1]  layout 指针（raw, rodata）
SFP[2]  父帧段内偏移（0 = 本段最老帧）
```

固定头部占 24 字节，所有参数槽/局部槽偏移都包含这 24 字节。

### 3.3 帧布局

```text
高地址
┌───────────────────────────┐
│ value 区                  │  tag 检查扫描
├───────────────────────────┤
│ raw 区                    │  永不扫描
├───────────────────────────┤
│ ptr 区                    │  无条件扫描
├───────────────────────────┤
│ SFP[2] 父帧段内偏移       │  raw
│ SFP[1] layout 指针        │  raw, rodata
│ SFP[0] 返回地址           │  raw, code
└───────────────────────────┘ ← SFP
低地址
```

- 各区大小和基址由 `layout` 描述。
- 槽顺序是确定性的：先参数槽，再局部/临时槽，再 spill 槽；同区内按声明/首次
  定义序排列。
- `frame-size` 为 8 的倍数，并满足 `layout.align`。v1 Scheme 的 `layout.align`
  可以取 8；如果某些 raw 对象需要 16 字节对齐，由 `layout.align` 显式携带，
  不假设“C 栈必须 16 字节对齐”。
- prologue 把 `value` 区和 `ptr` 区填成 `undefined`/安全值，避免 GC 把垃圾字当
  堆指针；编译器证明全定值时可用 `all-value-init` 跳过。

### 3.4 `layout` 描述符（s-exp）

```scheme
(layout
  (size     <bytes>)           ; 总帧大小，含 24B 头
  (align    <bytes>)           ; 帧对齐
  (ptr      (base count))
  (raw      (base size count)) ; 与 rt-abi §4.3 共用形状；按字节大小 + word 数
  (val      (base count))
  (n-param  <n>)
  (params   ((param-index offset kind width align) ...))
  (flags    (has-box? all-value-init? ...)))
```

- 共享 descriptor 形状以 `rt-abi.md §4.3` 为准；v1 scheme 的 raw 区按 8 字节
  word 布局时 `size = 8 * count`，params 的 `kind` 在 scheme v1 中恒为 value。
- `params[i]` 给出第 i 个形参相对 `SFP` 的字节偏移，供 caller 写实参。
- `layout` 是帧级、静态、与指令点无关的；caller、GC、capture/resume 都只读它。
- `layout` 放在 `rodata`/只读数据中，immutable；GC 不修改它。

### 3.5 `code-desc`（s-exp）

```scheme
(code-desc
  (entry       <code-label>)
  (frame-size  <bytes>)
  (layout-ptr  <layout-label>)
  (n-param     <n>)
  (flags       (variadic? ...))
  (name        <debug-name>))
```

- `entry`：代码入口 label。
- `frame-size`：等于 `layout.size`。
- `layout-ptr`：该函数帧的 layout。
- `n-param`：v1 精确 arity。
- `flags`：v1 恒空/固定；变参以后再加。

### 3.6 closure

```scheme
closure := { header, desc-ptr, free... }
```

- `desc-ptr` 指向只读 `code-desc`。
- `free...` 是 flat closure 的自由变量槽；被捕获且被 `set!` 的变量存 box 指针。
- 动态调用前必须检查目标对象是 closure；否则 trap（非过程调用）。
- closure 布局是 Scheme 对象布局的一部分，不是 C ABI 布局。

---

## 4. 调用与返回

### 4.1 非尾调用（scheme 动态调用）

`(rator rand ...)`，`N` 个实参：

```text
1. 从左到右求值 rator 和 rand，结果放调用者自己的 temp 槽
2. 检查 rator 是 closure；否则 trap
   rdesc  = mem[rator + 8]              ; desc-ptr
   rentry = mem[rdesc + entry-off]
   rlay   = mem[rdesc + layout-off]
   rsize  = mem[rdesc + frame-size-off]
   rn     = mem[rdesc + n-param-off]
3. arity 检查：N == rn，否则 trap
4. 栈检查：sfp + mysize + rsize <= slim
5. 建帧：
   new    = sfp + mysize
   new[0] = 返回地址（调用点 label）
   new[1] = rlay
   new[2] = sfp - seg
   参数槽 ← 从调用者 temp 槽按 rlay.params[i] 复制
6. sfp = new; jmp rentry
```

约束：

- 第 4 步到第 6 步之间没有 safepoint、没有分配。
- 实参必须先落在调用者自己的槽里，最后一次复制到被调帧；否则 GC 会看到
  `sfp` 之上未登记的半成品帧。
- 没有参数寄存器、没有溢出区、没有参数个数上限。
- 所有参数按 `layout.params` 写入；v1 参数都是 `value` word。

### 4.2 直接调用（`rt` / 已知目标 / `lambda-ptr`）

目标、`rlay`、`rsize`、`rn` 在编译期已知，因此跳过第 2–3 步；建帧、参数复制、
返回序列与 §4.1 完全相同。scheme 的 `known` 直接调用走同一路径。

### 4.3 尾调用

```text
; 目标 rdesc/rlay/rentry/rn 已取得
; 栈检查：sfp + rsize <= slim
mem[sfp + 8]  = rlay            ; 覆盖本帧 layout
mem[sfp + 0]  不变              ; 返回地址属于 caller
mem[sfp + 16] 不变              ; 父帧偏移属于 caller
参数槽 ← 从 temp/已有槽按升序复制
jmp rentry                      ; sfp 不变
```

- 参数槽偏移恒 ≥ 24，因此不会覆盖 `[0]/[1]/[2]`。
- 源/目标参数槽可能重叠时按升序复制（等价 memmove）。
- 尾调用栈空间 O(1)。
- v1 scheme 若尚未实现尾调用优化，可以先 lower 成普通 call + ret；ABI 语义
  不变。

### 4.4 返回

```text
r   = mem[sfp + 0]
p   = mem[sfp + 16]
sfp = seg + p
jr  r
```

- 单值结果在 `rv`（`x10`）。
- 调用者在返回 label 后把 `rv` 写入自己的目标槽。
- 调用者不做任何 `sfp` 恢复；callee 已通过 `SFP[2]` 把 `sfp` 设回 caller 帧。
- `p == 0` 表示返回到本段最老帧，统一交给 `underflow_entry` 处理跨段返回。

### 4.5 返回值与多值

v1：

- 只支持单值返回，结果在 `rv`。
- `void` 调用不读 `rv`。

以后若要支持多值，纯 Scheme ABI 的扩展方式：

- 新增 `%nrv` 计数（由 Scheme ABI 定义，不用 C `a0/a1` 语义）；
- 返回值或写入 caller 提供的返回槽区域，或采用 Chez 式“前若干值在指定区域/槽，
  其余在帧槽”；
- 无论哪种，都不复用 C 参数寄存器分类。

### 4.6 聚合值

- v1 scheme 的所有参数/返回值都是 tagged word；闭包、pair、vector、record 等都是
  堆对象，按引用传递。
- 如果将来 scheme 支持未装箱聚合：
  - 参数按 `layout` 的槽复制，不参与寄存器分类；
  - 返回区由 caller 提供，callee 把结果复制到该区域；
  - 这仍是纯 Scheme 的返回区约定，不是 C 的 hidden sret 参数分类。
- `rt` 的聚合参数/返回继续用 `rt-abi.md` 的值聚合 + hidden sret 指针；它和
  Scheme 的调用序列兼容，因为 sret 只是一个普通参数槽里的指针。

---

## 5. 栈段、溢出与 underflow

### 5.1 段头（64 字节）

```text
seg+0   link          父段基址；0 = 栈底           （GC 字段）
seg+8   owner         冻结时 = continuation；否则 0 （GC 字段）
seg+16  limit         本段总字节数
seg+24  used          冻结时活跃字节数
seg+32  flags         bit0 bottom, bit1 frozen
seg+40  ur.ret-addr   underflow 记录：父段中的返回地址
seg+48  ur.parent-sfp underflow 记录：调用者帧段内偏移
seg+56  reserved
seg+64  第一个帧
```

- 段是 `type = segment`、`flags.immobile` 的 GC 对象：GC 不搬移，但按段类型扫描。
- 原因：分配新段可能触发 GC，而 overflow helper 此时持有旧段指针。
- 段链由 `seg` + `seg.link` 管理；`slim` 始终等于 `seg + limit`。

### 5.2 栈检查

非尾调用：

```text
sfp + mysize + rsize <= slim
```

尾调用：

```text
sfp + rsize <= slim
```

失败进入溢出路径。小帧可以在编译期配合 `stack-slop`/段尾保留区省略热路径检查，
但 ABI 的观测行为不变：任何调用都要保证目标帧放得下。

### 5.3 溢出

1. 分配新段 `S'`，大小 ≥ `64 + rsize`；分配可能触发 GC，此时调用者实参都在
   自己的帧槽里，满足 safepoint 要求；
2. 写 `S'` 头：
   - `link = seg`
   - `limit`
   - `flags = 0`
   - `ur.ret-addr` = 本次调用应写入的返回地址
   - `ur.parent-sfp = sfp - seg`
3. 建立新段第一个帧：
   - `new = S' + 64`
   - `new[0] = underflow_entry`
   - `new[1] = rlay`
   - `new[2] = 0`
   - 参数槽从调用者槽复制到 new 的参数槽
4. `seg = S'`、`slim = S' + limit`、`sfp = new`
5. `jmp rentry`

### 5.4 underflow

每段第一个帧满足 `SFP[2] = 0` 且 `SFP[0] = underflow_entry`。

返回到 `underflow_entry` 时：

```text
h    = seg
p    = mem[h + 48]     ; 调用者帧段内偏移
r    = mem[h + 40]     ; 返回地址
n    = mem[h + 0]      ; 父段基址
seg  = n
slim = n + mem[n + 16]
sfp  = n + p
jr   r
```

`n = 0` 表示到达栈底，进入退出/错误路径。

---

## 6. safepoint 与 GC

### 6.1 safepoint 位置

纯 Scheme 只在三处设置 safepoint：

1. `#%app` 实参求值完成、跳转前；
2. 分配点（`box` / `closure` / 新对象）；
3. `resume` 恢复点。

- 调用建帧的“栈检查 → 复制实参 → 推进 `sfp`”之间没有 safepoint、没有分配。
- `i-safepoint` 是 core IR 标记，不产生 native 字节；它约束寄存器分配结果：
  所有 `value`/`ptr` 活值在这里必须有帧槽 home，不能只存在寄存器里。
- 没有 callee-saved scratch，也没有需要 GC 扫描的机器栈。

### 6.2 帧扫描

GC 扫描 Scheme 段链：

```text
seg-chain
  → 每个 frame 的 SFP[1] layout
    → ptr 区：无条件扫描
    → value 区：tag 检查
    → raw 区：跳过
```

- 当前活跃段的扫描范围由 `sfp`/`used` 决定。
- 冻结段的扫描范围由 continuation 保存的栈段信息决定。
- 段头 `link`/`owner` 是 GC 字段。
- 不扫描机器 `sp` 栈，也不保留 C `cchain`。

### 6.3 roots

```text
scheme roots
  ├─ 当前段链 + 当前 sfp
  ├─ scheme globals
  ├─ scheme 常量 roots
  ├─ continuation 的 seg-chain
  ├─ prompt 链
  └─ 显式 root table
```

- 常量池中的 Scheme 对象不能直接存为“指向可移动堆的裸 rodata 指针”；
  使用初始化到 scheme heap 的常量图并登记 root，或使用 root table。
- GC 运行在 `rt` 代码上，只使用 raw 地址与 forwarding 表；返回 Scheme 时
  不保留 scheme 堆指针在 raw 位置。

### 6.4 精确性

- v1 使用 frame 级静态 `layout`，GC 会保守扫描 `value`/`ptr` 区中仍存活但已死的槽。
- 以后若要降低 retention，可增加 per-safepoint live map；这是 layout/GC 优化，
  不改变帧头 3 字、调用/返回序列或段协议。
- `ptr` 区若存在，必须在 safepoint 前初始化为安全值（通常 `undefined`/0 不当堆
  指针）；禁止用未初始化 0 槽冒充空指针。

---

## 7. continuation 与 prompt

### 7.1 continuation 物化

```scheme
continuation :=
  (continuation
    (prompt-mark  <value>)
    (seg-chain    <seg-chain>)
    (top-off      <bytes>)       ; 段内偏移，不是绝对地址
    (resume-addr  <code-addr>))  ; 链接期常量
```

- continuation 对象本身可在 scheme heap 上移动。
- 它指向的 scheme 栈段 immobile；段内引用全是段内偏移。
- `resume-addr` 是代码地址/链接期常量，不是堆指针。
- 不保存 `layout`：被复制的帧自带 `SFP[1]`。

### 7.2 capture

```text
1. 新建段 S'；把当前帧整帧复制到 S' + 64
2. 副本的 SFP[2] 置 0（成为 S' 最老帧）
3. S' 头：
   link = seg
   ur.ret-addr = mem[sfp + 0]
   ur.parent-sfp = mem[sfp + 16]
4. 原段：flags |= frozen；owner = continuation；used = (sfp - seg) + frame-size
5. seg = S'；slim = S' + limit；sfp = S' + 64；控制继续
```

必须复制当前帧，因为捕获后控制继续执行；当前帧的槽不能留在冻结段里。

### 7.3 resume

- 把冻结链从最老到最新逐段复制到活跃段栈；
- 每段副本的 `link` 改成父段新基址；
- `sfp = new_top + top-off`；
- `jr resume-addr`。

resume 是纯字节拷贝、零重定位、不遍历帧；不经过任何帧的普通返回路径。

### 7.4 prompt

```scheme
prompt := (prompt header id handler parent seg sfp)
```

- prompt 链是独立记录，不占帧槽。
- `call-with-prompt` 压入记录，正常返回时弹出。
- `abort-to-prompt` 找到匹配记录，把栈截断到 `(seg, sfp)`，调用 handler。
- `trap` 截断到最近 prompt，不重置 `sp`（Scheme ABI 不使用 `sp`），不丢弃
  Scheme 栈；无 prompt 时进入退出路径。

---

## 8. 与 C/FFI 的隔离

纯 Scheme ABI 不定义 FFI。若将来需要调用 C 或让 C 调用 Scheme，使用独立的
**C adapter 层**，不修改本 ABI：

```text
Scheme code
  --Scheme ABI--> C adapter trampoline
                   --C ABI--> C function
```

adapter 负责：

- 在机器栈上建立 C ABI 帧（`sp`/`ra`、16 字节对齐、C callee-save）；
- 按 C ABI 把参数 marshal 到 `a0–a7`/`fa0–fa7` 或 C 栈；
- 把 C 返回值转换回 Scheme `value`/返回槽；
- 进入 Scheme 时通过 Scheme entry 建立合法的 Scheme 帧和段状态；
- 退出 Scheme 时恢复 C 上下文。

约束：

- adapter 的 C ABI 细节只存在于 adapter/trampoline 与原语封装中；
- Scheme 的帧布局、返回序列、safepoint、GC、continuation 不知道也不可能出现
  C 栈帧；
- `rt` 中 `ecall` 的 `a7/a0-a5` 用法属于 OS syscall 边界，不是 Scheme ABI；
  它只出现在 `rt` 的 asm/syscall 封装里；
- 不因为“以后可能 FFI”而在 Scheme ABI 里预留 `sp`/`ra`/C 参数寄存器。

---

## 9. 后端展开

call 在 core IR 中保持高层形状：

```scheme
(call dst callee args ret-label)
```

寄存器分配把 `call` 当普通指令：读实参、写 `dst`、clobber 全部 scratch。
emit 时才展开为：

```text
; 设 self-frame-size = 当前函数的 layout.size
x30 = sfp + self-frame-size
x31 = ret-label              ; store 0(x30)
x31 = callee-layout          ; store 8(x30)
x31 = sfp - seg              ; store 16(x30)

for arg in args:
  x29 = value(arg)           ; preg / slot / imm
  store x29, param-off(x30)  ; offset 来自 callee layout.params[i]

sfp = x30
jmp callee

ret-label:
  dst <- rv                  ; 单值返回
```

- `x29/x30/x31` 是 emitter scratch（实现细节，不是 ABI 固定角色）。
- 动态 scheme 调用在此之前额外做：closure 检查、`desc` 读取、arity 检查。
- `self-frame-size`/`callee-layout` 来自最终 layout；没有 ABI 展开 pass，
  也没有 ABI 临时 vreg。

返回展开：

```text
ld   x30, 0(s11)             ; return address
ld   x31, 16(s11)            ; parent sfp offset
add  s11, s7, x31            ; sfp = seg + parent-off
jalr x0, x30, 0
```

- 单值结果由 callee 在 `rv` 中带出，不需要在返回序列里额外 load/store。
- 若 callee 没有返回值，忽略 `rv`。

---

## 10. 不变量

| ID | 不变量 |
|---|---|
| SA1 | Scheme ABI 不包含 C 参数/返回/callee-save/栈帧/varargs/结构体分类规则 |
| SA2 | 固定角色只有 `sfp/seg/slim/ap/lim`，加上单值返回 `rv`；其余 scratch 无 callee-save |
| SA3 | `SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧段内偏移；每帧固定 3 字头 |
| SA4 | 调用由 caller 建帧、栈检查、复制实参并推进 `sfp`；建帧区间内无 safepoint/分配 |
| SA5 | 返回由 callee 执行 `r=SFP[0]; p=SFP[2]; sfp=seg+p; jr r`；caller 不恢复 `sfp` |
| SA6 | 实参只经 callee layout 的参数槽传递；无参数寄存器上限、无溢出区 |
| SA7 | 尾调用原地重建目标帧，`SFP[0]/SFP[2]` 不变，参数槽不覆盖帧头 |
| SA8 | 栈段 immobile；段头 64 字节；段内引用全部是段内偏移 |
| SA9 | 溢出分配新段并写 underflow 记录；跨段返回统一经 underflow entry |
| SA10 | safepoint 上所有 `value`/`ptr` 活值在帧槽；寄存器不承载 GC root |
| SA11 | GC 只按 `SFP[1]` 的静态 layout 扫描 ptr/value 区，跳过 raw 区；不扫描机器栈 |
| SA12 | continuation 由冻结段链 + 段内 offset + 链接期 resume-addr 表示；resume 纯字节复制零重定位 |
| SA13 | 任何 C/FFI 支持只能通过独立 adapter 层；不得改变 Scheme 帧、返回、段、GC 协议 |
| SA14 | `sp`/`ra` 不是 Scheme ABI 角色；`rv` 是 Scheme 返回寄存器，不是 C 寄存器别名 |
| SA15 | 被去掉/隔离的 Chez 寄存器功能（`%tc/%trap/%eap/%esp/%ac0/%ac1/%cp/%xp/%yp/%ts/%td/%ret/%Carg*/%Cfparg*/%sp/%ra` 等）必须作为保留设计项记录；当前不固定占寄存器，未来可自由设计，但启用时须显式修订 ABI 与分配约束 |
| SA16 | 默认 ABI 无 callee-saved scratch；跨调用 live 值由 caller 按 liveness 存到帧槽；固定角色寄存器按协议全局维护，不属于普通 scratch 保存集合 |

---

## 11. 实现位置（规划）

| 阶段 | 内容 | 验收 |
|---|---|---|
| S1 | scheme core IR / lower 规划 | 手写 core IR golden |
| S2 | closure + 动态调用 lowering | 非闭包 trap、arity trap、参数复制 |
| S3 | 帧 layout / code-desc / 栈检查 | 手写 layout golden + 调用序列 |
| S4 | 分段栈溢出/underflow | 小段强制溢出 QEMU 测试 |
| S5 | safepoint + moving GC 扫描 | GC 压力测试，闭包/box 保活 |
| S6 | continuation capture/resume + prompt | 多 shot 复制、截断、trap 测试 |
| S7 | 尾调用优化 | 尾递归 O(1) 栈测试 |
| S8 | 独立 C adapter（可选，非本 ABI 一部分） | FFI 样例不改变 Scheme ABI |

当前 `compiler-rebuild/` 只有 rt 实现；scheme ABI 是设计目标，尚未有对应代码。
