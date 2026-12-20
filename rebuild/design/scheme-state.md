# scheme 复杂语言状态管理（独立设计）

> 状态：编译器侧已落地 `compiler/{layout,meta,gc-meta,gc-abi,lowering-state,
> runtime-helpers,control-lower,snapshot-lower,boundary-state,world-init,api,
> roots-lower}.rkt`；runtime 侧已迁入 `runtime/{state-abi,context,init,alloc,
> segment,roots,boundary,control,snapshot,gc,world_init}.rt`，统一模块清单见
> `scheme/compiler/runtime-sources.rkt`（driver 与 state tests 同源），并通过 rt
> 编译 + QEMU runtime/GC/stress/continuation + helper ABI manifest 校验。
> `init.rt/scheme-init-from-desc` 是真实 boot 初始化实现，
> `world_init.rt/scheme-world-init` 委托给它。scheme driver/L3 多 world 组合与
> scheme QEMU 闭环已打通（boot/init-desc/context 由 `compiler/world-init.rkt`
> 生成）。控制链查找/深度、父表扫描/转发、boundary 状态发布、snapshot
> capture/restore/abort 均由 runtime `.rt` helper 实现；compiler 侧只保留
> `state-get`/`resume-point`/`resume-jump` 三个登记 leaf op。module
> `#%module-init` 与 `__scheme-start` 编排已迁入 `compiler/roots-lower.rkt`
> （compiler 仅通过回调注入 constant/global-init lowering 与 intern-table
> vector-init 调用）。语法一致性（含 boundary L2 manifest）用例已迁入
> `scheme/tests/syntax/` 与 `rt/tests/syntax/`；当前仍保留的过渡项见
> `separation-model.md` §3。
> 入口目录：`rebuild/scheme/state/`；测试：`rebuild/scheme/state/tests/`。
> 目标：把 scheme 的复杂语言状态从表达式 lowering、通用对象 runtime、inline asm 中
> 彻底隔离出来，使当前 bounded-snapshot 实现与下一阶段 Chez 风格 stack reify/整栈
> 设计可以替换后端而不污染其他层。

## 1. 范围

### 1.1 属于 scheme state 的内容

1. **动态控制状态**
   - prompt tag/prompt 对象/prompt 链/handler；
   - `control-prompt-chain` / `control-winders` / `control-marks` /
     `control-compose-targets` / `next-tag` 等控制全局；
   - continuation 对象（kind/tag/flags/off/top-off/resume/stack/prompt-boundary/
     winders/marks/mark-splice）；
   - non-composable / composable / escape continuation 的应用校验与状态转移；
   - `abort-to-prompt`、`call-with-continuation-prompt`、`dynamic-wind`、
     `with-continuation-mark` 的状态机；
   - trap/error 与 prompt/abort 的关系（当前 fatal/trap，后续扩展）。
2. **continuation 栈/快照状态**
   - 有界帧切片 snapshot 的分配/释放/free-list/GC mark-sweep；
   - snapshot header（owner/limit/used/flags/free-next）与 owner 更新；
   - capture/resume/abort 的 off/top-off/resume-addr 语义与参数交付；
   - 活动栈 A/B 块指针与 scheme 状态之间的接口（栈块搬移时的状态更新）；
   - 下一阶段 Chez 风格 stack reify/整栈 continuation 的替换接口预留。
3. **scheme GC / root / 生命周期状态**
   - scheme global roots 表与 module globals/隐藏常量/控制全局根登记；
   - 模块 init/`__scheme_start` 状态（global 初始 `undefined`、初始化顺序、符号 intern
     table 等）；
   - 精确 STW semispace GC 的 scheme 状态扫描编排（活动栈/有界 snapshot 帧区/
     continuation/prompt/winder/mark/对象窗口）；
   - snapshot 不可达回收与 free-list；
   - `live-map` / `frame-layout` / `code-map` / `code-desc` 等**状态/GC 元数据**的生成
     与消费契约（通用 backend 机制在 rt/compiler，scheme 专属元数据在 state/compiler）。
4. **跨世界边界状态**
   - per-call `boundary-state` 的 scheme 侧布局与保存/恢复；
   - scheme 固定角色现场（seg/slim/sfp/heap ap/lim/ctx）与 scheme 状态切换；
   - boundary manifest 中 may-gc?/leaf 与 state 槽、live-map 发布；
   - `world-context` 中 scheme 状态字段及初始化/搬移更新；
   - `runtime-state` 中 scheme 状态字段（heap、snapshot arena/free-list、gc-alloc）。
5. **状态布局与元数据（编译期 + runtime 共享）**
   - object type code/字段偏移/GC 扫描窗口中与状态对象（continuation/prompt/winder/
     mark/snapshot/box/closure/boundary-state）相关部分；
   - 控制 flags（root-boundary/used/one-shot 等）与错误诊断；
   - 确定性可打印布局描述与 runtime 常量（零参 rt 宏）同步。

### 1.2 不属于 scheme state 的内容

- 普通表达式/函数 lowering（if/let/lambda/调用/算术）；
- 一般值对象库实现（pair/list/vector/string/bytes/symbol/box/record/bignum/hash）
  及其纯数据操作；它们属于 `scheme/runtime/`；
- reader/宏展开/declare/provide/require 投影；
- 通用 core IR/后端算法/relax/image/linker；
- rt 语言本身的 raw 内存/对象头/trap/allocator 原语（`rt/runtime/`）。

> `state/compiler/layout.rkt` 作为 scheme runtime/state 共享布局 ABI 的声明源，
> 同时登记状态对象与一般值对象（pair/vector/string/bytes/symbol/bignum/hash 等）
> 的字段偏移/type/flag；rt 侧一般值布局由 `scheme/runtime/value-abi.rt` 生成，
> state/world 布局由 `state/runtime/state-abi.rt` 生成。一般值对象的具体操作仍
> 属于 `scheme/runtime/`。

## 2. 文件布局（独立实现 / 测试 / 设计）

```text
rebuild/scheme/state/
  README.md                 # 入口：职责、文件索引、测试/设计命令
  compiler/                 # 编译器侧（Racket 实现）
    layout.rkt              # 已实现：声明式状态/对象布局表（define/alist/registry 单源）
    layout-table.rkt        # 已实现：define-layout-scalars / define-layout-block 宏
    layout-runtime.rkt      # 已实现：生成 value-abi.rt / state-abi.rt
    meta.rkt                # 已实现：scheme core metadata 形状与标签派生
    lowering-state.rkt      # 已实现：lstate/slot/vreg/block/emit/tag 等 lowering kit
    runtime-helpers.rkt     # 已实现：state runtime helper manifest + leaf boundary-call emitter
    control-lower.rkt       # 已实现：prompt/abort/winder/mark/continuation lowering
    snapshot-lower.rkt      # 已实现：state-get/resume-point/resume-jump 最小 leaf emitter
    gc-meta.rkt             # 已实现：live-map/code-map/frame-layout/code-desc 元数据
    gc-abi.rkt              # 已实现：内部 GC slow-path boundary ABI 常量
    boundary-state.rkt      # 已实现：per-call boundary-state call emitter
    world-init.rkt          # 已实现：scheme boot/dual-world __init/init-desc/boot data sections
    api.rkt                 # 已实现：state/compiler 公开门面（无 compiler 反向依赖）
    roots-lower.rkt         # 已实现：控制全局 cells、global-roots 元数据、
                            # module init / __scheme-start 编排
  runtime/                  # runtime 侧（rt 源文件 .rt，由 rt 前端编译）
    state-abi.rt            # 已实现：生成的状态 ABI 宏（144 项，勿手改）
    context.rt              # 已实现：固定寄存器现场 save-rt-context（raw helper）
    init.rt                 # 已实现：scheme-init-from-desc（真实 boot）+ 低层 scheme-init
    alloc.rt                # 已实现：scheme-alloc/bump-alloc raw 分配辅助
    segment.rt              # 已实现：segment-alloc/init/copy-prefix raw helper
    gc.rt                   # 已实现：对象/栈/根/冻结 segment/snapshot 精确 GC
    world_init.rt           # 已实现：rt-world-init + scheme-world-init（委托 init.rt）
    control.rt              # 已实现：prompt 链查找 / winder 深度 raw helper
    snapshot.rt             # 已实现：snapshot capture/restore-continuation/abort-to-prompt
    roots.rt                # 已实现：global roots 表扫描 + 值转发转发标记 helper
    boundary.rt             # 已实现：boundary 状态栈搬移/堆区间发布 raw helper
  tests/                    # 状态/ABI 专项测试（独立目录）
    README.md
    layout-golden-test.rkt
    runtime-module-manifest-test.rkt
    runtime-abi-manifest-test.rkt
    runtime-rt-qemu-test.rkt
    runtime-rt-stress-qemu-test.rkt
```

QEMU 延续/控制状态端到端用例统一放在 `scheme/tests/qemu/continuation-qemu-test.rkt`；
测试分组与局部验证矩阵见 `design/testing.md`。

所有 runtime 文件均为已实现切片；module-init/`__scheme-start` 编排位于
`compiler/roots-lower.rkt`；语法与 boundary 一致性用例已迁移到
`tests/syntax/` 与 `rt/tests/syntax/`；剩余过渡项以 `separation-model.md` §3 为准。
如某文件在实现中发现需要拆分，必须先更新本设计。

## 3. 状态对象与接口契约

### 3.1 布局常量单一来源

- 声明源：`state/compiler/layout.rkt` 的 scalar/block 表是 Racket 侧唯一声明；
  `layout-table.rkt` 展开生成常量 binding、offset alist/lookup 与
  `state-layout-constants`，不再分别手写三份；
- 跨世界冻结 raw ABI：world-context/init-desc 的 size 与 slot 表由
  `rt/compiler/core/rt-abi.rkt` 拥有；`layout.rkt` 的 `wc-rt-*`/`idesc-*` 从它派生，
  golden test 检查 scheme 扩展字段不越界、不重叠且覆盖全部 init-desc 槽；
- runtime 侧：`layout-runtime.rkt` 从同一布局表生成
  `state/runtime/state-abi.rt`（state/world/control 布局，144 宏）与
  `scheme/runtime/value-abi.rt`（immediate/type/对象字段，67 宏）；生成文件
  checked-in，golden test 重新生成并逐字比对；
- runtime `.rt` 与 lowering 不得再写对象字段魔法数；immediate/tag/type/对象
  layout 使用生成宏或 `layout.rkt` 常量；
- 任何布局修改只改声明源与 `rt-abi.rkt`（如涉及冻结块），再运行生成器与测试。

### 3.2 控制对象布局（当前 v1 基线）

- continuation（type 9, 96B）：tag/prompt-chain/winders/marks/mark-splice/kind/
  stack/off/top-off/resume-addr/flags；
- prompt（type 10, 80B）：tag/handler/parent/winders/marks/seg/sfp-off/resume-addr/flags；
- winder（type 13, 40B）：pre/post/parent/depth；
- mark（type 14, 32B）：key/val/parent；
- snapshot header（64B）：link/owner/limit/used/flags/free-next；
- boundary-state（64B raw）：live-map/ctx/seg/slim/sfp/heap-lim/ap/reserved；
  槽位于 scheme caller frame（随活动栈搬移），当前槽地址在 per-process
  `world-context.wc-boundary-state`（192，context 208B/16B 对齐）中由 GC 搬栈更新。

（下一阶段若采用 Chez stack reify，continuation/snapshot 字段可扩展，但上层应用语义
保持不变；见 §8。）

### 3.3 状态原语接口

- **compiler 侧**只生成：
  - 布局/常量/元数据（code-desc/live-map/code-map/frame-layout）；
  - 对 rt 状态 helper 的 leaf boundary-call（`state/compiler/runtime-helpers.rkt`
    维护 manifest 与发射，driver 对照 rt exports 校验）；
  - 仅三个登记 leaf machine op：`state-get`（读固定机器寄存器）、
    `resume-point`（把 rv 写入 resume 结果槽）、`resume-jump`（从稳定 ctx 取
    交付值并跳到 helper 返回的 resume-addr）。
- **runtime 侧**用 rt 源文件实现所有策略：
  - `control.rt`：prompt 链 tag/tag+off 查找、winder 链深度；
  - `snapshot.rt`：snapshot 分配/free-list/切片复制、restore-continuation 与
    abort-to-prompt 的状态转移/控制全局恢复/resume 值交付；
  - `roots.rt`：global roots 表扫描与值转发；
  - `boundary.rt`：boundary 状态随栈搬移/堆区间翻转的稳定 ctx 与槽字段发布；
  - continuation/prompt/abort 校验与 winder travel 仍在 lowering 组织（需要
    调用 scheme closure，不可在无闭包 rt 中表达）；
  - snapshot 分配/回收/扫描、GC 根/栈/快照扫描编排；
  - module init/global roots（`roots-lower.rkt` 生成 init/`__scheme-start`
    编排与 root 表，runtime 扫描）。
- 所有跨边界调用必须遵守 `scheme/runtime` 的 GC-safe 协议（可用 raw 参数、live-map
  在 home 槽、may-gc?/leaf 标注）。

### 3.4 状态与 GC 元数据契约

- `live-map` 只记录 GC 扫描窗口（value/ptr），raw/dead 槽不进入；
- 栈/快照回溯规则：
  - 活动栈顶层用 boundary-state/当前 safepoint live-map，沿 `SFP[0]` 返回地址经
    code-map 查 live-map，沿 `SFP[1]` 到 0；
  - snapshot 顶层用 continuation.resume-addr 查 live-map，沿 `SFP[1]` 扫到 off 边界帧；
- prompt/winder/mark/continuation 的 value 窗口必须与 GC 扫描窗口一致；
- GC 对 snapshot：标记/扫描 live block，Cheney 扫描后 sweep 不可达 block 到 free-list；
- 活动栈 A/B 搬移与 snapshot block（immobile arena）的区别必须在 state/runtime 中明确。

## 4. 生命周期与流程

### 4.1 启动 / 模块 init

```text
boot -> __init -> rt-world-init + scheme-world-init
  -> 初始化 world-context/runtime-state/stack A-B/heap semispace/snapshot arena/free-list
  -> __scheme-start（roots-lower.rkt 编排）:
       建立 symbol intern/root 状态
       按 provider-first 调用各模块 #%module-init（globals/常量/函数值缓存）
       tailcall entry
```

所有 global 槽初始为安全 immediate（`undefined`/false），保证初始化期 GC 可扫描。

### 4.2 continuation capture/resume/abort

- capture：解析目标 prompt（tag/off）→ 分配 continuation 对象 + snapshot（free-list
  优先，失败 bump，仍失败 fatal）→ 复制帧切片 → 记录 resume-addr/off/top-off/flags；
- non-composable apply：校验目标 prompt（tag/off/seg，root fallback 仅当捕获记录
  root-boundary）→ winder travel → resume continuation；
- escape apply：校验 fresh prompt/one-shot/范围 → winder travel → abort-to-prompt；
- composable apply：捕获 caller C（当前固定单栈下 off=64 整栈切片）→ 记录
  compose-target → 恢复 k → 目标 prompt 返回时恢复 C；
- abort-to-prompt：截断 sfp 到 prompt 边界 → 恢复 prompt.parent/winders/marks →
  winder travel → 调 handler。
- restore/abort 的栈复制/控制全局恢复由 `snapshot.rt` helper 完成；helper 把
  目标 `ctx.wc-scheme-sfp` 与交付值（`ctx.wc-rt-rv`）发布到稳定 per-process
  context，compiler 的 `resume-jump` 只负责重载 rv 并跳转 resume-addr，避免
  snapshot 复制覆盖 caller frame 中的临时槽。

### 4.3 GC 与 snapshot 回收

- 活动栈块 A/B 可搬移；prompt.seg/boundary-state 更新；
- snapshot 位于 immobile snapshot arena，GC mark live + 就地扫描 owner/帧槽；
- Cheney 扫描后 sweep `[base, ap)` 重建 free-list；
- snapshot block 耗尽才 `SNAPSHOT OVERFLOW`；
- 正在被分配的 continuation/快照在无 safepoint 区间完成 owner/stack 链接。

### 4.4 boundary 状态切换

- 每次 boundary-call 在 scheme caller frame 的 per-call raw `boundary-state` 槽中
  保存 live-map/ctx/seg/slim/sfp/heap-ap/heap-lim，并把槽地址写入 per-process
  `ctx.wc-boundary-state`；
- L2 manifest 的显式 `state-param` 槽接收稳定的 per-process `ctx` 句柄；rt helper
  从 `ctx.wc-boundary-state` 读取当前槽，may-gc? 返回后必须重新加载；
- GC 搬移活动栈 A/B 时，一边复制边界槽到新栈帧，一边更新
  `ctx.wc-boundary-state` 与新槽的 seg/slim/sfp/heap 字段；旧槽不再作为镜像依赖；
- 每次 boundary-call 进入时同时把当前 scheme seg/slim/sfp/heap-ap/heap-lim 发布到
  per-process `ctx.wc-scheme-*` 稳定镜像；
- rt 返回后从 `ctx.wc-scheme-*` 恢复 scheme 现场（不依赖可能被 snapshot restore
  覆盖的 boundary-state 槽内容）；`ctx.wc-boundary-state` 继续用于 rt may-gc?
  helper 与 GC 搬栈定位活动槽；
- `x22 ctx` 固定角色保存 per-process context；state/返回路径不依赖 image-global cell
  或静态 world-context lamp，多进程各自持有独立 ctx/栈/heap。

## 5. 不变量（state）

| ID | 不变量 |
|---|---|
| SS1 | 状态布局/偏移/type code/flags 在 compiler layout 与 runtime abi 两侧一致，由 golden 测试锁定 |
| SS2 | prompt/winder/mark/continuation/snapshot 的 value 字段与 GC 扫描窗口一致；raw 字段不进 GC 根 |
| SS3 | continuation 应用前必须校验目标 prompt/extent/one-shot；非法状态 trap，不静默覆盖栈 |
| SS4 | snapshot 只能由唯一 continuation owner 持有；GC mark/sweep 后 free-list 块不残留可达引用 |
| SS5 | 活动栈搬移更新所有外部状态引用（ctx.wc-boundary-state / 新边界槽字段 / prompt.seg / world-context）；snapshot arena immobile 不搬移 |
| SS6 | 所有状态转移点必须是 safepoint/return-point 或 leaf 操作；活值在 home 槽，寄存器不是根 |
| SS7 | runtime 状态逻辑用 rt 源模块实现；compiler lowering 不承载复杂状态机 asm |
| SS8 | 模块 init/global roots/控制全局全部进入可打印确定性顺序并登记 root |
| SS9 | boundary-state/world-context/runtime-state 字段契约与 rt 侧宏常量一致 |
| SS10 | 状态后端可替换：当前 bounded snapshot 与下一阶段 Chez stack reify 共享上层调用语义 |

## 6. 测试计划（独立测试目录）

`rebuild/scheme/state/tests/`：

1. **layout golden**
   - compiler layout s-exp vs runtime state-abi 宏展开值 vs emitted rodata/header；
   - 对象/续延/prompt/winder/mark/snapshot/boundary-state 字段偏移。
2. **control QEMU**
   - prompt/abort/nested prompt/handler；call/cc 正常/escape/multi-shot；
   - composable 组合/动态 wind; winders post/pre；marks/mark-splice；
   - call/ec 正常/escape/重复/范围外 trap；prompt 退出后 continuation 应用 trap。
3. **snapshot QEMU / stress**
   - GC 回收不可达快照、free-list 复用/切分、live snapshot 跨 GC；
   - 活动栈 A/B 搬移后 prompt/continuation 状态正确；
   - snapshot 耗尽 fatal 文案。
4. **GC QEMU**
   - 对象/closure/box/record/hash/cont/prompt/winder/mark 精确扫描；
   - live-map 死槽/raw 槽不保活；global roots/module init；
   - 状态对象在 moving GC 后指针/owner 更新。
5. **boundary-state QEMU**
   - leaf/may-gc?、多参数/返回、递归/闭包/box 跨 GC、rt GC 返回更新 ap/lim；
   - boundary 过程不泄露 scheme 值到 rt 长期状态。
6. **负例**
   - 非法 continuation 状态 trap、非法对象 type/GC tag trap、布局/宏不一致诊断。

测试驱动仍复用 rebuild/rt driver/linker/QEMU runner；状态测试必须有稳定的可打印
输入/期望，不只做随机压力。

## 7. 迁移映射（history -> rebuild）

| history | rebuild 目标 |
|---|---|
| `history/compiler/lang/scheme/lower/control.rkt` | `scheme/state/compiler/{control-lower,snapshot-lower}.rkt` |
| `history/compiler/lang/scheme/objects.rkt` 中控制对象/状态偏移 | `scheme/state/compiler/layout.rkt` |
| `history/compiler/core/scheme-live-map.rkt`、`scheme-layout.rkt`、`scheme-boot.rkt` 中状态元数据/布局 | `scheme/state/compiler/gc-meta.rkt`、`layout.rkt`；通用 backend 机制留 `rt/compiler/core` |
| `history/runtime/scheme/gc.rt`（GC 编排/快照扫描） | `scheme/state/runtime/gc.rt` + `snapshot.rt` |
| `history/runtime/scheme/{abi,meta,trap,world_init,init,context,segment}.rt` | 按职责拆入 `rt/runtime/` 与 `scheme/state/runtime/` |
| `history/runtime/scheme/world_init.rt` 中 scheme state 初始化 | `scheme/state/runtime/init.rt` |
| `history/compiler/lang/scheme/lower/boundary.rkt` 中 boundary-state 状态 | `scheme/state/compiler/boundary-state.rkt` + `runtime/boundary.rt` |
| `history/compiler/tests/scheme/continuation-qemu-test.rkt`、`runtime-rt-*`、`boundary-qemu-test.rkt` 等 | 拆入 `scheme/state/tests/` 专项测试 |
| `history/design/scheme-{control,gc,runtime,abi,rt-boundary,v1}.md` | 历史参考；契约以本文件 + `architecture.md` 为准 |

## 8. 后续替换点（Chez 阶段接口）

当前 rebuild 先固定 bounded snapshot 作为 state/snapshot 后端实现，但接口必须允许：

- capture 后端从“帧切片复制到 snapshot arena”替换为 Chez 风格 stack reify/split
  （continuation 拥有 stack block/segment、`stack/length/clength/link`）；
- resume 后端从“复制切片回固定栈”替换为 `nuate` 风格复制/栈切换/参数搬运；
- GC 从“扫描 active stack + snapshot arena”扩展为扫描所有 continuation-owned stacks；
- composable caller C 从整栈 snapshot 替换为 stack 所有权转移/零拷贝。

替换边界在 `state/runtime/snapshot.rt` 与 `state/compiler/snapshot-lower.rkt`；上层
prompt/winder/mark/continuation 语义和 boundary/对象库不得依赖具体 snapshot 布局。
