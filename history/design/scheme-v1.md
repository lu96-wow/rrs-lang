# scheme v1 第一版冻结设计：独立编译、段边界、固定栈与有界延续帧切片

> 状态：第一版设计冻结 + **compiler-managed scheme→rt 边界、独立 world/section
> linker、`__init`/`init-desc` 与有界 continuation capture/resume/abort 已落地**
> （`boundary-call` + `boundary-state` + `x22 ctx` + rt frame-layout 直建帧；
> 见 §3.5；
> `world-artifact`/`linker.rkt` 与 `world-init.rkt` 实现 §1–§2 的首版）。
> 其余实现阶段按本文与既有 ABI/GR 文档同步推进。
> 本文收敛 `scheme-rt-boundary.md`、`scheme-runtime.md`、`scheme-control.md`、
> `scheme-gc.md`、`scheme-abi.md`、`scheme-overall.md` 中仍属“规划/候选”的
> 部分，给出**第一版可落地的唯一选择**：优先正确性、边界清晰与实现简单，
> 不追求首版性能最优。
>
> 核心思想不变：
> - scheme 是独立 language consumer，rt 是 raw runtime kernel；
> - 只允许 `scheme -> rt` 单向跨世界调用；
> - 精确 GC、精确 live-map、可打印 s-exp、确定性输出；
> - Racket 风格有界 continuation 为基础控制模型；
> - v1 冻结时只做 fixnum、固定 arity、单值；后续已落地任意精度整数、variadic/rest
>   formals、`case-lambda`（type 18 closure + `case-desc`，含 fixed/rest clause）、
>   `apply`、一等 primitive/continuation apply 与 TCO；多值/关键字/optional 仍延后。
>
> 冲突处理：v1 实现以本文冻结的机器布局/流程为准；其余文档中关于多段栈切分、
> 段链冻结、未收紧 corruption 策略等描述在 v1 中视为“后续演进”。

---

## 0. 第一版冻结结论

| 主题 | v1 决定 |
|---|---|
| 两个世界编译 | **分别编译，再组合**；rt world 走现有 rt 流水线，scheme world 走 scheme 流水线；首版不合并到同一段 |
| init | **init 本身是 rt 函数**；boot 进入编译器生成的 rt `__init`，它调用 `rt-world-init` 与 `scheme-world-init`，再由编译器生成的 entry dispatch 选择跳转 rt 或 scheme entry |
| 段 | 每个逻辑部分独立 section：rt 栈/arena、scheme 栈/heap/snapshot、rodata、globals、`world-context`、`boundary-args`、`boundary-rodata`；组合到同一段只作为后续优化 |
| `world-context` | 独立段，固定偏移 raw 表；最终 v1 大小 192B（保留 RB1 前 128B 前缀，尾部追加边界/GC 元数据指针）；**职责是保存两世界 `x23..x27` 状态与 GC 元数据指针，不是参数 mailbox** |
| raw 参数 | **compiler-managed direct boundary**：scheme 编译器按 rt `frame-layout` 直接建 rt 帧并写参数槽，不再使用 `boundary-args`/运行期 entry-desc/trampoline；`boundary-args`/`argc`/`scheme-resume`/`rt-rv` 字段退役（保留偏移兼容） |
| 活动栈 | rt 与 scheme 各自一条**固定大小单栈**；scheme 单栈由两个固定大小的可搬移栈块（A/B，默认每块 128 KiB）组成，GC 按 Chez `copy_stack` 模型整块搬移帧区；保留 64B header 与 `seg/slim/sfp`，不分配新段、不切分旧段 |
| 栈溢出 | 固定栈检查失败 → 打印 `STACK OVERFLOW` 信息并停机；v1 不做 split/扩容 |
| continuation 捕获 | **有界帧切片捕获 + 指令偏移**：从目标 prompt 所属完整栈帧边界 `off=prompt.sfp-off` 到 `top-end` 复制帧区到 snapshot stack-block；帧是最小数据单位；snapshot 只读，位于固定 immobile snapshot arena，GC 原地扫描并更新 live 槽内堆指针与 owner |
| continuation 恢复 | 把 snapshot `[off, top-end)` 原样复制回固定活动栈同偏移区（低地址外层帧保留，帧内偏移零重定位），恢复 `sfp=base+top-off`/resume 指令点/控制状态；multi-shot/re-entrant 复用只读 snapshot |
| composable 组合 | 应用 composable continuation 时先用同一有界帧切片机制保存当前调用者继续点，再恢复目标 snapshot；目标边界返回时恢复到调用者继续点 |
| snapshot 存储 | 固定 immobile snapshot arena 内的 stack-block；分配优先复用 GC 回收的 free-list（first-fit + 按需切分），否则 bump `ap`；GC mark/sweep 回收不可达 block 并更新 continuation.stack/owner；真正耗尽时打印 `SNAPSHOT OVERFLOW` 停机 |
| GC | 固定双 semispace、精确 STW Cheney copying；首版默认每半空间 64 KiB；活动栈块随 GC 在 A/B 间搬移，帧内只用 seg-relative 链接；为后续分代 GC/可搬移函数帧保留模型；堆不足打印 `GC OVERFLOW`/进入 trap；v1 不做分代/弱引用 |
| 指针判定 | 严格精确：value 槽 tag `000` 只允许指向 from-space 或 to-space；`101..111` trap；ptr 槽必须合法；raw 不扫；tag `100` 为合法 foreign pointer 不追踪 |
| record | 内置 type 12 与用户 `define-struct` 类型码（32 起，编译期确定性分配）都按全 value 字段扫描；v1 不需要运行时 type-desc 表 |
| 常量/全局 | `quote` 复合常量与模块非字面量初值由编译器生成 scheme 初始化函数在 scheme world 构造；每模块 `(<path> #%module-init)` 由 `__scheme-start` 按 provider-first 调用；所有 global 槽初始为 `undefined` immediate；隐藏常量 globals 进入 global-roots；rt 不构造 scheme 对象 |
| trap/error | v1 fallback：无匹配 prompt 的错误/栈/堆/GC/snapshot overflow 打印固定诊断并停机；后续 prelude 再扩展 error 对象协议 |
| 尾调用优化 | ABI 保留 TCO 语义；已实现 direct `tailcall`、动态 `tailcall-app` 与 `tailcall-app-list`；固定栈下深非尾递归仍可能触发 overflow 停机 |
| 首版不做 | 多值、flonum/ratio/complex、FFI、线程、分代 GC、snapshot 池化/压缩、多段栈 split；primitive 一等值/continuation apply、TCO、snapshot 回收/free-list 已作为后续扩展落地 |

---

## 1. 段/section 模型

第一版不把各部分压进同一个 data 段。编译器/linker 输出一张确定性 section 表；
每个 section 有独立 base/limit/align，首版按表顺序放置并互不合并，后续可把相邻
section 合并作为优化而不改变 ABI。

| section | 内容 | 备注 |
|---|---|---|
| `boot` | boot 入口 asm、`__init` 入口、entry dispatch | 最小 raw 启动 |
| `rt-text` | rt 编译器产物 | 现有 rt 流水线 |
| `rt-data` / `rt-bss` | rt 模块 globals/数据 | 无 GC |
| `rt-runtime-state` | raw `runtime-state`（semispace extent、snapshot arena ap/lim/free-list、gc-alloc） | §3.3 |
| `rt-stack` | rt 固定栈段：64B header + 帧区 | 默认 64 KiB |
| `rt-arena` | rt raw bump arena（`x25/x26`） | 供 rt helper 需要时使用；溢出停机 |
| `scheme-text` | scheme 函数代码 | 16B 帧 |
| `scheme-rodata` | `frame-layout`/`live-map`/`code-desc`/`scheme-code-map`/type 描述/entry 表 | immutable |
| `scheme-data` | scheme globals（含隐藏常量 globals、control globals）、`scheme-global-roots` | value 槽 |
| `scheme-stack` | scheme 固定单栈的两个可搬移块 A/B：每块 64B header + 帧区 | 默认每块 128 KiB |
| `scheme-heap-a` | semispace A | 默认 64 KiB |
| `scheme-heap-b` | semispace B | 默认 64 KiB |
| `scheme-snapshot-arena` | 有界帧切片 snapshot stack-block 空间 | 默认 256 KiB；immobile、GC mark/sweep 回收不可达块到 free-list |
| `world-context` | 独立 raw context 块（192B） | §3.1 |
| `boundary-args` | 固定 raw 参数区（16×8B） | v1 首版布局保留兼容，**编译器不再使用**（direct boundary 取代） |
| `boundary-rodata` | `runtime-entry-desc` 表、`init-desc`、区域/标签地址表 | 只读 |

对齐规则：
- `world-context`、`boundary-args`、栈、heap、snapshot arena：16B 对齐；
- `scheme-rodata`、`scheme-data`、`rt-data`：8B 对齐；
- section 大小在链接期确定性计算；所有 descriptor 内引用使用标签相对偏移或
  linker 解析的标签地址，不依赖镜像加载基址。

默认常量（编译期/link 参数可覆盖，但同一镜像内固定）：

```text
rt-stack-size              = 65536   ; 64 KiB
rt-arena-size              = 65536   ; 64 KiB
scheme-stack-size          = 131072  ; 每块 128 KiB，A/B 两块
scheme-snapshot-arena-size = 262144  ; 256 KiB（stack-block 空间）
scheme-semispace-size      = 65536   ; 每半空间 64 KiB
```

第一版不提供自动扩容；任何固定区耗尽都走 fatal 诊断停机。

---

## 2. 独立编译、组合与 init/entry

### 2.1 独立编译产物

rt world 与 scheme world 各自编译，不共享前端、不共享 core-module 合并前的
类型环境。首版组合器消费两个世界的可打印最终产物：

```scheme
(world-artifact
  (world rt | scheme)
  (sections ((name kind align size) ...))
  (symbols ((label section kind) ...))
  (code ((section label asm-items) ...))
  (data ((section label data-items) ...))
  (entries ((name label frame-desc raw-abi) ...))    ; rt world 导出 raw entries
  (externs ((symbol label) ...)))                     ; 待组合器解析的跨世界引用
```

组合器/linker 的第一版职责：

1. 校验 section 名称/对齐/大小；
2. 按固定顺序拼接 section（不合并），生成最终镜像 section 表；
3. 解析 `externs`：scheme wrapper 对 rt runtime entry 的引用解析为 rt 实际
   函数 label；`runtime-entry-desc` 由 rt world 导出信息 + linker 解析后的
   entry label 确定性生成到 `boundary-rodata`；
4. 生成 `init-desc`（§2.3）；
5. 生成 boot/entry dispatch；
6. 所有顺序按固定 runtime 模块顺序 + 函数/声明顺序，不依赖 hash 遍历。

首版跨世界调用只支持 **raw entry**：scheme 侧符号引用 rt world 导出的稳定
entry 名（例如 `rt.gc.collect`、`rt.alloc.slow`、`rt.memcpy`），不直接
require/import rt 语言模块。

### 2.2 编译器生成的 rt init

`init` 是普通 rt ABI 函数，复用现有 rt 可执行设计：

```text
boot（asm 最短入口）
  -> 建立 rt-stack 初始段头/fake frame、装入 rt 固定寄存器
  -> j __init

__init（编译器生成的 rt 函数；末尾 dispatch 由后端生成）
  -> rt_world_init(ctx, init-desc)
  -> scheme_world_init(ctx, init-desc)      ; 若镜像含 scheme world
  -> 若 entry-world = rt:
       重置 rt-stack fake frame/固定寄存器
       j rt-entry
  -> 若 entry-world = scheme:
       重置 scheme-stack fake frame/固定寄存器（scheme_world_init 已建）
       j __scheme-start（已实现：依次调用模块 init 后 tailcall 用户 entry）
```

说明：
- `__init` 主体是 rt 函数，调用两个 world init 也走正常 rt ABI；末尾跳转不能
  用普通 rt return 表达（目标不是 rt caller），因此由编译器在 `__init` 尾部
  生成极薄的 `entry-dispatch` 跳转序列，类似 boot，不引入 scheme 语义。
- `rt_world_init(ctx: addr, init-desc: addr) -> void` 用 rt 写：
  初始化 `rt-runtime-state`、`rt-stack` 段头/fake frame、`rt-arena`
  ap/lim、context 的 `rt-*` 字段与固定寄存器语义；清零/初始化必要的 rt 状态。
- `scheme_world_init(ctx: addr, init-desc: addr) -> void` 用 rt 写（延续现有
  RB1 `scheme-init` 思路）：
  初始化 `scheme-stack` 段头与 fake/main frame、两块 semispace 的 from/to、
  snapshot arena ap/lim、`scheme-heap-from/to`、context 的 scheme 字段与
  GC/元数据指针；不构造任何 Scheme 对象。
- `__scheme-start` 是编译器生成的 scheme 函数/入口 wrapper（scheme ABI）：
  在 scheme world 内按模块拓扑顺序执行编译器生成的常量图/模块初始化函数，
  然后调用或尾跳转到用户 scheme entry；它保证 `rt` 侧从不构造 tagged 对象。
- entry-world 与 label 写入 `init-desc`；由 driver 根据入口模块语言/声明在
  组合期确定；同一个镜像只选一个 entry。
- 两个 world 的 fake/main frame 都是 `seg+64`：`SFP[0]=halt/trap`,
  `SFP[1]=0`；top-level 函数直接把该帧作为自己的帧使用（与现有 boot 一致）。
- `world-context` 段单独存在；其基址写入 `init-desc`，由 boot/init 通过
  `init-desc` 读取，不假设与其他 data 紧邻。

### 2.3 `init-desc`（可打印 s-exp；linker 解析标签）

```scheme
(init-desc
  (entry-world rt | scheme)
  (rt-entry <label>)
  (scheme-entry <label>)            ; 通常是编译器生成的 __scheme-start
  (context <label>)                 ; world-context section base
  (boundary-args <label>)
  (runtime-state <label>)
  (sections
    ((name <label> size align) ...)) ; 固定 section 表；base 用 label 表示
  (scheme-meta
    (code-map <label>)
    (underflow-entry <label>)
    (global-roots <label>)))
```

首版 `init-desc` 以 raw 字表发射在 `boundary-rodata`（标签引用由 emitter 解析
为相对偏移/label 地址）；阶段间保持可打印 s-exp，确定性顺序。

---

## 3. 跨世界边界 ABI（第一版）

### 3.1 `world-context`（独立段；192B；前 128B 与 RB1 前缀一致）

| offset | 字段 | 说明 |
|---|---|---|
| +0 | `scheme-seg` | scheme 固定栈基址（x23） |
| +8 | `scheme-slim` | scheme 栈上限（x24） |
| +16 | `scheme-sfp` | scheme 当前帧（x27） |
| +24 | `scheme-heap-lim` | scheme GC lim（x25） |
| +32 | `scheme-heap-ap` | scheme GC ap（x26） |
| +40 | `scheme-live-map` | 保留（正常边界协议改用 per-call `boundary-state+0`） |
| +48 | `rt-seg` | rt 固定栈基址（x23） |
| +56 | `rt-slim` | rt 栈上限（x24） |
| +64 | `rt-sfp` | rt 当前帧（x27） |
| +72 | `rt-arena-lim` | rt raw arena lim（x25） |
| +80 | `rt-arena-ap` | rt raw arena ap（x26） |
| +88 | `scheme-snapshot-base` | snapshot arena base（复用退役的 `scheme-resume` 槽位；供 GC sweep 遍历 [base, ap)，0 表示禁用/legacy RB1） |
| +96 | `rt-entry` | 当前调用 rt entry label（调试/兼容） |
| +104 | `rt-rv` | rt raw 返回值暂存（x10） |
| +112 | `argc` | boundary-args 中有效 raw 参数个数 |
| +120 | `flags` | 边界模式位/保留 |
| +128 | `rt-desc` | 当前 `runtime-entry-desc` 地址 |
| +136 | `scheme-code-map` | scheme-code-map 地址 |
| +144 | `scheme-underflow-entry` | scheme underflow/trap 入口地址（v1 防御保留） |
| +152 | `scheme-global-roots` | scheme global-roots 表地址 |
| +160 | `scheme-runtime-state` | runtime-state 地址 |
| +168 | `scheme-stack-a` | scheme 可搬移固定栈块 A 基址 |
| +176 | `scheme-stack-b` | scheme 可搬移固定栈块 B 基址 |
| +184 | `scheme-stack-size` | 每块固定容量（字节） |

约束：
- offsets 冻结；新增字段只能追加并同步修订本文/常量表；
- context 地址由 `init-desc` 提供，boot/init 写入；跨世界只通过 context 交换
  固定寄存器/边界状态；
- 正常跨世界边界调用不再向 `world-context.scheme-live-map` 写入；当前调用点
  的 live-map 存在 per-call `boundary-state+0`，由 rt 隐藏参数传递；旧
  `scheme-current-live-map` data 变量已删除，alloc slow path 也走 per-call
  `alloc-boundary-state` + `boundary-call`；
- per-process context 指针存放在固定寄存器 `x22 ctx`；boot 初始化，boundary
  调用把 `x22` 存入 `boundary-state+8` 并在返回恢复。

### 3.2 `boundary-args` 固定区（已退役的临时边界）

第一版最初把 `boundary-args` 固定区作为临时参数 mailbox；现已由 §3.5 的
compiler-managed direct boundary 取代，编译器不再读写该区。section 布局与
`world-context` 中 `argc` 等偏移保留作为兼容/预留，不得再作为新代码的调用协议。

- 跨世界 raw 参数只支持 raw 标量/地址（`boundary-call` 传 raw word）；
  聚合/变长参数后续按签名扩展；
- 参数直接写 rt callee frame 的参数槽，无参数个数上限、无中转复制。

### 3.3 `runtime-state`（rt 私有，v1 64B）

| offset | 字段 | 说明 |
|---|---|---|
| +0 | `heap-from` | 当前 from-space 基址 |
| +8 | `heap-from-end` | from-space 上限 |
| +16 | `heap-to` | 当前 to-space 基址 |
| +24 | `heap-to-end` | to-space 上限 |
| +32 | `snapshot-arena-ap` | 有界帧切片 snapshot stack-block 空间 bump/分配指针 |
| +40 | `snapshot-arena-lim` | snapshot arena 上限 |
| +48 | `gc-alloc` | GC to-space 分配指针 |
| +56 | `snapshot-free-list` | GC sweep 重建的 snapshot block free-list head（0=空） |
| size | 64 | |

注：+32/+40 沿用 RB1 的 `state-seg-arena-ap/lim` 偏移名；v1 固定单栈后不再
用它分配活动栈段，而用于 continuation 有界帧切片 snapshot stack-block 的
bump ap/lim；+56 为 GC sweep 生成的 free-list head。snapshot arena 固定
immobile，GC 不搬移 snapshot block。

### 3.4 `rt-abi-export`（编译期入口描述；运行期 descriptor 退役）

编译器消费的 rt 入口 ABI 导出（可打印 s-exp；同一模块内首片可直接从
frame-map/code-info 取得）：

```scheme
(rt-abi-export
  (name rt.gc.collect)
  (label <rt-fun-label>)
  (frame-size <bytes>)
  (params ((offset <off> kind raw width <w>) ...))
  (ret (kind raw width <w>))
  (flags (may-gc?)))
```

- 由 rt world 的 `frame-layout` + 导出表确定性生成，供 scheme 编译器生成专用
  边界调用；运行期不再解析 descriptor，也不再需要 `runtime-entry-desc` 字表；
- scheme 侧用 `boundary-entry` manifest 声明面向 Scheme 的参数/结果转换：
  `fixnum`（tagged <-> raw 64）、`boolean`（#f/#t <-> raw 0/1）、
  `raw`/`addr`（8B word 原样）以及结果 `void`；flags 记录 `leaf`/`may-gc?`；
- `boundary-call` 携带 flags：每个调用点在 scheme caller frame 中拥有独立静态
  raw `boundary-state` 槽（64B）；`leaf` 不写 live-map 字段，`may-gc?` 在切换前
  把当前 return-point live-map 写入 state+0；state 还保存 ctx 与 scheme
  `seg/slim/sfp/heap-lim/ap`；**不再向全局 `world-context` 写 live-map/scheme
  状态**；
- 每个 rt 边界入口末尾有一个隐藏 raw 8B 参数：本次调用 `boundary-state` 地址；
  返回路径从固定 rt 入口帧的该隐藏参数槽恢复 state 指针，再用 state 保存/恢复
  两世界状态，因此 per-call/per-process 天然隔离；
- 首片已在合并构建中生成 `rt-abi-export`（含 manifest flags）并校验 manifest
  （入口存在、参数个数、fixnum 的 8B 槽宽等）；driver 先独立编译 rt runtime
  world 产出导出表，再把它作为 `#:boundary-abi` 传给 scheme/合并后端；emitter
  直接消费外部导出（`code-info` 中没有目标也能生成边界调用），外部最终产物
  分文件组合仍按同一表推进；
- `boundary-call` 的符号目标由 linker 解析。

### 3.5 scheme → rt 调用协议（compiler-managed direct boundary）

正式 v1 采用与 Chez 调 C 同类的 compiler-managed 边界：rt 函数就是普通 rt
ABI 函数，scheme 编译器在调用点生成专用序列，没有 `boundary-args`、没有运行期
descriptor 解析、没有通用 trampoline。

```text
; scheme 编译器（core `boundary-call`）
1. 在 safepoint 求值实参；活 value/ptr 落在 scheme home 槽
2. 按 rt callee 的 frame-layout 偏移，在固定 rt-stack+64 直接写 rt 帧头：
     SFP[0] = scheme 调用点 ret-label（同时是 scheme return-point）
     SFP[1] = 0（rt no-scan）
     SFP[2] = 0（rt parent offset）
   按 param offset/width 直接写 raw 参数槽
3. 在该调用点在 caller frame 中静态预留的 64B raw `boundary-state` 槽写：
     +0  live-map（仅 may-gc? 写；leaf 跳过）
     +8  ctx 指针（当前 per-process world-context/context）
     +16/+24/+32/+40/+48 = 保存的 scheme seg/slim/sfp/heap-lim/heap-ap
   并把 state 地址写到 rt frame 最后一个隐藏 raw 8B 参数槽；
4. 通过 state.ctx 装入 rt x23..x27 <- ctx.rt-*；
   校验 rt-stack+64+callee-frame-size <= rt-slim
5. j <rt-entry-label>

; rt 正常返回序列：r=SFP[0]; p=SFP[2]; sfp=seg+p; jr r
; 直接跳回 scheme 调用点 ret-label，x10 = raw rv
ret-label:
6. 从固定 rt 入口帧（rt-stack+64）的隐藏参数槽取回本次 boundary-state 指针
7. 通过 state.ctx 保存 rt 状态（至少 arena lim/ap）-> ctx.rt-*；
   从 state 恢复 scheme x23..x27（x10 保持 raw rv）
8. 按边界签名把 rv 写回 scheme 结果槽/包装成 value 后继续
```

要点：
- 参数直接落 rt callee frame 参数槽，个数无上限、无中转复制；
- 每个调用点拥有独立 frame-local `boundary-state`，生命周期等于 scheme 激活；
  无堆分配/释放，不写全局 `world-context` 的 per-call live-map/scheme 状态，
  多进程/多线程/递归调用天然隔离；
- rt 边界入口协议统一追加一个隐藏 raw 8B `boundary-state*` 尾参数；rt may-gc
  helper 通过它读取 live-map/ctx/saved 状态；
- 调用返回地址硬连到 scheme ret-label，不需要 `ctx.scheme-resume`；
- `ctx.rt-rv`/`ctx.rt-entry`/`ctx.argc`/`ctx.rt-desc` 不再是协议的一部分；
- `world-context` 只作为 per-process 固定寄存器/rt arena/GC 元数据上下文，
  不是参数 mailbox 也不是 per-call live-map 存储；当前进程 context 指针常驻
  固定寄存器 `x22 ctx`，boot 初始化为 `world-context`；boundary-state+8 保存
  该 x22 值并在返回时恢复，因此边界代码不直接引用静态 context label；
- rt 帧是 no-scan、不进入 scheme GC 根；可能触发 scheme GC 的入口必须在
  safepoint 调用；GC 通过隐藏 `boundary-state*` 读取当前 live-map 与 saved
  scheme 状态；
- 已实现 `boundary-call` core IR（`dst code sig flags state arg... ret-label`）、
  rt 源码 `boundary-export` + `boundary-entry` manifest（fixnum/boolean/raw/addr/
  void 转换，leaf/may-gc flags）、每调用点 64B raw `boundary-state` frame 槽 +
  rt 隐藏尾参数、`rt-abi-export` 生成与校验、`compile-* #:runtime-sources`
  合并 rt runtime core 与 scheme core、emitter 消费外部 `rt-abi-export`、QEMU
  边界测试；rt runtime sources 支持多模块 require（`analyze-rt-runtime-program`），
  boot 初始化 `scheme-runtime-state` 与 ctx 的 GC 元数据指针；`boundary-qemu-test`
  已通过 `runtime/scheme/gc.rt` 的真实 `gc-collect-stack` 连续两次 semispace 翻转，
  验证 live closure/box 经 hidden `boundary-state` 搬迁后继续可用；
- alloc slow path 已迁到 rt `scheme.gc/gc-collect-boundary`：`alloc` IR 携带
  函数级 raw `alloc-boundary-state` 槽（慢路径复用，无堆分配），默认 scheme
  编译带 rt runtime world，driver 缓存 rt world 产物并分开 emit rt/scheme 后
  合并 items；旧 inline asm `scheme-gc` 与 boot 旧 heap/live-map 变量已删除。
  `linker.rkt` 以命名 section 组合 rt/scheme world-artifact；`init-desc` 以相对
  偏移字表发射，boot 跳编译器生成的 `__init` 调双世界 `rt` init 后 dispatch；
  per-process context 指针 `x22 ctx` 与 per-call `boundary-state` 已实现。

---

## 4. 固定栈与有界延续帧切片控制机器

### 4.1 固定活动栈

每个世界一条固定活动栈；scheme 的单栈由两个固定大小的栈块组成，GC 以 Chez
`copy_stack` 的方式整块搬移活动帧区（未来分代 GC 可把栈块作为可搬移代对象）：

```text
scheme stack arena:
  block A: +0 64B header, +64 frame area, ... fixed capacity
  block B: +0 64B header, +64 frame area, ... fixed capacity
```

- `ctx` 中保存 `scheme-stack-a`/`scheme-stack-b`/`scheme-stack-size`；当前
  活动块由 `seg = ctx.scheme-seg`、`slim = seg + size` 表示，`seg.link = 0`、
  `seg.limit = size`、`flags = bottom(1)`；
- 初始 top-level frame 位于 A 块 `seg+64`：`SFP[0]=halt/trap`、`SFP[1]=0`；
- 调用/返回协议、2 字帧头、caller 建帧、`SFP[1]` 父帧偏移保持不变；帧间不存
  绝对栈指针，因此整块搬移 A<->B 时所有帧零逐帧重定位一起搬走；
- GC 搬移活动栈时用 `ctx.scheme-sfp`/boundary-state saved sfp 定位顶层帧，
  复制 `[seg+64, sfp+frame_size)` 到另一块，更新 `ctx`、boundary-state 及其
  镜像槽、prompt 对象保存的 stack base；只对活动槽内堆指针做 GC 更新；
- 栈检查失败：

```text
stack-fault:
  打印 "STACK OVERFLOW\n" 并停机
```

- **v1 不分配新栈段、不 split 旧段、不实现跨段 underflow**；scheme 正常
  调用/动态调用/尾调用全部走固定栈检查，不再访问 `scheme-seg-ap/lim`；
- rt 栈使用独立固定栈；rt overflow 走同一 `STACK OVERFLOW` 诊断；

### 4.2 有界帧切片快照块

continuation 捕获时在固定 immobile snapshot arena 内分配一个 snapshot stack-block：

```text
snapshot stack-block:
  +0   link = 0
  +8   owner = continuation value pointer（GC 字段）
  +16  limit = 分配的块大小（align16）
  +24  used = 顶层帧末尾偏移（top-end，含 64B 头偏移）
  +32  flags = bottom(1) | frozen(2) = 3（GC 扫描期间临时置 live bit(4)，sweep 清除）
  +40  ur.ret-addr = 0；在 free-list 中时存 next-free 指针
  +48  ur.parent-sfp = 0
  +56  reserved = 0
  +64  frame area（仅 [off, top-end) 区间有效，按原偏移放置）
```

捕获算法（在 safepoint 点）：
1. 找到目标 prompt，`off = prompt.sfp-off`（prompt 所属栈帧基址偏移）；
   当前顶层帧必须处于 safepoint/live-map 点，由当前 `live-map` 的 frame-size
   得到 `top-end = sfp + frame_size`；
2. 捕获数据边界是**完整栈帧边界**：从包含 prompt 的完整帧起始 `off` 到顶层
   完整帧末尾 `top-end`；编译器不按槽裁剪，整帧字节一起捕获；
3. 从 snapshot arena 分配：先查 free-list（first-fit；容量大于需求且剩余 ≥64B
   时切分并回挂 free-list），free-list 无合适块再从 `ap` bump；都不足 →
   `SNAPSHOT OVERFLOW` 停机；
4. 写 snapshot header（`link=0, owner=cont, limit, used=top-end, flags=3`）；
5. 把 `[seg+off, seg+top-end)` 原样复制到 `snapshot+off` 对应偏移区；不重定位
   帧内偏移（`SFP[1]` 是相对栈基址偏移，snapshot 与 active stack 布局同构）；
6. 在 continuation 对象写入 `stack=snapshot`、`off=off`、`top-off=sfp-seg`、
   `resume-addr=resume-label` 等；
7. snapshot 写入后视为 immutable；块位于固定 snapshot arena，不随 GC 搬移。
   GC 扫描 live continuation 指到的 snapshot 时置 live bit，并从 `stack+top-off`
   到 `stack+off` 为止就地更新 live 槽内堆指针与 `owner`（owner 随 continuation
   堆搬移更新）；Cheney 扫描结束后 sweep `[base, ap)`：清除 live bit，把不可达
   block 清 owner 并挂回 free-list。

### 4.3 continuation 与恢复

沿用 `scheme-control.md` 冻结的 continuation 对象布局（type=9, size=96）：

```text
+56 stack       = 有界 snapshot stack-block 指针（immobile arena；GC sweep 可回收）
+64 off         = 帧切片下边界 = prompt 所属帧基址 offset
+72 top-off     = 捕获顶层帧基址 offset `sfp - seg`
+80 resume-addr = 捕获点/resume 代码 label 地址（scheme-code-map -> live-map）
+88 flags       = one-shot/multi-shot 等
```

- `resume-addr` 是编译器在捕获点发射的 resume label；它同时是 safepoint/
  return-point 点，带精确 live-map；`rv` 携带重新交付给捕获表达式的值；
- **恢复（non-composable / escape / 直接恢复）**：
  1. `off = continuation.off`，`used = snapshot.used`（= top-end）；
  2. 保留活动栈 `[seg+64, seg+off)` 的外层帧，把 snapshot
     `[snapshot+off, snapshot+used)` 原样复制到活动栈同偏移区；
  3. 恢复 `sfp = seg + top-off`、`seg/slim` 不变；
  4. 恢复 prompt 链、winders、marks（见 `scheme-control.md`）；
  5. `rv = arg`，`jr resume-addr`；
- 由于 snapshot 与 active stack 同布局、帧内引用全是相对偏移/代码地址，
  恢复是**帧切片纯字节复制 + 零重定位**；multi-shot/re-entrant 每次从只读
  snapshot 重复同样复制；
- **composable continuation 应用**：先用同一有界帧切片机制把当前调用者继续点
  保存为一个临时 continuation/snapshot C（resume label 在应用点之后），再恢复
  目标 continuation 的 snapshot；捕获栈执行到其目标 prompt 边界时，通过边界
  返回路径把结果从 C 恢复并交付给 `k` 的调用者；这样 composable 组合不需要
  页/段切片，只需两份有界帧切片快照和固定边界的控制转移；
- **abort-to-prompt**：匹配 prompt 后把活跃 `sfp` 直接截断到 prompt 保存的
  边界帧偏移（固定单栈下低地址帧保持有效，无需复制），恢复该 prompt 的
  prompt/winder/mark 状态，运行 winder 转移并调用 handler；handler 返回结果
  按 prompt 的继续点返回；
- 以上语义细节与 prompt 布局见 `scheme-control.md`；机器快照/恢复原语由 rt
  raw helper + scheme 控制组合实现，不引入 `callcc/nuate` 独立原语。

### 4.4 v1 栈扫描与可搬移活动栈

- **活动栈**：GC 入口先从 boundary-state 取 saved sfp / live-map，将活动栈块
  从当前 A/B 块复制到另一块并更新 `ctx`/boundary-state/prompt 的 stack base；
  随后从新 `sfp` 开始，顶层帧用当前 safepoint/return-point live-map，之后每帧
  用 `SFP[0]` 返回地址经 `scheme-code-map` 查 `live-map`，沿 `SFP[1]` 父帧偏移
  扫描到 0；扫描时直接更新新栈块 live 槽中的堆指针。
- **快照切片**：continuation `+56 stack` 指向 immobile snapshot stack-block；
  GC 就地扫描并更新 `owner`/live 槽内堆指针，扫描结束后 sweep 不可达 block 到
  free-list（不搬移 block）；
  顶层帧位置 `stack + top-off`，顶层 live-map 由 `resume-addr` 查 code-map；
  沿 `SFP[1]` 扫描到 `stack + off` 的 prompt 所属完整帧为止，不再追 slice 外
  父帧。
- 两者都只扫描 live-mask=1 的 value/ptr 槽；raw/死槽跳过；header
  `+0 link`、`+8 owner` 作为 GC 字段扫描（owner 随 continuation 移动更新）。

---

## 5. GC、对象、常量与前端决定

### 5.1 堆与 GC 耗尽

- 固定双 semispace（默认各 64 KiB），STW Cheney copying，无分代；
- alloc fast path bump；空间不足触发 rt GC（经由边界/context，不依赖 rt 的
  `x25/x26` 解释 scheme）；
- GC 后仍放不下或 to-space 溢出：进入 fatal trap/停机（首版不自动扩容）；
  当前实现跳 `scheme-trap` 输出 `TRAP`，独立 `GC OVERFLOW` 文案为后续项；
- snapshot 内存单独计在 snapshot arena，不计入 semispace；耗尽按 §4.2 停机。

### 5.2 严格精确指针判定

- `value` 槽：
  - tag `000`：必须落在 from-space 或 to-space；from-space 且未转发则复制；
    已转发取 forwarding；to-space 直接保留；其它地址视为损坏 → trap；
  - tag `001/010/011/100`：普通立即数/fixnum/char/foreign pointer，跳过；
  - tag `101..111`：保留/损坏 → trap；
- `ptr` 槽：低 3 位必须为 000 且指向 from-space/to-space/合法 immobile 对象；
  v1 无 scheme immobile value 对象（snapshot stack-block 位于固定 immobile
  snapshot arena，以 raw 句柄引用；GC 只扫描/回收不搬移），
  因此只允许 from/to-space，否则 trap；
- `raw` 槽：永不扫描，内容任意；
- 首版去掉 RB1 文档中“tag 000 不在 from-space 直接透传”的临时宽容策略。

### 5.3 record / type-desc

- canonical 内置类型 1–17（含 15 bignum/16 hash/17 hash-storage）与 18
  case-closure 冻结；user `define-struct` 类型码从 32 起，
  在 scheme program 编译期按模块拓扑顺序 + 声明顺序确定性分配；
- v1 不需要运行时 type-desc 表：GC 对 canonical type 12 以及所有 `>=32` 的
  record 类型一律扫描 `+8..size` 的全部字段为 tagged `value`（record 字段
  全部是 value，无 raw 字段）；谓词用对象头 type 码比较；
- 后续若引入 raw 字段/大 record 指针位图，再引入 rodata type-desc 表；
- GC 遇到未实现的保留 type（19..31 或未知类型）按 corruption trap 处理。

### 5.4 常量、全局与符号

- 模块 globals 在 `scheme-data` 中按 8B value 槽发射；立即数初值直接写数据；
- `quote` 的复合常量（pair/string/vector/bytevector/symbol/record）和模块
  非字面量初值由编译器生成 scheme 初始化代码（`__scheme-start` 中）在
  scheme heap 构造，并存入隐藏常量 globals / 模块 globals；
- 所有 globals（含隐藏常量 globals、control globals）进入
  `scheme-global-roots`，由 GC 精确扫描；
- v1 复合常量/字面量已实现：`s-const` 描述符覆盖 symbol/string/bytes/vector/
  pair/嵌套 immediate；每处常量建立隐藏 global 并在模块 init 中按确定性顺序
  构造，`quote`/reader 字面量统一走该路径；`case`/`quasiquote`/`append` 等
  prelude 依赖已接通；
- v1 symbol 已实现：type 4 对象 size 24（`+8` name string、`+16` raw
  cached FNV-1a 32-bit hash）；`quote` symbol 由每个模块建立确定性隐藏常量
  global，并在模块 init 中调用 program-wide intern table 规范化；
  `__scheme-start` 先初始化 `(%scheme-runtime symbol-intern-table)` vector
  bucket 表，该 hidden global 进入 `scheme-global-roots`；`string->symbol`
  与 quote 常量共享 canonical symbol identity；rt 只提供 leaf find/commit
  helper，不持有 scheme 对象；
- 模块初始化顺序按共享 module-graph 拓扑顺序；`__scheme-start` 依次运行
  模块初始化后进入用户 entry。

### 5.5 对象/prelude 首版顺序与 trap

- 已实现：fixnum/char/immediate、box、closure、prompt/winder/mark/continuation
  布局；精确整数 fixnum/bignum（type 15）、hash handle/storage（type 16/17）、
  pair/list、symbol/string、vector/bytevector、record/`define-struct` 均按同一
  object-alloc + leaf helper 协议补齐；复合常量、`quasiquote`、`case-lambda`、
  rest/variadic、`apply`、一等函数/primitive 与 TCO 已实现；
- 后续仅扩展标准库/prelude 与错误对象等非 v1 冻结语言面；
- v1 fatal/trap：
  - 有匹配 prompt 的 scheme `trap` 最后走 prompt/abort 路径（后续阶段）；
  - 无 prompt/首版未接控制时，`trap`/stack/GC/snapshot 等 fatal 诊断走统一
    raw 诊断 helper：打印固定 ASCII 行后 exit/spin；
  - 当前已落地文案为 `TRAP`、`STACK OVERFLOW`、`SNAPSHOT OVERFLOW`；独立
    `GC OVERFLOW` 文案与有匹配 prompt 的 trap/abort 分发为后续项。

---

## 6. 明确延后的事项

以下不属于 v1 冻结范围，后续单独设计/优化，不改变 v1 ABI 基础：
- 多值、`call-with-values`、关键字/optional（primitive 一等值/continuation apply、
  TCO 已作为后续扩展落地）；
- 多段栈 overflow/split/underflow 恢复、Chez 式段切片 continuation、整栈（非有界）
  snapshot continuation；
- snapshot 池化/压缩/weak 处理（不可达 block 的 GC sweep/free-list 回收已实现）；
- 堆扩容、分代/增量/并发 GC、弱引用/finalizer；
- flonum/ratio/complex/fxvector/flvector；
- 运行时 type-desc 表/record raw 字段；
- FFI/C adapter、REPL/调试打印协议；
- 跨世界参数固定区消失后的直接 ABI/寄存器传参优化（由 compiler/ABI 协作层做，
  不改变 Scheme 语义）。

---

## 7. 不变量（v1 冻结）

| ID | 不变量 |
|---|---|
| SV1 | 两个世界分别编译，由组合器按确定性 section 表合并；首版 section 独立不合并；组合/优化不得改变边界 ABI |
| SV2 | `init` 是 rt 函数；boot 进入编译器生成的 `__init`，依次调用 rt/scheme world init，再由 entry dispatch 跳到 rt 或 scheme entry；rt 与 scheme 栈/堆独立 |
| SV3 | `world-context` 独立段、192B 冻结偏移，仅保存两世界状态/GC 元数据；跨世界由 compiler-managed `boundary-call` 按 rt frame-layout 直建帧并直写参数槽，不使用 mailbox/运行期 trampoline；跨世界只传 raw 标量/地址，不传 tagged value |
| SV4 | rt/scheme 各一条固定单栈；scheme 活动栈块 A/B 可整体搬移（帧随块移动，seg-relative 链接），栈溢出打印诊断停机，不 split/扩容；段头格式保持兼容 |
| SV5 | continuation 捕获从目标 prompt 所属完整帧边界 `off` 到 top-end 的帧切片到 snapshot stack-block，保存 off/top-off/resume 指令点；恢复保留外层帧、同偏移帧切片复制零重定位；multi-shot/re-entrant 复用只读 snapshot |
| SV6 | snapshot block 位于固定 immobile arena；GC 标记/扫描 live snapshot 并更新 owner 与 live 槽堆指针，随后 sweep 不可达 block 到 free-list；真正耗尽 fatal；扫描仅覆盖 [off, top-off] 帧切片 |
| SV7 | GC 精确 STW semispace copying；严格 tag/区间判定；root/槽/lifi-map 精确；raw/死槽不保活 |
| SV8 | record type 12 与 `>=32` 用户 record 全字段 value 扫描；类型码编译期确定性分配；v1 无运行时 type-desc |
| SV9 | 复合常量/模块初值由 scheme world 的编译器生成初始化代码构造；隐藏常量 globals 进入 global-roots；rt 不构造 scheme 对象 |
| SV10 | 所有阶段数据可打印 s-exp、确定性顺序；fatal 诊断固定文本后停机；v1 延后项不破坏以上边界 |
