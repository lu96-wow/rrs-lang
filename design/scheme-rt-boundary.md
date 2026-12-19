# scheme ↔ rt 边界与 scheme 侧架构

> 状态：**compiler-managed scheme→rt direct boundary 已实现**（core
> `boundary-call` + rt 源码 `boundary-export` 直接调用 + `rt-abi-export` +
> per-call `boundary-state` + `x22 ctx`）；rt `scheme.gc/gc-collect-boundary`
> 已承担 scheme alloc slow path
> 与显式 may-gc 边界调用；**独立 world-artifact + section 表/linker + 编译器生成
> rt `__init`/`init-desc` + 双世界 rt init/entry dispatch 已实现**；
> world-artifact 文件序列化/读回、独立 `compiler/link.rkt` CLI 与 section-aware
> relaxation、固定单栈 A/B 栈块与有界帧切片 snapshot 已实现；多逻辑进程调度与
> 整栈（非有界）snapshot 等后续演进尚未实现。
>
> 第一版机器/栈/GC 冻结以 `scheme-v1.md` 为准；本文记录当前代码架构与
> scheme↔rt 交互契约，旧 RB1 `boundary-args`/通用 trampoline 方案已退役。

---

## 0. 职责边界

| 层 | scheme 编译/运行时侧 | rt runtime kernel |
|---|---|---|
| 值/对象 | tagged value、tag 检查、闭包/box/控制对象布局与字段 store | 只把对象头/字段当 raw word 扫描，不构造 scheme 对象 |
| 分配 fast path | inline bump `ap+size <= lim`（x26/x25） | semispace 管理、GC 后发布新 `ap/lim` |
| GC | 发射 `frame-layout`/`live-map`/`code-map`/global roots；safepoint 约束 | `gc-collect-stack`：relocate/Cheney、栈/对象/根扫描、semispace flip |
| 栈 | 16B 帧、caller 建帧、SFP/seg/slim 语义、固定单栈 A/B 可搬移栈块 | raw 初始化/栈段/arena 辅助（`world_init.rt` 初始化栈块/堆/context） |
| 控制 | prompt/winder/mark/continuation 对象与语义、有界帧切片 snapshot | `gc.rt` 精确扫描 continuation/snapshot 帧区并随 GC 更新 stack/owner |
| boot/link | 发射元数据、globals/roots、scheme boot stub | runtime init、raw world state |

约束：
- 调用方向只有 `scheme -> rt`；rt 不回调 scheme，不接收 scheme 回调；
- 边界只传 raw 标量/地址，不把 tagged `value` 作为 typed 参数/返回值；
- rt 不长期持有 scheme 栈/堆指针；may-gc 入口只通过隐藏 `boundary-state*`
  读取当前调用的 live-map 与 saved scheme 状态；
- rt 帧与 rt 栈是 no-scan，不进入 scheme GC 根；
- 所有阶段数据可打印 s-exp，顺序确定。

---

## 1. scheme 侧代码架构

### 1.1 前端流水线

```text
.scm source
  -> shared reader + scheme policy (quote 开启)
  -> macro 前端 (shared module-graph/expand-program)
  -> lang/scheme/declare.rkt    module -> scheme-declarations
  -> lang/scheme/parse.rkt      declarations -> raw scheme-module AST
  -> lang/scheme/closure.rkt    free vars / capture / boxed? / lambda table
  -> lang/scheme/lower.rkt      AST -> core-module (scheme fun/槽/safepoint)
  -> core backend               verify/dce/.../frame/emit/relax
  -> scheme-driver.rkt          组合 rt world + scheme world -> flat image
```

### 1.2 `compiler/lang/scheme/` 文件职责

| 文件 | 职责 |
|---|---|
| `api.rkt` | scheme 语言门面，重导出全部前端/分析 API |
| `reader.rkt` + `reader/{datum,syntax,module,loader,error}.rkt` | 独立 scheme 后端 reader：词法/datum/quote policy、module 规范化、默认语法模块注入与依赖加载（不共享 rt reader 核心） |
| `datum.rkt` | declarations / raw AST / analysis 的可打印数据形状 |
| `names.rkt` | binding payload、tagged immediate、原语表、control 原语谓词 |
| `objects.rkt` | 对象 type code、header 编码、closure/box/控制对象尺寸与字段偏移 |
| `declare.rkt` | 顶层 `#%define-values`/provide 收集、letrec 名字绑定 |
| `parse.rkt` | scope 解析、局部键分配、core forms、boundary import/prim 解析 |
| `closure.rkt` | lambda 自由键顺序、boxed?、closure 代码 label 表 |
| `lower.rkt` | 表达式/函数/模块 lowering 编排 |
| `lower/state.rkt` | lstate、vreg/slot/block、safepoint/alloc、env/box/操作数 helper |
| `lower/expr.rkt` | 表达式分派、调用、闭包、let/beta |
| `lower/function.rkt` | 模块函数、closure、case-clause 函数 lowering |
| `lower/boundary.rkt` | boundary import 参数/结果转换与 `boundary-call` 发射 |
| `lower/prim.rkt` | 原语分派与 box/apply 等值原语 |
| `lower/constant.rkt` | quoted/字面量常量收集与 GC-safe 物化 |
| `lower/symbol.rkt` | symbol intern 与 symbol 原语 |
| `lower/object.rkt` | pair/vector/string/bytevector/record 与 runtime 调用 |
| `lower/number.rkt` | fixnum/bignum 字面量、精确整数算术/比较/安全 `fx*` |
| `lower/hash.rkt` | hash 表构造/查询/更新/扩容与 equal?/eqv? |
| `lower/control.rkt` | prompt/abort/composable/call-cc/call-ec、marks/winders 与控制转移 |
| `program.rkt` | 多 runtime module 拓扑分析 / import 投影 / core 合并 / entry 选择（见 `scheme-modules.md`） |
| `errors.rkt` | scheme pass 诊断异常边界 |
| `frontend.rkt` | declare→parse→lower facade |

### 1.3 `compiler/core/` 中的 scheme 切面

| 文件 | 职责 |
|---|---|
| `boundary.rkt` | boundary manifest、`boundary-state`/`world-context` 偏移、`rt-abi-export` 生成与校验、flags/sig 校验 |
| `emit/boundary.rkt` | compiler-managed direct boundary 汇编序列；被 `boundary-call` 与 alloc slow path 复用 |
| `scheme-live-map.rkt` | 槽级 liveness、per-safepoint/return-point live-map、code-desc 数据 |
| `world.rkt` | printable `world-artifact` / `section` 数据形状 |
| `linker.rkt` | section 表校验、代码连续 relaxation、数据/代码分段 place、组合独立 world artifact |
| `world-init.rkt` | 生成 rt `__init`（调用 rt/scheme world init 后 entry dispatch）与 raw `init-desc` 字表 |
| `scheme-boot.rkt` | 最小 boot：从 `init-desc` 取 ctx/rt-stack/arena 并跳 `__init`；boot-owned 数据 section 与 UART 报告 |
| `emit/scheme.rkt` | scheme alloc slow path 接线、state-get、snapshot/resume/abort、trap helper |
| `emit/scheme-app.rkt` | 动态 closure/case-lambda `app`/`app-list` 与 TCO 展开 |
| `emit/scheme-data.rkt` | frame-layout/live-map/code-desc/code-map/global-roots rodata |
| `schema.rkt` / `verify.rkt` | `alloc`、`state-get`、`boundary-call` 的角色与形状校验 |
| `liveness.rkt` | 把 `boundary-call` 视为 call barrier（home-slot 保证与调用返回 live 集） |

### 1.4 `compiler/scheme-driver.rkt`

1. 编译 scheme 源到 `scheme-core`；
2. 单独编译 rt runtime world 为多模块 rt program，得到编译结果（core/
   final-module/ frame-map/ sections/ code-items）并按 runtime sources 文本缓存，
   避免重复编译；
3. 从 rt final module + frame-map 生成可打印 `rt-abi-export` 表，并用 scheme
   侧 `boundary-entry` manifest 校验；
4. scheme backend 以 `#:boundary-abi` 消费外部导出表，独立 emit scheme world；
5. rt/scheme 各自生成 printable `world-artifact`（独立 `section` 表）；
   `world.rkt` 支持 artifact 文件读写与校验，`compiler/link.rkt` 可读取独立
   `.world` 文件离线组合；`link-world-artifacts` 校验 section 名/顺序，强制
   `boot` section 位于最前，按 section align 摆放 code/data 各段（code 段用
   section-aware relaxation 计入段间对齐填充），交给 RISC-V backend
   layout/encode，输出带命名段表的 image。section 表与符号布局确定、可打印；
6. 生成 `boundary-rodata` 中的 raw `init-desc` 字表（标签相对偏移）；编译器
   生成 `__init` 代码：按普通 rt ABI 调 `runtime/scheme/world_init.rt` 的
   `rt-world-init(ctx, desc)` / `scheme-world-init(ctx, desc)`，再按
   `init-desc.entry-world` 恢复 scheme 或 rt 固定寄存器并跳到 entry。

---

## 2. raw 状态块与寄存器

### 2.1 固定角色寄存器

| 寄存器 | 角色 |
|---|---|
| `x22 ctx` | 当前 per-process `world-context` 指针（不参与普通分配） |
| `x23 seg` | 当前世界栈基址 |
| `x24 slim` | 当前世界栈上限 |
| `x27 sfp` | 当前帧指针 |
| `x25 seg-lim` | scheme 世界为 heap lim；rt 世界为 arena lim |
| `x26 seg-ap` | scheme 世界为 heap ap；rt 世界为 arena ap |
| `x10 rv` | raw 返回值 |

### 2.2 `world-context`（独立 192B，per-process）

偏移冻结（`compiler/core/boundary.rkt` ↔ `runtime/scheme/abi.rt`）：

```text
+0   scheme-seg        +8   scheme-slim       +16  scheme-sfp
+24  scheme-heap-lim   +32  scheme-heap-ap    +40  scheme-live-map (retired; 0)
+48  rt-seg            +56  rt-slim           +64  rt-sfp
+72  rt-arena-lim      +80  rt-arena-ap
+88  scheme-snapshot-base (reuses retired scheme-resume slot)  +96 rt-entry (retired)  +104 rt-rv (retired)
+112 argc (retired)    +120 flags (retired)   +128 rt-desc (retired)
+136 scheme-code-map   +144 scheme-underflow-entry
+152 scheme-global-roots +160 scheme-runtime-state
+168/+176/+184 reserved
```

职责：per-process 的状态/GC 元数据上下文与两世界固定寄存器切换现场。
它不是参数 mailbox，也不保存 per-call live-map/scheme 状态。当前代码通过
`x22 ctx` 访问；boundary-state+8 保存/恢复 `x22`，边界汇编不直接引用静态
`world-context` label。

### 2.3 `boundary-state`（每次调用 64B，frame-local）

由 scheme lowering 在 caller frame 中为每个 `boundary-call` 点静态分配一个 raw
槽；生命周期等于 scheme 激活，无堆分配/释放，不跨递归或逻辑进程共享。

```text
+0   live-map            (may-gc? 写入；leaf 跳过)
+8   ctx                 (保存 x22)
+16  scheme-seg          +24 scheme-slim       +32 scheme-sfp
+40  scheme-heap-lim     +48 scheme-heap-ap
+56  reserved = 0
```

scheme 编译器把 state 地址写入 rt callee frame 的最后一个隐藏 raw 8B 参数槽。
rt side 常量在 `runtime/scheme/abi.rt`：`bs-live-map` … `bs-size`。

### 2.4 `runtime-state`（rt 私有 64B）

```text
+0 heap-from  +8 heap-from-end  +16 heap-to  +24 heap-to-end
+32 snapshot-arena-ap          +40 snapshot-arena-lim
+48 gc-alloc  +56 snapshot-free-list
```

scheme 编译期不解释这些字段；rt GC 通过 `ctx.scheme-runtime-state` 访问。
boot 当前把 `+32/+40` 指向 scheme snapshot arena（有界 continuation snapshot
分配/上限），`+56` 为 GC sweep 重建的 free-list head；snapshot arena base 存在
`world-context+88`（复用退役 `scheme-resume` 槽，0 表示 legacy RB1 禁用 sweep）；
legacy `scheme-seg-ap/lim` data 变量保留但不再用于 scheme 调用栈。

### 2.5 `init-desc`（`boundary-rodata` 中 176B raw 字表）

字段顺序与 `compiler/core/boundary.rkt` / `runtime/scheme/abi.rt` 的
`idesc-*` 一致；所有指针字段为相对 `init-desc` 基址的标签相对偏移（不依赖
镜像加载基址）：

```text
+0   entry-world (0=scheme, 1=rt)   +8   entry-label offset
+16  context                         +24  scheme-runtime-state
+32  scheme-code-map                 +40  scheme-underflow-entry
+48  scheme-global-roots             +56  scheme-seg-arena
+64  scheme-seg-arena-end            +72  scheme-heap-a
+80  scheme-heap-a-end               +88  scheme-heap-b
+96  scheme-heap-b-end               +104 scheme-halt
+112 rt-stack                        +120 rt-stack-end
+128 rt-arena                        +136 rt-arena-end
+144 scheme-seg-ap cell              +152 scheme-seg-lim cell
+160 scheme-snapshot-arena          +168 scheme-snapshot-arena-end
```

`__init` 的临时调用帧放在 `rt-stack+128`（`rt-world-init` 会初始化
`rt-stack+64` 的 top-level fake frame，因此不能把 `__init` 调用帧放在那里）。

---

## 3. 边界声明与 ABI 元数据

### 3.1 scheme 侧 `boundary-entry` manifest 与源码规范化

rt 模块通过源码级模块形式声明边界导出：

```scheme
(define (inc (s64 x)) s64 (return (+ x 1)))
(boundary-export inc (fixnum) fixnum (leaf))
(provide inc)
```

- `(boundary-export <local-fn> (<param-kind> ...) <ret-kind> [(<flags> ...)])`
  只接受当前模块的本地函数；
- 编译器校验 arity、参数/结果 kind、flags，并把它投影为可打印的
  `boundary-entry` manifest 和 `rt-declarations.boundaries`；
- 规范化后的 rt 函数可以省略隐藏尾参 `(b64 bstate)`；declare 会自动补隐藏
  b64 formal，parse 在该函数作用域内隐式绑定 `bstate`；legacy 显式写 hidden
  `bstate` 的 rt 函数仍兼容；
- scheme `require` rt 模块时，只有带 `boundary-export` 的导出会被投影为
  scheme value import；scheme 源码直接调用该名字，例如 `(inc 41)`，parse
  生成内部 `s-boundary`，lower 自动发 `boundary-call`。`%rt-call` 和
  driver `#:boundaries` 兼容入口已删除；
- `runtime/scheme/*.rt` 自身也带 `boundary-export` 声明，统一前端 rt-first
  分析后把全部内置 manifest 自动投影给 scheme lowering；旧的静态
  `runtime-boundaries.rkt` 已删除；
- 所有 boundary-exported 函数在源码中都省略 hidden `bstate` formal，
  编译器统一注入并在函数作用域绑定 `bstate`；rt 内部调用自动转发 caller
  `bstate`（无则传 0）。

内部 `boundary-entry` 数据形状：

```scheme
(boundary-entry
  (name rt.demo/inc)               ; module/fn -> core label (rt.demo inc)
  (params (fixnum boolean raw addr ...))
  (ret fixnum | boolean | raw | addr | void)
  (flags (leaf | may-gc?)))
```

- 名称最后 `/` 分隔模块路径与函数名；
- 类型转换由 scheme lowering 完成：`fixnum` tagged<->raw64、`boolean`
  #f/#t<->raw0/1、`raw`/`addr` 原样 8B word、`void` 仅结果；
- flags：`leaf` 不写 boundary-state+0；`may-gc?` 写入当前 return-point
  live-map；默认（空 flags）按 `may-gc?` 处理；二者不可同时出现；
- 未知类型、未知 flag、标志冲突、缺省 manifest 均在编译期诊断。

### 3.2 `rt-abi-export` 编译期导出

rt final module + frame-map 为每个非 scheme rt 函数生成：

```scheme
(rt-abi-export
  (name rt.demo/inc)
  (label (rt.demo inc))
  (frame-size <bytes>)
  (params ((param (offset <off>) (kind raw) (width <w>)) ...))
  (ret (ret (kind raw|void) (width <w>)))
  (flags (leaf | may-gc?)))
```

- 由 rt frame-layout 确定性生成；无运行期 descriptor 表/解析器；
- `validate-boundary-entries` 校验：入口存在、label 一致、参数个数等于
  user params + 1 hidden，最后一个 rt 参数必须是 `raw` 8B hidden
  `boundary-state*`，fixnum 参数/结果必须是 8B 槽；
- emitter 优先消费外部 `rt-abi-export`；若同模块 `code-info` 也有该目标则校验
  两者一致；`scheme.gc/gc-collect-boundary` 有冻结的 intrinsic 导出用于单测。

---

## 4. compiler-managed direct boundary 调用协议

core IR：

```scheme
(boundary-call dst (c <rt-entry-label>) sig flags state arg ... ret-label)
```

`dst` 为 `#f`/槽/vreg；`sig` 是 raw 形状列表 `(raw 8)`；`state` 必须是 scheme
frame 的 raw slot；最后参数是 scheme return-point label。

emit 序列（`compiler/core/emit/boundary.rkt`）：

```text
仍在 scheme 世界:
  1. 在固定 rt-stack+64 写 rt 帧头:
       SFP[0] = scheme ret-label
       SFP[1] = 0 (no-scan)
       SFP[2] = 0 (parent offset)
  2. lower 已把 scheme 实参转换成 raw；按 rt callee param offset/width 直接
     写 rt frame 参数槽
  3. 填 per-call boundary-state:
       +8  = x22 ctx
       +16/+24/+32/+40/+48 = 当前 scheme seg/slim/sfp/heap-lim/heap-ap
       +0  = live-map (仅 may-gc?)
       +56 = 0
     将 state 地址写入 rt frame 最后一个隐藏 raw 8B 参数槽
  4. 从 state+8 取 ctx；装入 rt x23..x27 <- ctx.rt-*（含 rt-seg/slim/sfp/
     arena-lim/arena-ap）
  5. 检查 rt-sfp + rt-frame-size <= rt-slim，失败跳 stack-fault
  6. j <rt-entry-label>

rt 正常返回序列（普通 rt ABI）:
  jr SFP[0] -> 直接落到 scheme ret-label，x10 = raw rv

scheme ret-label:
  7. 从固定 rt 入口帧 (rt-stack+64) 的隐藏参数槽取回 boundary-state 指针
  8. 经 state.ctx 把 rt arena lim/ap 写回 ctx.rt-*；恢复 x22 <- state+8；
     从 state 恢复 scheme x23..x27
  9. 按签名把 x10 raw rv 写入 dst / lower 层转换回 tagged value 后继续
```

要点：
- 无 `boundary-args` mailbox、无运行期 descriptor/trampoline、无固定参数个数上限；
- 每个调用点独立 `boundary-state`；不写 `world-context.scheme-live-map`，不把
  per-call 状态放全局；
- rt 入口统一带 hidden trailing raw 8B `boundary-state*` 参数；
- rt 帧是 no-scan；可能触发 GC 的入口必须是 may-gc? 且在 safepoint 调用；
- 当前 rt 固定用 `rt-stack+64` 作为每次边界入口帧，因此 `ctx.rt-sfp` 保持
  固定入口位置；后续独立 rt 栈/更复杂调用需扩展该保存/恢复协议。

---

## 5. GC 与 alloc slow path 交互

### 5.1 `scheme.gc/gc-collect-boundary`

签名 `(define (gc-collect-boundary (b64 bstate)) void)`，无用户参数，只有
hidden trailing `bstate`；rt manifest 侧为 `scheme.gc/gc-collect-boundary`
（`scheme.gc` 模块的 core label `(scheme.gc gc-collect-boundary)`）。

流程：

1. 从 `bstate+bs-ctx` 得 ctx，再读 ctx 的 `scheme-runtime-state`/code-map/
   underflow-entry/global-roots；
2. 读 `boundary-state` 的 live-map、saved seg/sfp；
3. 调 `gc-collect-stack(ctx, state, seg, sfp, lm, code-map, underflow,
   global-roots)`：扫描活动栈帧、全局根、semispace Cheney copy/flip；
4. 把新的 `ctx.scheme-heap-lim/ap` 写回 `boundary-state+40/+48`；
5. 返回 scheme 边界 ret-label 后，scheme 恢复 `x25/x26` 为 GC 后的新
   to-space `lim/ap`。

`boundary-state+0` 写入的是 return-point live-map；当前 activity 顶层帧在
GC 前尚未把结果写入 dst，因此按 return-point 的“跨调用 live 槽”扫描是正确的。

### 5.2 alloc slow path

- lower 为 scheme 函数分配一个函数级 raw `alloc-boundary-state` 槽（顺序慢路径
  复用，无堆分配）；
- `alloc` IR：`(alloc dst size type flags state)`；fast path 只做 `ap+size <= lim`
  bump；
- slow path 复用 `emit-boundary-call-sequence` 调
  `scheme.gc/gc-collect-boundary`，flags `(may-gc?)`，live-map 取前导
  safepoint；
- GC 返回后重试一次；仍放不下跳 `scheme-trap`（当前输出 `TRAP`；独立
  `GC OVERFLOW` 诊断文案尚未实现，见 `scheme-v1.md` §5）。

---

## 6. rt runtime sources 组织

### 6.1 默认 scheme 镜像 rt world

`compiler/scheme-driver.rkt` 默认加入：

```text
runtime/rt/mem.rt       raw memcpy/memset/memmove/memcmp
runtime/rt/rt.rt        最小 rt runtime（put-char/exit/underflow）
runtime/rt/object.rt    对象头 raw 编解码（type code 为零参宏常量）
runtime/scheme/abi.rt   world-context/boundary-state/runtime-state 偏移常量（零参宏）+ ptr helpers
runtime/scheme/meta.rt  live-map/frame-layout/code-map/global-roots/segment 偏移（纯编译期宏模块）
runtime/scheme/trap.rt  TRAP 诊断停机
runtime/scheme/gc.rt    精确 copying GC core + gc-collect-boundary
runtime/scheme/objects.rt / numbers.rt / hash.rt  对象/整数/hash runtime（内部 immediate 常量为零参宏）
runtime/scheme/world_init.rt  rt-world-init / scheme-world-init（raw 双世界初始化）
```

有运行时定义的模块经普通 rt 多模块编译（`analyze-rt-runtime-program`）得到
rt world；纯宏模块（如 `scheme.meta`）只参与宏展开，不进入 runtime module 集。
不引入 rt 流水线特判。

### 6.2 RB1 独立运行时模块

`runtime/scheme/{context,init,alloc,segment}.rt` 是 RB1 独立 rt-only 验证模块，
由 `runtime-rt-qemu-test.rkt` / `runtime-rt-stress-qemu-test.rkt` 使用；它们不在
默认 scheme 镜像 rt world 中。正式 `__init` 使用的 `scheme.world-init` 位于
`runtime/scheme/world_init.rt`（默认 rt world 成员）。

---

## 7. 尚未完成与演进方向

- 多逻辑进程/线程模型：以 `x22 ctx`、per-process 栈/堆/context 和 per-call
  `boundary-state` 为基础接入调度与上下文切换；
- 固定单栈 A/B 栈块与 `STACK OVERFLOW` 停机已实现；RB1 分段栈 arena 仅保留在
  独立 rt-only 测试模块中；
- snapshot 池化/压缩、整栈（非有界）continuation 等控制演进（有界
  capture/resume/abort 与 snapshot GC sweep/free-list 回收已实现）；
- 异常协议、I/O/打印/REPL、标准库与更多对象/数值 API 扩展。

---

## 8. 当前不变量

| ID | 不变量 |
|---|---|
| SB1 | 跨世界只允许 `scheme -> rt`；rt 不回调 scheme |
| SB2 | rt 不构造 scheme 对象，不长期持有 scheme 栈/堆指针；边界只传 raw 标量/地址 |
| SB3 | `world-context` 独立 192B，仅 per-process 状态/GC 元数据；通过 `x22 ctx` 访问 |
| SB4 | 每次边界调用使用 caller frame 内独立 64B `boundary-state`；rt 入口末尾统一 hidden raw 8B 参数 |
| SB5 | 边界 ABI 由编译期 `rt-abi-export` + `boundary-entry` manifest 决定；无运行期 descriptor/trampoline |
| SB6 | may-gc 边界必须在 safepoint；GC 通过 hidden `boundary-state*` 读取 live-map/ctx/saved 状态，并写回新的 heap lim/ap |
| SB7 | alloc slow path 与显式 GC 共用 `scheme.gc/gc-collect-boundary`；scheme 不生成 inline asm GC |
| SB8 | 所有阶段数据可打印 s-exp、顺序确定；rt world 产物只按 runtime sources 确定性缓存 |
| SB9 | rt/scheme 分别产出可落盘 world-artifact；linker 以确定性 section 表组合，section 独立成段、不重叠；relaxation 计入 section align 间距 |
| SB10 | `init-desc` 指针字段为相对偏移，不依赖镜像加载基址；`__init` 走普通 rt ABI 调双世界 init 后从 `init-desc` dispatch |
