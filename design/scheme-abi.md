# scheme ABI：纯 Scheme 调用约定、帧与栈

> 状态：设计稿 + v1 垂直片已实现 + **第一版冻结见 `scheme-v1.md`**（2 字帧头、
> 直接/动态调用与返回、compiler-managed scheme→rt `boundary-call`、
> 精确 live-map/frame-layout/code-desc/code-map、留 closure/box、
> 精确 STW semispace GC v1、scheme boot）。**v1 栈/continuation 机器模型改为
> 固定单栈 + 有界帧切片快照 + 指令偏移**；旧稿多段栈/溢出扩容/段切片为后续演进。
> 目标位置是 `compiler/` 的 scheme consumer。
> 本文只定义 **纯 Scheme ABI**：不继承 C ABI、FFI ABI、C 栈或 C callee-save 约定。
> rt 与 scheme 共用同一套帧/调用/段协议；scheme 额外拥有 closure、safepoint、
> GC 和以有界延续为基础的控制（见 `scheme-control.md`）。物理寄存器与展开序列
> 以 `rt-abi.md` 为准，在本 ABI 下仍然成立，只是语义上不再借用 C ABI 的名字。
> 运行时栈/段/continuation 复制与 GC 扫描的 Chez 借鉴方案见
> `scheme-runtime.md`。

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
  SFP[1] 父帧段内偏移
  raw / value/ptr 槽（帧内不再存 layout 指针；槽 kind 与 live map 在代码侧）

调用：
  caller 求值实参到自己的槽
  caller 读目标描述符、arity 检查、栈检查
  caller 在 new = sfp + self-frame-size 建帧
  实参按 callee frame-layout 写入参数槽（纯栈传参）
  sfp = new; jmp entry

返回：
  r = SFP[0]
  p = SFP[1]
  sfp = seg + p
  jr r
  单值结果在 rv

栈：
  每个世界一条固定单栈；scheme 活动栈由两个固定大小可搬移栈块组成，
  GC 按 Chez copy_stack 模型整块搬移帧区（帧链接保持 seg-relative）；
  溢出打印诊断并停机；延续 = prompt 帧边界到 top-end 的帧切片 snapshot + off/top-off + resume 指令点。

GC：
  safepoint 上活值全部在帧槽；寄存器不是 GC root；
  每个 safepoint/return point 带精确 live map（Chez rp-header 思路），
  只扫描当前活的 value/ptr 槽；死槽不保活；
  不扫描任何机器栈。
```

核心原则：

1. **没有 C ABI。** 不定义 C 参数寄存器、C 浮点参数寄存器、C 返回寄存器、
   C callee-save 规则、C 栈帧布局、C 结构体/varargs 分类。
2. **没有 C 栈。** Scheme 调用/返回不使用 `sp`、`ra`、`jal`、`ret`，只用
   Scheme 固定单栈、`sfp` 和跳转。
3. **调用者建帧，被调用者按帧头返回。** caller 负责栈检查和推进 `sfp`；callee
   通过 `SFP[1]` 恢复 caller 的段内位置。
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
- 固定单栈（保留 64B 段头格式）；v1 溢出打印 `STACK OVERFLOW` 并停机，不做
  split/扩容；跨段 underflow 为后续扩展。
- 有界 continuation 由从目标 prompt 所属完整帧边界 `off` 到 top-end 的帧切片
  snapshot stack-block + top-off + resume 指令点表示；恢复时保留外层低地址帧，
  复制帧切片回固定活动栈同偏移区；snapshot 块位于固定 immobile arena，
  GC 原地扫描并 sweep/free-list 回收。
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

说明：帧内只保留 `SFP[0]` 返回地址和 `SFP[1]` 段内父帧偏移，**不再在帧内放
layout 指针**。每个 safepoint/return point 的精确活跃信息采用 Chez 风格
`live-map`：由返回地址/代码侧元数据索引，GC 只扫描当前活的 `value/ptr` 槽，
死槽不保活。帧的槽 kind、frame-size、参数偏移等静态描述保存在代码侧
`frame-layout`/`code-desc` 中，不占帧内字。这样既去掉 `SFP[1]` layout 指针，
也获得精确 liveness；代价是代码侧需要 live-map 元数据与返回地址映射。

### 1.3 冻结的基础 ABI 与帧

基础 ABI 和帧布局采用前述 **Chez 去掉 C/FFI 兼容后的纯 Scheme 形态**，v1 冻结为：

- 固定角色：`sfp/seg/slim/ap/lim` + 单值返回 `rv`；其余 scratch，无 callee-save；
- 帧头固定 2 字（16B）：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；
- 帧内是 `raw`/`value`（及可选 `ptr`）槽；槽 kind/frame-size 在代码侧
  `frame-layout`，精确活跃信息在每个 safepoint/return point 的 `live-map`；
- caller 建帧、纯栈传参、`sfp = new; jmp entry`；
- callee 通过 `SFP[1]` 恢复 `sfp`，返回序列固定为 `SFP[0]/SFP[1]/seg/jr`；
- 固定单栈、溢出诊断停机；有界 continuation 用帧切片 snapshot 捕获 + 同偏移复制恢复；
- safepoint 上活值全在帧槽、寄存器不是 GC root。

保留设计项（§2.3）的变化不得破坏以上基础帧与返回协议；新增寄存器角色或
寄存器化协议时，必须显式修订本 ABI 文档并同步寄存器分配候选表。

---

## 2. 寄存器

### 2.1 固定角色

| 物理寄存器 | 名 | 含义 |
|---|---|---|
| `x22` | `ctx` | 当前 per-process context 指针（world/runtime 上下文） |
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
- `x22 ctx` 是 per-process context 指针；scheme 函数不把它作为普通候选寄存器，
  跨边界调用时存入 per-call `boundary-state+8` 并在返回恢复；多逻辑进程/线程
  切换时随进程上下文保存/恢复，不依赖单一静态 context label；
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
| `rp-header`/live mask | 返回点级 GC 元数据 | v1 采用：代码侧 per-safepoint/return-point `live-map` + 返回地址索引 | 保持 Chez 式精确活跃性；可做 compact encoding/one-shot 优化 |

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

每个帧固定 2 个字：

```text
SFP[0]  返回地址（raw code；指向 return point/恢复点）
SFP[1]  父帧段内偏移（raw；0 = 本段最老帧）
```

固定头部占 16 字节，所有参数槽/局部槽偏移都包含这 16 字节。帧内**没有**
layout 指针；帧大小、槽 kind、参数偏移在代码侧 `frame-layout`/`code-desc`
中，GC 活跃槽集合由当前 safepoint/return point 的 `live-map` 给出（Chez
`rp-header` 风格，见 `scheme-runtime.md §0.1`）。

### 3.3 帧布局

```text
高地址
┌───────────────────────────┐
│ value 区                  │  live-map 指定的活槽按 tag 检查扫描
├───────────────────────────┤
│ raw 区                    │  永不扫描
├───────────────────────────┤
│ ptr 区（可选优化）        │  live-map 指定的活槽无条件扫描
├───────────────────────────┤
│ SFP[1] 父帧段内偏移       │  raw
│ SFP[0] 返回地址           │  raw, code
└───────────────────────────┘ ← SFP
低地址
```

- 槽顺序是确定性的：先参数槽，再局部/临时槽，再 spill 槽；同一区域按声明/
  首次定义序排列；
- `frame-size` 为 8 的倍数，并满足 `frame-layout.align`；v1 Scheme 的
  `frame-layout.align` 可以取 8，若某些 raw 对象需要 16 字节对齐则由
  `frame-layout.align` 显式携带，不假设“C 栈必须 16 字节对齐”；
- 帧内不再靠 prologue 把整个 value/ptr 区填成安全值来防止 GC 误扫：GC 只扫
  `live-map` 指定的活槽，死槽即使残留旧指针也不会被追踪。未初始化局部变量的
  读取仍是 Scheme 未定义行为，但不会破坏 GC；
- `ptr` 区是可选优化：若保留，`live-map` 的活槽仍要按 kind 决定 tag 检查还是
  无条件扫描；更简单的 v1 可以统一为 `value` 槽 + tag 检查（`raw` 槽不进
  live-map）。

### 3.4 代码侧 `frame-layout` 与 `live-map` 描述符（s-exp）

**帧内不保存**这两个描述符；它们放在代码侧/rodata，immutable、确定性、
可打印：

```scheme
(frame-layout
  (size     <bytes>)           ; 总帧大小，含 16B 头
  (align    <bytes>)           ; 帧对齐
  (slots    ((slot-index offset kind width align) ...))
                               ; kind ∈ raw | ptr | value
  (ptr      (base count))      ; 可选优化区
  (raw      (base size count))
  (val      (base count))
  (n-param  <n>)
  (params   ((param-index offset kind width align) ...))
  (flags    (has-box? ...)))
```

```scheme
(live-map
  (frame-size <bytes>)         ; 该 return/safepoint 所属帧大小（逐帧走栈用）
  (slots      <n>)             ; 槽数
  (live-mask  <bitset>)        ; bit i = 槽 i 在此点 live；raw 槽恒 0
  (safepoint  <label/id>))     ; 该 map 对应的代码位置/恢复点标识
```

- `live-mask` 是精确活跃性：只有 bit=1 且槽 kind 为 `value`/`ptr` 的槽会被
  GC 扫描；bit=0 的槽（包括已死但仍存合法堆指针的槽）完全跳过；
- `frame-layout` 给出槽 kind、frame-size、params 偏移；caller、动态调用、
  closure `code-desc` 读它；
- `live-map` 由返回地址/代码点索引：v1 采用代码侧 rodata
  `frame-layout`/`live-map`/`code-desc` + `scheme-code-map` 精确地址查找；
  s-exp/二进制编码和标签规则冻结在 `scheme-core-ir.md §4–§5`；
- `live-map` 放在 `rodata`/只读数据中，immutable；GC 不修改它。

### 3.5 `code-desc`（s-exp）

```scheme
(code-desc
  (entry       <code-label>)
  (frame-size  <bytes>)
  (frame-layout <frame-layout-label>)
  (n-param     <n>)
  (live-maps   ((<code-offset/label> . <live-map-label>) ...))
  (flags       (variadic? ...))
  (name        <debug-name>))
```

- `entry`：代码入口 label；
- `frame-size`：等于 `frame-layout.size`；
- `frame-layout`：该函数帧的槽 kind/params/frame-size 描述；
- `n-param`：v1 精确 arity；
- `live-maps`：该函数所有 safepoint/return point 的 `live-map` 索引（可由
  return point header 或 rodata 表实现）；
- `flags`：v1 恒空/固定；变参以后再加。

### 3.6 closure

```scheme
closure := { header (type=7, immutable), desc-ptr, free... }
case-closure := { header (type=18, immutable), case-desc-ptr, free... }
;; case closure free values share the same layout; rest clause callee frame =
;; required formals + rest-list slot + hidden env (static frame-size)
```

- `desc-ptr` 指向只读 `code-desc`；v1 `free...` 是 flat 值或 box 指针，
  动态调用时复制到 callee 的隐藏 env frame 参数槽（`code-desc.n-env`）。
- 动态调用前做 tag=000 + header type 检查（7 普通 closure / 18 case closure）；
  case closure 先按 `case-desc` 选 clause code-desc，再检查 arity（fixed 精确，rest >= required）；失败进入 scheme-trap；
- rest clause 由 caller app 在 caller 侧将多余实参一次性分配成 pair list 并写入 rest 槽（慢路径复用 preceding safepoint live-map/GC retry）。
- `apply` 使用独立 `app-list` 调用路径：先按 args list 长度分派 code-desc/case-desc；fixed 逐元素复制，rest 直接共享 list tail，不重新分配参数列表。
- 被捕获且被 `set!` 的变量存 box（type=8）指针；box 内容在 `+8`。
- 元数据布局见 `scheme-core-ir.md §4–§5`；closure 布局是 Scheme 对象布局的
  一部分，不是 C ABI 布局。

---

## 4. 调用与返回

### 4.1 非尾调用（scheme 动态调用）

`(rator rand ...)`，`N` 个实参：

```text
1. 从左到右求值 rator 和 rand，结果放调用者自己的 temp 槽
2. 检查 rator 是 closure；否则 trap
   rdesc  = mem[rator + 8]              ; desc-ptr
   rentry = mem[rdesc + entry-off]
   rlay   = mem[rdesc + frame-layout-off] ; 代码侧 frame-layout，不写入帧
   rsize  = mem[rdesc + frame-size-off]
   rn     = mem[rdesc + n-param-off]
3. arity 检查：N == rn，否则 trap
4. 栈检查：sfp + mysize + rsize <= slim
5. 建帧：
   new    = sfp + mysize
   new[0] = 返回地址（调用点 label；指向代码侧 return-point/live-map）
   new[1] = sfp - seg
   参数槽 ← 从调用者 temp 槽按 rlay.params[i] 复制
6. sfp = new; jmp rentry
```

约束：

- 第 4 步到第 6 步之间没有 safepoint、没有分配。
- 实参必须先落在调用者自己的槽里，最后一次复制到被调帧；否则 GC 会看到
  `sfp` 之上未登记的半成品帧。
- 没有参数寄存器、没有溢出区、没有参数个数上限。
- 所有参数按 `frame-layout.params` 写入；v1 参数都是 `value` word。
- 新帧不写 layout 指针；GC 通过返回地址找到 return-point 的 `live-map`，
  通过代码侧 `frame-layout` 知道槽 kind/frame-size。

### 4.2 直接调用（`rt` / 已知目标 / `lambda-ptr`）

目标、`frame-layout`、`rsize`、`rn` 在编译期已知，因此跳过第 2–3 步；建帧、
参数复制、返回序列与 §4.1 完全相同。scheme 的 `known` 直接调用走同一路径。

### 4.3 尾调用

```text
; 目标 frame-layout/rentry/frame-size/rn 已取得
; 栈检查：sfp + rsize <= slim
mem[sfp + 0]  不变              ; 返回地址属于 caller
mem[sfp + 8]  不变              ; 父帧偏移属于 caller
; 覆盖当前帧内容以匹配目标 frame-layout（槽 kind/params 由编译期/代码侧描述）
参数槽 ← 从 temp/已有槽按升序复制
jmp rentry                      ; sfp 不变；GC 用当前返回点 live-map
```

- 参数槽偏移恒 ≥ 16，因此不会覆盖 `[0]/[1]`。
- 源/目标参数槽可能重叠时按升序复制（等价 memmove）。
- 尾调用栈空间 O(1)。
- 尾调用优化已实现：direct `tailcall`、动态 `tailcall-app` 与 `tailcall-app-list`
  复用当前帧；ABI 语义不变。

### 4.4 返回

```text
r   = mem[sfp + 0]
p   = mem[sfp + 8]
sfp = seg + p
jr  r
```

- 单值结果在 `rv`（`x10`）。
- 调用者在返回 label 后把 `rv` 写入自己的目标槽。
- 调用者不做任何 `sfp` 恢复；callee 已通过 `SFP[1]` 把 `sfp` 设回 caller 帧。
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
  - 参数按 `frame-layout` 的槽复制，不参与寄存器分类；
  - 返回区由 caller 提供，callee 把结果复制到该区域；
  - 这仍是纯 Scheme 的返回区约定，不是 C 的 hidden sret 参数分类。
- `rt` 的聚合参数/返回继续用 `rt-abi.md` 的值聚合 + hidden sret 指针；它和
  Scheme 的调用序列兼容，因为 sret 只是一个普通参数槽里的指针。

---

### 4.7 compiler-managed scheme → rt 边界

rt 入口仍是普通 rt ABI 函数；scheme 编译器在 `boundary-call` 调用点生成专用
序列（core IR：`(boundary-call dst (c <rt-entry>) <sig> arg ... ret-label)`）：

- 在 scheme safepoint 求值参数后，按 rt callee `frame-layout` 在固定
  `rt-stack+64` 直接写 24B rt 帧头（`SFP[0]=scheme ret-label`、`SFP[1]=0`
  no-scan、`SFP[2]=0` parent）和参数槽；
- 仅切换固定角色 `x23..x27`：scheme 状态 + return-point live-map 写
  `world-context`，再装入 rt 的 seg/slim/sfp/arena-lim/ap；
- `j <rt-entry>`；rt 正常返回序列 `jr SFP[0]` 直接回到 scheme ret-label；
- ret-label 保存 rt arena 状态、恢复 scheme `x23..x27`（x10 保持 raw rv），
  再按签名写回 dst/包装；
- 没有 `sp`/`ra`、没有 C 参数寄存器/callee-save；没有 `boundary-args`/运行期
  descriptor/trampoline；rt 帧是 no-scan，不进入 scheme GC 根；
- 每个边界调用点在 scheme caller frame 中分配一个 64B raw `boundary-state` 槽：
  `+0 live-map（may-gc? 写入）、+8 ctx、+16/+24/+32/+40/+48 = 保存的 scheme
  seg/slim/sfp/heap-lim/heap-ap、+56 reserved`；每个 rt 边界入口末尾追加一个隐藏
  raw 8B 参数指向该 state；rt 返回后从 rt frame 的隐藏参数槽取回 state 指针恢复
  scheme 状态，不写全局 `world-context` 的 per-call 字段；
- scheme 侧 `boundary-entry` manifest 声明参数/结果转换与 flags：首片支持
  `fixnum`（tagged <-> raw 64）、`boolean`（#f/#t <-> 0/1）、`raw`/`addr`
  （8B word）和结果 `void`；flags 含 `leaf`/`may-gc?`：`leaf` 不写
  boundary-state 的 live-map 字段，`may-gc?` 在切换前写入当前 return-point
  live-map；所有调用都保存/恢复 per-call `boundary-state`；
- 这是 Chez 调 C 的同类分工：scheme 编译器负责调用序列与 frame 布局，
  rt 侧只提供普通 ABI 函数和 `frame-layout` 元数据。

---

## 5. 固定栈、溢出停机与有界帧切片快照

> v1 冻结方案见 `scheme-v1.md §4`；以下保留段头格式，移除 v1 的多段分配/切分。

### 5.1 固定栈与段头（64 字节）

```text
seg+0   link          固定单栈 v1 = 0               （GC 字段）
seg+8   owner         活动栈 = 0；snapshot = continuation（GC 字段）
seg+16  limit         本段总字节数
seg+24  used          冻结 snapshot 有效总字节数（含 64B 头）
seg+32  flags         bit0 bottom, bit1 frozen
seg+40  ur.ret-addr   underflow 记录：保留（v1 正常为 0）
seg+48  ur.parent-sfp underflow 记录：保留（v1 正常为 0）
seg+56  reserved
seg+64  第一个帧
```

- 每个世界一条固定栈 section；scheme 活动栈由 A/B 两个固定大小可搬移栈块组成
  （当前实现每块 128 KiB），`seg=active-block-base`、`slim=seg+size`；
- 活动栈块可整体搬移：帧只用 seg-relative 链接，GC 复制当前有效帧区到另一块并
  更新 ctx/boundary-state/prompt 的 stack base；continuation snapshot stack-block
  位于 immobile arena，GC 原地扫描并更新 continuation.stack/owner 后 sweep 回收；
- 初始 top-level frame 位于 `seg+64`：`SFP[0]=halt/trap`、`SFP[1]=0`；
- v1 不进行多段链分配；`link/owner/ur.*` 格式保留供后续多段扩展。

### 5.2 栈检查

非尾调用：

```text
sfp + mysize + rsize <= slim
```

尾调用：

```text
sfp + rsize <= slim
```

失败直接进入 `stack-fault`：打印 `STACK OVERFLOW` 并停机。v1 不做扩容/split。

### 5.3 溢出/underflow 后续扩展保留

多段栈分配、帧边界切分和跨段 underflow 入口在 v1 中不产生；`underflow_entry`
标签保留供未来扩展。固定单栈下多段 split 不参与正确性依赖。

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

GC 扫描 Scheme 固定活动栈与 continuation snapshot：

```text
active stack (top sfp + current live-map) 或 snapshot slice (stack+top-off 到 stack+off + resume-addr live-map)
  → 每个 frame 由返回地址/当前 safepoint 找到 live-map 与 frame-layout
    → live-mask=1 的 value 槽：tag 检查（000 才追踪）
    → live-mask=1 的 ptr 槽：无条件追踪
    → live-mask=0 的死槽 / raw 槽：跳过
```

- 活动栈先整体搬移到另一 stack block（帧随块移动），再用新 `sfp` 扫描；顶层
  活跃帧用当前 safepoint `live-map`；snapshot 顶层帧用 continuation 的
  `resume-addr` 对应 `live-map`；其余帧用各自 `SFP[0]` 返回地址查 code-map；
  `SFP[1]==0` 结束；
- 段头 `link`/`owner` 是 GC 字段（snapshot `owner` 指向 continuation）；
- 不扫描机器 `sp` 栈，也不保留 C `cchain`。

### 6.3 roots

```text
scheme roots
  ├─ 固定活动栈 + 当前 sfp
  ├─ scheme globals（含隐藏常量 globals）
  ├─ continuation 的有界帧切片 snapshot
  ├─ prompt 链 / winders / marks（control globals）
  └─ 显式 root table
```

- 常量池中的 Scheme 对象不能直接存为“指向可移动堆的裸 rodata 指针”；
  使用初始化到 scheme heap 的常量图并登记 root，或使用 root table。
- GC 运行在 `rt` 代码上，只使用 raw 地址与 forwarding 表；返回 Scheme 时
  不保留 scheme 堆指针在 raw 位置。

### 6.4 精确性

- v1 使用 **per-safepoint / per-return-point `live-map`**：GC 只扫描当前活的
  `value`/`ptr` 槽，死槽即使残留合法堆指针也不会被追踪；
- 指针判定精确：`raw` 跳过，`value` 按 tag + managed heap 区间判定，`ptr`
  必须满足合法指针条件；
- 不再需要 prologue 初始化整个 `value/ptr` 区来防备死槽误扫；活槽的初始化
  由编译期定值保证，未初始化读取仍是 Scheme 未定义行为；
- 如果实现保留 `ptr` 区优化，`ptr` 活槽必须由 live-map 选中且保证合法。

---

## 7. 有界 continuation 与 prompt（ABI 表示）

> 控制语义、`call/cc` 派生和 Chez 借鉴细节见 `scheme-control.md` 与
> `scheme-runtime.md`；本节只固定 ABI/帧/段层面对外可见的表示与不变量。

### 7.1 基础原语

- 语言语义对齐 Racket：prompt tag、`call-with-continuation-prompt`、
  `abort-current-continuation`、`call-with-composable-continuation`、
  marks/winders；`call/cc`（non-composable）、`call/ec`（escape）由同一机制
  构造，不提供独立的无界 `callcc`/`nuate` ABI 原语。
- IR/ABI 基础操作：`prompt-push` / `prompt-pop` / `abort-to-prompt` /
  `capture-to-prompt`（kind = composable | non-composable | escape）/
  `resume-continuation` / mark/winder 边界操作。
- 捕获/恢复点是 safepoint 约束点；捕获对象/恢复操作使用 raw 地址/偏移，
  不持有未登记的 scheme 值。

### 7.2 prompt 记录

```scheme
prompt :=
  (prompt header (tag value) (handler value) (parent value)
          (stack-base raw) (sfp-off raw) (resume-addr raw)
          (winders value) (marks value) (flags raw))
```

- prompt 是独立记录，不占帧槽；`parent` 构成活跃 prompt 链，链是 GC root；
- `stack-base` 指向 prompt 所属的活动栈块（A/B 可搬移，GC 更新栈基址），
  `sfp-off` 是 prompt 所属**完整栈帧基址**的段内偏移，同时作为有界捕获切片的
  下边界 `off`；`resume-addr` 是边界 handler 分发代码 label；
- `call-with-continuation-prompt` 压入记录，正常返回弹出；
- `abort-current-continuation` 查找到匹配 tag 的 prompt，把活跃 `sfp` 截断到
  `stack-base+sfp-off`（运行 winders），调用 handler 并传入 abort 参数；需要
  continuation 时在 handler 内用 composable capture/`call/cc` 获取；
- `trap` 复用同一 prompt/abort 路径；无 prompt 时进入 fatal/root 停机路径；
  不重置机器 `sp`。

### 7.3 有界 continuation 对象

```scheme
continuation :=
  (continuation
    (header ...)
    (kind         <raw>)     ; composable | non-composable | escape
    (tag          <value>)   ; 目标 prompt tag（GC 字段）
    (prompt-boundary ...)    ; 目标边界/内部 prompt 链（GC 字段）
    (stack        <stack-block>) ; 有界帧切片 snapshot stack-block（immobile arena；GC sweep 可回收）
    (off          <bytes>)   ; 切片下边界：prompt 所属完整帧基址 offset
    (top-off      <bytes>)   ; 捕获顶层帧基址 offset（sfp - seg）
    (resume-addr  <code-addr>) ; 捕获/resume 代码 label 地址
    (winders      <value>)   ; 捕获时 winder 链（GC 字段）
    (marks        <value>)   ; 捕获时 continuation marks（GC 字段）
    (flags        <raw>))    ; one-shot/multi-shot 等
```

- continuation 对象本身可在 scheme heap 上移动；snapshot stack-block 位于固定
  immobile arena：GC 原地扫描并更新 continuation 的 `owner` 与帧槽堆指针，
  Cheney 扫描后 sweep 不可达块重建 free-list（不搬移块）；
- `resume-addr` 是代码 label 地址/链接期常量，不是堆指针；它同时是带
  `live-map` 的 safepoint/resume 点，GC 从 `stack+top-off` 扫到 `stack+off`；
- 默认 multi-shot/re-entrant：snapshot 只读，每次应用复制帧切片
  `[off, top-end)` 回固定活动栈同偏移区；`kind` 决定应用语义：composable 与
  当前 continuation 组合（先保存调用者切片快照），non-composable 截断当前
  上下文到目标 prompt 且不调其 handler，escape 只允许单向逃逸；
- one-shot 只作为显式优化并需 trap 检测。

### 7.4 capture / resume（ABI 展开边界）

- capture：找到目标 prompt，`off=prompt.sfp-off`，`top-end=sfp+current_frame_size`；
  把活动栈 `[seg+off, seg+top-end)` 的**完整帧切片**复制到 snapshot
  stack-block 同偏移区（先复用 GC free-list，失败再 bump），写 snapshot 头
  （`link=0, owner=continuation, used=top-end, flags`），continuation 记录
  `stack/off/top-off/resume-addr`；
- 帧是最小数据单位：prompt 所属帧及其上所有帧整体捕获，不按 live-map 裁槽；
  `SFP[1]` 是相对栈基址偏移、返回地址是代码地址，恢复时零逐帧重定位；
- resume：保留活动栈 `[base+64, base+off)` 的外层帧，把 snapshot
  `[off, snapshot.used)` 原样复制回活动栈同偏移区；`sfp = base + top-off`，
  按 `resume-addr` 对应 `live-map` 恢复活跃视图；恢复 prompt 链/winders/marks，
  `rv=arg`，`jr resume-addr`（resume label 把 `rv` 写入捕获表达式结果槽）；
- composable 应用先保存当前调用者继续点的有界切片快照 C，再恢复目标快照；
  目标栈到达 prompt 边界时通过边界返回路径恢复到 C 并交付结果；
- 语义对齐 `refs/racket/racket/src/cs/demo/control.ss`；机器细节见
  `scheme-v1.md §4` / `scheme-runtime.md §3–§4`。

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
; 设 self-frame-size = 当前函数的 frame-layout.size
x30 = sfp + self-frame-size
x31 = ret-label              ; store 0(x30)
x31 = sfp - seg              ; store 8(x30)

for arg in args:
  x29 = value(arg)           ; preg / slot / imm
  store x29, param-off(x30)  ; offset 来自 callee frame-layout.params[i]

sfp = x30
jmp callee

ret-label:
  dst <- rv                  ; 单值返回；ret-label 前/旁有 live-map
```

- `x29/x30/x31` 是 emitter scratch（实现细节，不是 ABI 固定角色）。
- 动态 scheme 调用在此之前额外做：closure 检查、`desc` 读取、arity 检查。
- `self-frame-size`/`frame-layout` 来自最终代码侧布局；帧内不写 layout 指针；
  没有 ABI 展开 pass，也没有 ABI 临时 vreg。

返回展开：

```text
ld   x30, 0(s11)             ; return address
ld   x31, 8(s11)             ; parent sfp offset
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
| SA3 | `SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；每帧固定 2 字（16B）头；帧内无 layout 指针 |
| SA4 | 调用由 caller 建帧、栈检查、复制实参并推进 `sfp`；建帧区间内无 safepoint/分配 |
| SA5 | 返回由 callee 执行 `r=SFP[0]; p=SFP[1]; sfp=seg+p; jr r`；caller 不恢复 `sfp` |
| SA6 | 实参只经 callee frame-layout 的参数槽传递；无参数寄存器上限、无溢出区 |
| SA7 | 尾调用原地重建目标帧，`SFP[0]/SFP[1]` 不变，参数槽不覆盖帧头 |
| SA8 | v1 每个世界一条固定单栈；scheme 活动 A/B 栈块可按 Chez copy_stack 整体搬移，snapshot stack-block 位于 immobile arena、由 GC 原地扫描并 sweep/free-list 回收，帧内引用全部是段内偏移；continuation 捕获为从 prompt 所属完整帧边界到 top-end 的有界帧切片 |
| SA9 | v1 栈溢出打印 `STACK OVERFLOW` 并停机，不做 split/扩容；多段 underflow 为后续扩展 |
| SA10 | safepoint 上所有 `value`/`ptr` 活值在帧槽；寄存器不承载 GC root |
| SA11 | GC 只按当前 safepoint/return-point `live-map` 扫描活的 value/ptr 槽，跳过 raw 与死槽；不扫描机器栈 |
| SA12 | 基础控制模型对齐 Racket：prompt tag/prompt frame/abort/composable capture/marks/winders；`call/cc`/`call/ec` 由同一机制构造，不进入 ABI 独立原语；continuation 由 prompt 帧边界到 top-end 的帧切片 snapshot + off/top-off + resume-addr/code-side live-map 恢复 |
| SA13 | 任何 C/FFI 支持只能通过独立 adapter 层；不得改变 Scheme 帧、返回、段、GC 协议 |
| SA14 | `sp`/`ra` 不是 Scheme ABI 角色；`rv` 是 Scheme 返回寄存器，不是 C 寄存器别名 |
| SA15 | 被去掉/隔离的 Chez 寄存器功能（`%tc/%trap/%eap/%esp/%ac0/%ac1/%cp/%xp/%yp/%ts/%td/%ret/%Carg*/%Cfparg*/%sp/%ra` 等）必须作为保留设计项记录；当前不固定占寄存器，未来可自由设计，但启用时须显式修订 ABI 与分配约束 |
| SA16 | 默认 ABI 无 callee-saved scratch；跨调用 live 值由 caller 按 liveness 存到帧槽；固定角色寄存器按协议全局维护，不属于普通 scratch 保存集合 |
| SA17 | `frame-layout` 与 `live-map` 都在代码侧/rodata；帧内不存 layout 指针；GC 只按 `live-map` 精确扫描活槽，死槽不保活；所有返回点/safepoint 必须有确定的 live-map 映射 |

---

## 11. 实现位置（规划）

| 阶段 | 内容 | 验收 |
|---|---|---|
| S1 | scheme core IR / lower 规划 | 手写 core IR golden |
| S2 | closure + 动态调用 lowering | 非闭包 trap、arity trap、参数复制 |
| S3 | 帧 frame-layout / live-map / code-desc / 栈检查 | 手写 layout/live-map golden + 精确死槽不保活测试 |
| S4 | 固定单栈 + overflow 诊断停机 | 超深栈强制 `STACK OVERFLOW` 诊断测试 |
| S5 | safepoint + live-map + moving GC 精确扫描 | GC 压力/死槽不保活/保活测试 |
| S6 | 有界帧切片 snapshot capture/resume + Racket 风格 prompt/abort/composable/call/cc/call/ec + marks/winders | prompt tag/abort/composable 组合、call/cc 正常/逃逸/多次调用、call/ec、dynamic-wind、multi-shot 恢复测试 |
| S7 | 尾调用优化 | 尾递归 O(1) 栈测试 |
| S8 | 独立 C adapter（可选，非本 ABI 一部分） | FFI 样例不改变 Scheme ABI |

当前 `compiler/` 已实现 scheme ABI 垂直片、compiler-managed `boundary-call`、固定单栈 A/B 栈块、有界帧切片 continuation、对象/record/hash、精确 GC、一等函数/primitive 与 TCO；后续项见 `scheme-v1.md` §6 与根 README。
