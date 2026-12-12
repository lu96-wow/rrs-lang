# Racket / Chez 对照与 scheme 接入准备

> 参考对象：本机 `tmp/ChezScheme/IMPLEMENTATION.md`、`tmp/ChezScheme/s/{x86_64,arm64,cmacros}.ss`，
> 以及 `racket-read/RACKET-编译设计与源码架构.md` 对本机 Racket CS 的实测。
>
> 目的：先看 Racket/Chez 怎么做，再对照 `03`/`04`/`05`/`08`/`15` 的 ABI，最后给出
> **当前架构下** 的 scheme 准备清单。结论不是“照搬 Chez”，而是“借形状、不借实现”。

---

## 1. Racket CS 的事实

### 1.1 流水线

```text
source
  → reader
  → expander（sets-of-scopes，唯一一套）
  → linklet（模块级核心 IR）
  → schemify（模块 ABI、known、Racket 语义补齐、局部降级）
  → Chez compile（cp0 → cptypes → … → cpnanopass → 后端）
  → 原生码 / .zo
```

关键点：

- **Racket 的 expander 与后端是分开的。** 展开器只产出核心形式；`schemify` 负责把
  Racket 语义降成 Chez 能编译的形状；通用优化、闭包转换、寄存器分配、原生码在 Chez。
- **linklet 是“可实例化的模块 IR”**，有运行期模块实例、import/export ABI、known 表。
- **schemify 不是通用优化器。** 它主要做 Chez 做不了的事：模块 ABI、跨 linklet known、
  Racket 特有语义（左到右、continuation mark、applicable struct、too-early、module prompt）。
- **闭包转换 / lambda lifting**：CS 的 `'compile` 路径交给 Chez；`jitify`/解释器路径自己做；
  BC 的 `lift.rkt` 只服务 cify。
- **可变变量装箱**：CS `'compile` 路径把普通局部 `set!` 原样交给 Chez cp0/cp1；
  `jitify`/解释器路径自己显式 `box`/`unbox`；BC 在 `resolve.c` 做 boxmap。
- **`#%app` 不是裸调用**：Racket 要处理 applicable struct / chaperone，所以有
  `#%app` 与裸调用之分；我们的 v1 没有 applicable struct，scheme 只需 closure 调用。

### 1.2 对我们可以借的

| 借 | 原因 |
|---|---|
| “语义层在低 IR 之前” | 我们的 `lang/scheme/static|free-vars|classify` 对应 schemify 的语义侧 |
| 一个 primitive 性质表 | Racket 用 `known` 表，不在优化器里 `cond` 符号；我们只需要较小的 descriptor |
| 左到右求值显式化 | Racket 用 `left-to-right` pass 修正宿主顺序；我们必须自己保证 |
| flat closure + 被捕获且被 `set!` 的变量装箱 | 与 `02` 的 `boxed?`、`free-entry.mode` 一致 |
| 模块 ABI 与编译期擦除的分离 | 我们的 `program-expansion`/module symbol 已经做了编译期部分 |

### 1.3 不能直接借的

| 不借 | 原因 |
|---|---|
| linklet 运行期实例化 | 我们的模块是编译期 `provide`/`require`，没有运行期模块表（MO8/R2） |
| schemify 全套 known/跨模块内联 | 我们的 v1 没有跨模块优化契约，先把正确性做出来 |
| Chez 后端 | 我们有自己的 BIR/liveness/regalloc/backend；不能把 Chez 当宿主 |
| Racket 的 applicable struct/chaperone | v1 不做；但非 closure 调用必须 trap |
| continuation mark | 我们的 `04` 用 prompt 链，不是 Racket 的 mark 协议（T1 B3） |

---

## 2. Chez 的事实

### 2.1 对象表示

Chez 的指针低 3 位是类型 tag：

- `type-pair = #b001`
- `type-typed-object = #b111`，对象第一个字是类型字
- 其他类型有各自 tag 或类型字

我们的 `05` 是另一套：

- 堆指针 tag `000`，对象头低 3 位恒 `000`
- `001` fixnum、`010` char、`011` 其它立即数、`100` 外来指针
- 对象头包含 size/type/gc/flags

**不能把 Chez 的 tag 假设带进来。** scheme 的 `car`/`pair?`/`closure?`/GC 必须按
`05` 的对象头与类型码写，不能按 Chez 的 low-bit tag 写。

### 2.2 调用与帧

Chez：

```text
SFP 指向当前帧最低地址
SFP[0] = 返回地址
SFP[1] = 变量 1
...
调用/返回不用 call/ret，用 jump
进入函数检查 SFP + 帧大小 <= 段尾
非尾调用移动 SFP，安装返回地址，跳到被调
返回地址指向调用者代码里的一个位置，前面有 rp-header/rp-compact-header
调用者负责在返回后复位 SFP
```

Chez 的 `rp-header`/`rp-compact-header` 包含：

- `frame-size`
- `toplink`
- `livemask`（GC 活变量位图）
- `mv-return-address` / values 错误模式

也就是说，**Chez 的 GC 信息是“按返回点”的**，不是按整个函数帧。

我们的 `03`/`04`：

```text
SFP[0] = 返回地址
SFP[1] = layout 指针（rodata）
SFP[2] = 父帧段内偏移（0 = 段内最老帧）
返回：r = SFP[0]; p = SFP[2]; sfp = seg + p; jr r
```

- 我们的帧头固定 3 个字；
- 返回时**被调**用 `SFP[2]` 复位 `sfp`，调用者不做恢复（与 Chez 文档相反）；
- GC 信息是 `SFP[1]` 指向的**帧级静态 layout**，没有 per-return-point 的 live mask（M3）。

这不是错误，是设计取舍：

- 3 字头让 resume 的段内偏移语义直接成立；
- 帧级 layout 让 capture/resume 不需要遍历返回点；
- 代价是 GC 会保守扫描整个帧的 `ptr`/`value` 区，死槽也会保活，空间效率不如 Chez。

### 2.3 固定寄存器与分配器

Chez 的 `define-registers`：

- 必需：`%tc`、`%sfp`
- 常用：`%ap`、`%trap`、`%eap`、`%esp`、`%cp`、`%ac0`、`%ac1`、`%xp`、`%yp`
- 可选：`%ret`

我们的固定寄存器（`00 §3.1`）：

- `s11 sfp`、`s10 ap`、`s9 lim`、`s8 slim`、`s7 seg`
- 其余全是 scratch，没有 callee-saved scratch

Chez 的分配器：

- 变量/临时各分配一个位置（寄存器或帧槽）；
- 有 unspillable、pre-colored unspillable；
- 先按 live range 决定溢出，再让 backend 用局部 unspillable 拼指令；
- 返回点/跳转可以用 dummy use/kill 暴露“结果要活过跳转”。

我们的分配器：

- BIR 槽按 live interval 建 `alloc-node`；
- 一个槽只有一个 home；
- 未着色 interval 留帧槽，边界插 `i-spill`/`i-reload`；
- backend 内部再用短生命期 scratch 拼指令；
- 没有 unspillable 概念，也没有“选择器失败后重试分配”。

对 scheme 的影响：

- 闭包调用/分配点需要固定寄存器或 scratch 时，**先看现有 scratch 是否够**；
- 不要为了“像 Chez”直接引入 `%tc`/`%trap`/`%cp`/`%ac0`；每引入一个固定寄存器，
  都要从 `allocatable-registers` 里拿走一个，并验证 backend scratch 计划；
- v1 没有 `apply`/变参，argc 是编译期常量，不需要 Chez 的 `%ac0`  argc 协议。

### 2.4 闭包、box、continuation

Chez 有：

- closure 对象、code pointer、free 变量；
- `rp-header` 的 GC 活值位图；
- continuation marks；
- 自己的 continuation/segment 表示。

我们的 `04`/`05` 是：

- closure `{header, desc-ptr, free...}`；
- `free-entry.mode = value | box`；
- continuation `{prompt-mark, seg-chain, top-off, resume-addr}`；
- prompt 链，不是 continuation mark；
- capture/resume 纯字节复制，零重定位。

**不要用 Chez 的 closure/continuation 记录布局替换我们的设计。** 两者不兼容。

---

## 3. 对照表

| 维度 | Racket CS / Chez | 我们 | 决定 |
|---|---|---|---|
| 核心 IR | linklet + Lsrc + nanopass | program-expansion → core-expr → BIR | 保持我们的三层；不引入 linklet |
| 模块 | 运行期 linklet 实例 | 编译期 provide/require，擦除 | 保持 MO8；不引入运行期模块表 |
| 展开器 | 一套 sets-of-scopes，4-pass module | 通用展开器 + 语言 binders | 保持；scheme 只加 binders/parse |
| 闭包转换 | Chez 或 jitify/BC | 目标在 `lang/scheme/free-vars` | 自己做，不能留给宿主 |
| 可变捕获变量 | Chez cp0 或 jitify box | `02` 的 `boxed?` | 自己在 scheme consumer 做 |
| 帧头 | SFP[0] 返回 + rp-header | SFP[0..2]，layout 指针 | 保持 3 字头 |
| 返回复位 | 调用者复位 SFP | 被调用 `SFP[2]` 复位 | 保持我们的 C4 |
| GC 信息 | 返回点 live mask | 帧级 layout，保守扫描 | 先保守；per-safepoint 是后续优化 |
| 对象 tag | Chez low-bit tag | 我们的 header/tag 方案 | 不混用 |
| 固定寄存器 | TC/SFP/AP/TRAP/CP/AC0… | SFP/AP/LIM/SLIM/SEG | v1 不新增，除非测量证明必要 |
| 动态调用 | closure + code pointer + argc | 目标在 slot，需 `i-call-indirect` | 新增 BIR 指令 |
| 非过程调用 | applicable struct/chaperone | v1 只允许 closure | 调用前检查，否则 trap |
| 多值/apply/变参 | 有 | T1 暂不做 | 保持单值、固定 arity |
| continuation mark | Racket 核心 | 我们明确不做 | 不引入 |
| 数值 | fixnum 溢出检查 | scheme 目标同样 | lower 插检查 + trap |
| 后端 | Chez 完整后端 | 我们自己的 BIR→RV64 | 共享现有后端 |

---

## 4. 当前 ABI 下必须先定的 decision

### D1. v1 不新增固定寄存器

建议：

- 继续保持 `sfp/ap/lim/slim/seg` 五个固定寄存器；
- `a0` 仍是单值返回（C9）；
- 动态调用目标放 BIR slot，backend 用现有 scratch 加载；
- 不引入 `%tc`：单实例单线程，运行时状态可放 module `data/bss`；
- 不引入 `%trap`：v1 的 GC/信号只在分配点/调用点/`resume` 检查；
- 不引入 `%cp`/`%ac0`：没有 `apply`/变参，arity 是编译期常量。

退出条件：如果后续实现 `apply`/变参/抢占信号，再单独引入 call/argc/trap 寄存器，
并从 `allocatable-registers` 中重新划分。不要提前占寄存器。

### D2. 动态调用用 `i-call-indirect`，不要塞进 `i-call`

当前 `i-call` 的目标是静态 `sym`。scheme 的 `#%app` 目标在 `rator` slot：

```text
i-call-indirect dst target-slot rands ret-id
i-tailcall-indirect target-slot rands ret-id
```

backend 展开顺序建议（必须写进 `13`/`15` 的 scheme 扩展）：

```text
1. 检查 target 是 closure（对象头 type code = closure）
   - 不是 -> trap(非过程调用)
2. rdesc = mem[target + 8]        ; closure.desc-ptr
   rn    = mem[rdesc + 24]        ; code-desc.n-param
   rentry= mem[rdesc + 0]
   rlay  = mem[rdesc + 16]
3. arity: N == rn，否则 trap
4. 栈检查: sfp + mysize + rsize <= slim
5. 建帧: new[0]=返回地址; new[1]=rlay; new[2]=sfp-seg
6. 参数从调用者 temp 槽复制到 new 的参数槽
7. sfp = new; jmp rentry
```

注意：

- 第 1 步不能省。动态类型下 `rator` 可能不是 closure；直接读 `+8` 会把任意对象
  当描述符，必须 trap。
- 第 2 步的 `code-desc` 偏移必须与 `13 §6.3` 的 48 字节布局一致。
- `N` 是编译期常量；v1 不需要 `%ac0`。
- 返回仍走 `C4`：被调用 `SFP[2]` 复位，调用者不做恢复。
- 尾调用在 `sfp` 原地重建；不要引入 Chez 的 caller-reset 变体。

### D3. 帧/GC 先保守，不引入 rp-header

建议 v1：

- 保持 `SFP[0..2]`；
- 保持 `layout` 帧级描述符；
- 真正启用 `ptr` 区（`layout.ptr-base/ptr-n`）；
- `value` 区在 prologue 填 `undefined`；
- `ptr` 区也必须初始化成 `undefined`（或由定值保证 safepoint 前无垃圾），
  不能留 0 被当作堆指针；
- GC 按帧级 layout 扫描，不区分“当前返回点已死”的槽。

这是保守但正确的。它会让死槽里的指针保活，空间效率低于 Chez；如果后续证明
retention 不可接受，再加：

```text
BIR 返回点/调用点 label -> live mask
layout 之外的 return-point descriptor
```

但这是 **T2 的优化**，不是 scheme 第一版的前置条件。

### D4. `i-safepoint` 是 BIR 标记，不是 native 指令

方案：

- `i-safepoint` 无 native 字节，只占 machine 位置；
- liveness 把它当普通位置；
- regalloc 保证 safepoint 处所有 `value`/`ptr` 活值有帧槽 home；
- 当前 `register-slot?` 只分配 raw 标量，`value` 天然在帧槽；未来若给 `ptr`
  分配寄存器，safepoint 前必须 `i-spill`；
- safepoint 位置：`#%app` 完成后、任何分配序列前、`i-resume`。
  scheme 的 box/closure 在被降成 `i-alloc` + store 之前，仍由 scheme select 保留
  对应的 safepoint 标记。

这样不需要 `%trap` 或轮询寄存器，也不会让 GC 看到寄存器里的 GC 根（M7）。

### D5. scheme 的 box/closure 必须在 lower 之前决定

因为我们的编译器就是全部后端，没有 Chez 可以“稍后处理”：

```text
parse → static → free-vars → boxed? → classify → lower
```

- `free-vars` 产出每个 `code-expr` 的 free list 与 `free-entry.mode`；
- `boxed? = captured? ∧ mutated?`（M8），不得扩大；
- `free-entry.mode = value | box` 由 free-vars 决定，lower 不得自行选择（05 §1.4）；
- closure 用 flat free list，顺序按声明/首次出现序，保证确定性（E2/S10）。

### D6. primitive 表要补“性质”，不能只有名字/arity

当前 `lang/rt/prims.rkt` 只有 `prim-names`/`prim-arity`。scheme 需要：

```text
name, arity, result kind,
pure?, allocates?, traps?, 
inline sequence / runtime entry
```

最低限度要能回答：

- 这个原语是否分配（safepoint）？
- 是否可能 trap（fixnum 溢出、除零、越界、非 pair）？
- 是否 pure（static 折叠白名单）？
- 是否要 inline（`car`/`cdr`/`fx+`）还是调用 runtime code？

建议放在 `lang/scheme/prims.rkt`，作为数据表；不要在每个 pass 里 `cond` 符号名。
这与 Racket 的 `known` 表思想一致，但只做我们需要的子集。

### D7. 左到右求值写进 scheme parse/lower 契约

Racket 专门有 `left-to-right` pass，因为宿主 Chez 不保证 Racket 的求值顺序。
我们自己的 lower 必须显式保证：

- `#%app`：rator 先于 rands，rands 从左到右；
- `set!`/`define-values`：RHS 顺序；
- `if` 只求值选中分支；
- `begin` 顺序。

在 scheme core-expr 里就把“求值顺序”固定下来，不要留给 backend。

### D8. 入口/初始化仍是 T3

Racket 的 linklet 实例化解决模块 init；我们没有运行期模块系统。
`bind-rt-entry` 目前是 rt 启动标记。scheme 接入前需要定：

- scheme 模块的顶层定义/表达式如何初始化；
- scheme 入口如何被 rt 运行时调用（或由 layout entry 直接进入）；
- 是否需要 `scheme.init` / 静态 `data` 初始化 / 初始化函数序列。

在定案前，**不要把“入口一定是 rt”写死进 `lang/scheme`**；入口解析留在 driver/layout。

---

## 5. 当前架构下的准备清单

### P0 · 共享契约（先做，不动 scheme 源码）

原则：**一个 backend，两个 lowerer，零 profile 分支。** 共享 BIR 只收 machine/ABI 指令；
`closure`/`box`/`capture`/`prompt` 这些语言语义在 `lang/scheme/select` 就降掉。

| # | 任务 | 落点 | 验收 |
|---|---|---|---|
| P0.1 | BIR 增加共享 ABI 指令 | `core/bir.rkt` | `i-call-indirect`/`i-tailcall-indirect`/`i-trap`/`i-safepoint`/`i-alloc`；不把 `i-closure`/`i-box`/`i-prompt` 放进共享 BIR |
| P0.2 | `i-call-indirect`/`i-tailcall-indirect` | `core/bir.rkt`、`core/verify.rkt` | 目标 slot；非闭包/arity trap 的 verify 前置条件 |
| P0.3 | liveness 的 use/def | `liveness/linearize.rkt` | 每条共享 ABI 指令都有 use/def，不能落到 `_` |
| P0.4 | backend 最小发射 | `backend/emit.rkt` | 非闭包 trap、arity trap、建帧、返回；无 `profile`/`lang` 参数 |
| P0.5 | `i-safepoint` | `core/bir.rkt`、liveness/regalloc 注释 | 无字节；位置稳定 |
| P0.6 | 三区 frame + 显式 class | `core/frame.rkt` | `layout-add-slot! #:class`；ptr 区可非 0 |
| P0.7 | driver profile 适配 | `driver/analyze-program.rkt`、`compile-image.rkt` | rt 走新骨架，结果不变；scheme 可注册 |
| P0.8 | 多 profile lower 合并 | `driver/compile-image.rkt` | rt + scheme 的 BIR 合并后 verify 通过 |
| P0.9 | 非过程/arity trap 的错误码 | `core/bir.rkt`、backend | 错误可定位；无 UB |
| P0.10 | `lang/scheme/select` 的降级契约 | `lang/scheme/*` | closure/box/capture/prompt 不进入 `machine-module` |

P0 完成时 `rt` 必须仍然 24/24 通过。

### P1 · scheme 前端

| # | 任务 | 落点 | 验收 |
|---|---|---|---|
| P1.1 | `core-expr.rkt` | `lang/scheme/core-expr.rkt` | module/code/app/if/set/box/closure/... |
| P1.2 | `names.rkt` | `lang/scheme/names.rkt` | hname 生成/解析，与 rt 同构 |
| P1.3 | `declare.rkt` | `lang/scheme/declare.rkt` | `#%define-values`、导出、module-symbol |
| P1.4 | `binders.rkt` | `lang/scheme/binders.rkt` | `lambda`/`#%define-values`/`set!` 的 scope |
| P1.5 | `parse.rkt` | `lang/scheme/parse.rkt` | 只解析 core form；不展开宏 |
| P1.6 | `static.rkt` | `lang/scheme/static.rkt` | 只做 01 §9.4 的静态变量 + 纯折叠 |
| P1.7 | `free-vars.rkt` | `lang/scheme/free-vars.rkt` | free list、`free-entry.mode`、boxed? |
| P1.8 | `classify.rkt` | `lang/scheme/classify.rkt` | raw/ptr/value；join 规则 |
| P1.9 | `prims.rkt` | `lang/scheme/prims.rkt` | 性质表：pure/alloc/trap/inline |
| P1.10 | `lower.rkt` | `lang/scheme/lower.rkt` | closure/box/alloc/indirect call → BIR |

P1 完成时，单模块 scheme 可以 lower 到 BIR，但还不要求 GC/QEMU。

### P2 · 运行时/控制

| # | 任务 | 依赖 | 验收 |
|---|---|---|---|
| P2.1 | allocator bump + slow path | P0.1, runtime | 最小 `cons` 可分配 |
| P2.2 | GC 扫描 `ptr`/`value` 区 | P0.6, P2.1 | 闭包/free 变量可保活 |
| P2.3 | closure 对象 + `i-closure` | P1.10 | 自由变量读取正确 |
| P2.4 | box 对象 + `i-box-*` | P1.7 | 捕获+set! 共享正确 |
| P2.5 | prompt/capture/resume | `04 §7` | 复制段链、零重定位 |
| P2.6 | fixnum 溢出/除零 trap | `06 §1.3` | 与 R16 一致 |
| P2.7 | scheme 入口/初始化 | T3 | 最小 scheme 程序 QEMU 输出 |

### P3 · 集成

| # | 任务 | 验收 |
|---|---|---|
| P3.1 | rt + scheme 混合程序 | runtime rt + scheme app 同镜像 |
| P3.2 | golden BIR | closure/box/call/continuation 的 BIR 快照 |
| P3.3 | golden native | 相同 BIR/BIR+layout ⇒ 相同字节（E2） |
| P3.4 | GC 压力测试 | 多次 GC 后闭包/box 仍正确 |
| P3.5 | 非过程/arity/越界错误 | trap 行为稳定、可定位 |

---

## 6. 必须先写下来的 ABI 条款

建议在 `04` 或新的 `16-scheme-abi.md` 中固定：

1. **动态调用序列**（§4 D2）与 trap 条件；
2. **closure 布局** `{header, desc-ptr, free...}` 与 `desc-ptr` 偏移；
3. **code-desc 偏移** `entry=0, frame-size=8, layout=16, n-param=24, flags=32, name=40`；
4. **free-entry.mode** 的 value/box 语义与 free list 顺序；
5. **`i-safepoint` 位置**与 `value`/`ptr` 活值在帧槽的要求；
6. **`ptr` 区初始化**：`undefined` 或严格定值，禁止 0 当堆指针；
7. **scheme 入口/初始化**（T3 定案后补）；
8. **非过程调用/arity/越界/溢出/除零的 trap 码**。

没有这些条款，scheme lower 会写出“能跑但 GC/错误行为不确定”的 BIR。

---

## 7. 建议的验收测试

| 测试 | 目的 |
|---|---|
| `scheme-call-indirect` | closure 调用、非闭包 trap、arity trap |
| `scheme-tailcall` | 尾递归 O(1)，不增长段 |
| `scheme-closure-free` | 自由变量按值/按 box 捕获 |
| `scheme-box-capture` | 捕获+`set!` 共享同一 box |
| `scheme-left-to-right` | rator/rands 求值顺序 |
| `scheme-fixnum-trap` | 溢出/除零 trap |
| `scheme-gc-frame` | `value`/`ptr` 区扫描，raw 不扫 |
| `scheme-continuation` | capture/resume 段复制、零重定位 |
| `scheme-mixed-rt` | rt runtime + scheme app 同镜像 |
| `scheme-golden-bir` | 闭包/box/call/continuation BIR 稳定 |

---

## 8. 结论

- **借 Chez 的形状**：堆上分段栈、SFP 帧、跳转调用/返回、进入函数栈检查、
  调用者建帧、固定寄存器角色、对象头/tag 的思想。
- **不借 Chez 的实现**：rp-header 的返回点 GC 位图、TC/TRAP/CP/AC 寄存器、
  Chez 对象 tag、Chez continuation/closures 记录、Chez 的 caller-reset 细节。
- **借 Racket 的分层思想**：语义层在低 IR 之前；primitive 性质表；flat closure；
  捕获+可变变量装箱；左到右求值显式化。
- **不借 Racket 的运行时**：linklet 实例化、known 跨模块优化、applicable struct、
  continuation mark、JIT/解释器双路径。

当前架构下最优先的准备不是写 `lang/scheme`，而是把 **P0 共享契约** 做完：

> BIR 指令联合体 + `i-call-indirect` + `i-safepoint` + `ptr` 区 + driver profile 适配。

这五件事完成后，`scheme` 才是“新的语言消费者”；否则会变成在 `driver`/`backend`
里到处打语言补丁。
