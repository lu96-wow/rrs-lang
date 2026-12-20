# scheme 复杂语言状态管理

## 0. 定位

scheme 的复杂语言状态由 `rebuild/scheme/state/` 独立拥有，与表达式 lowering、
一般值对象库和 rt 编译器核心分离：

- **compiler 侧**（`state/compiler/`）：布局/ABI 声明与生成、状态元数据、
  lowering kit、控制/快照 lowering、boundary-state emitter、module init/
  `__scheme-start` 编排、world boot/init-desc 生成；
- **runtime 侧**（`state/runtime/`）：用 rt 源文件实现控制链查找、snapshot
  capture/restore/abort、GC 与根扫描、boundary 状态发布、初始化与分段栈等策略；
- **测试**（`state/tests/`）：布局 golden、runtime manifest/ABI 校验、独立 runtime
  QEMU 与压力测试；
- **入口**：`rebuild/scheme/state/`；测试分组与局部路由见 `../testing.md`。

状态层的核心约束是：

1. 布局/偏移/type code/flags 只有单一声明源，compiler 与 rt 宏由同一表派生；
2. 状态对象 value 字段与 GC 扫描窗口一致，raw 字段不进入 GC 根；
3. 所有复杂状态策略用 rt 源模块实现，compiler 只生成布局、元数据、helper 调用与
   登记的最小 leaf op；
4. snapshot 后端被隔离在 `snapshot.rt` / `snapshot-lower.rkt` 后方，可在不改变
   上层 prompt/winder/mark/continuation 语义的情况下替换。

## 1. 范围

### 1.1 属于 scheme state 的内容

1. **动态控制状态**
   - prompt tag、prompt 对象与 prompt 链/handler；
   - `control-prompt-chain` / `control-winders` / `control-marks` /
     `control-compose-targets` / `next-tag` 等控制全局；
   - continuation 对象（kind/tag/flags/off/top-off/resume/stack/
     prompt-boundary/winders/marks/mark-splice）；
   - non-composable / composable / escape continuation 的应用校验与状态转移；
   - `abort-to-prompt`、`call-with-continuation-prompt`、`dynamic-wind`、
     `with-continuation-mark` 的状态机；
   - trap/fatal 与 prompt/abort 的关系。
2. **continuation 栈/快照状态**
   - 有界帧切片 snapshot 的分配、free-list、GC mark/sweep；
   - snapshot header（owner/limit/used/flags/free-next）与 owner 更新；
   - capture/resume/abort 的 off/top-off/resume-addr 语义与参数交付；
   - 活动栈 A/B 块指针与 scheme 状态之间的更新接口。
3. **scheme GC / root / 生命周期状态**
   - global roots 表与 module globals/隐藏常量/控制全局根登记；
   - module init/`__scheme-start` 状态（global 初始 `undefined`、初始化顺序、
     symbol intern table）；
   - 精确 STW semispace GC 的状态扫描编排（活动栈/有界 snapshot 帧区/
     continuation/prompt/winder/mark/对象窗口）；
   - snapshot 不可达回收与 free-list；
   - `live-map` / `frame-layout` / `code-map` / `code-desc` 等状态/GC 元数据。
4. **跨世界边界状态**
   - per-call `boundary-state` 的 scheme 侧布局与保存/恢复；
   - scheme 固定角色现场（seg/slim/sfp/heap ap/lim/ctx）与状态切换；
   - boundary manifest 中 `may-gc?`/`leaf` 与 state 槽、live-map 发布；
   - `world-context` 中 scheme 状态字段及初始化/搬移更新；
   - `runtime-state` 中 scheme 状态字段（heap、snapshot arena/free-list、gc-alloc）。
5. **状态布局与元数据**
   - 状态对象（continuation/prompt/winder/mark/snapshot/box/closure/
     boundary-state）及一般值对象的字段偏移/type code/GC 扫描窗口；
   - 控制 flags（root-boundary/used/one-shot 等）与错误诊断；
   - 确定性可打印布局描述与 rt 零参宏同步。

### 1.2 不属于 scheme state 的内容

- 普通表达式/函数 lowering（if/let/lambda/调用/算术）；
- 一般值对象实现（pair/list/vector/string/bytes/symbol/box/record/bignum/hash）
  及其纯数据操作，属于 `scheme/runtime/`；
- reader/宏展开/declare/provide/require 投影；
- 通用 core IR/后端算法/relax/image/linker；
- rt 语言本身的 raw 内存/对象头/trap/allocator 原语，属于 `rt/runtime/`。

`state/compiler/layout.rkt` 是 scheme runtime/state 共享布局 ABI 的声明源：
一般值对象布局由它生成到 `scheme/runtime/value-abi.rt`，状态/world/control 布局
生成到 `state/runtime/state-abi.rt`；一般值对象的具体操作仍属于 `scheme/runtime/`。

## 2. 文件布局

```text
rebuild/scheme/state/
  README.md
  compiler/
    layout.rkt              # 声明式状态/对象布局表（单源）
    layout-table.rkt        # define-layout-scalars / define-layout-block 宏
    layout-runtime.rkt      # 生成 value-abi.rt / state-abi.rt
    meta.rkt                # scheme core metadata 形状与标签派生
    lowering-state.rkt      # lstate/slot/vreg/block/emit/tag lowering kit
    runtime-helpers.rkt     # state runtime helper manifest + leaf boundary-call emitter
    control-lower.rkt       # prompt/abort/winder/mark/continuation lowering
    snapshot-lower.rkt      # state-get/resume-point/resume-jump 最小 leaf emitter
    gc-meta.rkt             # live-map/code-map/frame-layout/code-desc 元数据
    gc-abi.rkt              # 内部 GC slow-path boundary ABI 常量
    boundary-state.rkt      # per-call boundary-state call emitter
    world-init.rkt          # scheme boot/dual-world __init/init-desc/boot sections
    roots-lower.rkt         # 控制全局/global-roots/module init/__scheme-start 编排
    api.rkt                 # state/compiler 公开门面（无 compiler 反向依赖）
  runtime/
    state-abi.rt            # 生成的状态 ABI 宏（144 项，勿手改）
    context.rt              # 固定寄存器现场 save-rt-context（raw helper）
    init.rt                 # scheme-init-from-desc 与低层 scheme-init
    alloc.rt                # scheme-alloc / bump-alloc raw 分配辅助
    segment.rt              # segment-alloc / init / copy-prefix raw helper
    roots.rt                # global roots 扫描 + 值转发 helper
    boundary.rt             # 栈搬移/堆区间发布的 ctx 与槽字段同步
    control.rt              # prompt 链查找 / winder 深度 raw helper
    snapshot.rt             # snapshot capture/restore-continuation/abort-to-prompt
    gc.rt                   # 对象/栈/根/冻结 segment/snapshot 精确 GC
    world_init.rt           # rt-world-init + scheme-world-init
  tests/
    README.md
    layout-golden-test.rkt
    runtime-module-manifest-test.rkt
    runtime-abi-manifest-test.rkt
    runtime-rt-qemu-test.rkt
    runtime-rt-stress-qemu-test.rkt
```

延续/控制状态端到端 QEMU 用例位于
`scheme/tests/qemu/continuation-qemu-test.rkt`；语法/boundary 一致性用例位于
`scheme/tests/syntax/`；测试路由见 `../testing.md`。

## 3. 状态对象与接口契约

### 3.1 布局常量单一来源

- 声明源：`state/compiler/layout.rkt` 的 scalar/block 表是 Racket 侧唯一声明；
  `layout-table.rkt` 展开生成常量 binding、offset alist/lookup 与
  `state-layout-constants`；
- 跨世界冻结 raw ABI：world-context/init-desc 的 size 与 slot 表由
  `rt/compiler/core/rt-abi.rkt` 拥有；`layout.rkt` 的 `wc-rt-*`/`idesc-*` 从它派生，
  golden 测试检查 scheme 扩展字段不越界、不重叠且覆盖全部 init-desc 槽；
- runtime 侧：`layout-runtime.rkt` 从同一布局表生成
  `state/runtime/state-abi.rt`（state/world/control 布局，144 宏）与
  `scheme/runtime/value-abi.rt`（immediate/type/对象字段，67 宏）；生成文件
  checked-in，golden 测试重新生成并逐字比对；
- runtime `.rt` 与 lowering 不写对象字段魔法数；immediate/tag/type/对象 layout
  使用生成宏或 `layout.rkt` 常量；
- 布局修改只改声明源与 `rt-abi.rkt`（如涉及冻结块），再运行生成器与测试。

### 3.2 控制对象布局

- continuation（type 9, 96B）：tag/prompt-chain/winders/marks/mark-splice/kind/
  stack/off/top-off/resume-addr/flags；
- prompt（type 10, 80B）：tag/handler/parent/winders/marks/seg/sfp-off/resume-addr/flags；
- winder（type 13, 40B）：pre/post/parent/depth；
- mark（type 14, 32B）：key/val/parent；
- snapshot header（64B）：link/owner/limit/used/flags/free-next；
- boundary-state（64B raw）：live-map/ctx/seg/slim/sfp/heap-lim/ap/reserved；
  槽位于 scheme caller frame（随活动栈搬移），当前槽地址在 per-process
  `world-context.wc-boundary-state`（192，context 208B/16B 对齐）中由 GC 搬栈更新。

具体偏移与字段顺序由 `layout.rkt` 声明并通过生成的 ABI 宏暴露。

### 3.3 状态原语接口

- **compiler 侧**只生成：
  - 布局/常量/元数据（code-desc/live-map/code-map/frame-layout）；
  - 对 rt 状态 helper 的 leaf boundary-call（`state/compiler/runtime-helpers.rkt`
    维护 manifest 与发射，driver 对照 rt exports 校验）；
  - 三个登记 leaf machine op：`state-get`（读固定机器寄存器）、
    `resume-point`（把 rv 写入 resume 结果槽）、`resume-jump`（从稳定 ctx 取
    交付值并跳到 helper 返回的 resume-addr）。
- **runtime 侧**用 rt 源文件实现策略：
  - `control.rt`：prompt 链 tag/tag+off 查找、winder 链深度；
  - `snapshot.rt`：snapshot 分配/free-list/切片复制、restore-continuation 与
    abort-to-prompt 的状态转移/控制全局恢复/resume 值交付；
  - `roots.rt`：global roots 表扫描与值转发；
  - `boundary.rt`：boundary 状态随栈搬移/堆区间翻转的 ctx 与槽字段发布；
  - `gc.rt`：对象/栈/根/冻结 segment/snapshot 精确扫描与回收；
  - continuation/prompt/abort 校验与 winder travel 在 lowering 组织（需要调用
    scheme closure，不在无闭包 rt helper 中表达）；
  - module init/global roots 由 `roots-lower.rkt` 生成 init/`__scheme-start`
    编排与 root 表，runtime 扫描。
- 所有跨边界调用遵守 GC-safe 协议：raw 参数、live-map 在 home 槽、
  `may-gc?`/`leaf` 标注。

### 3.4 状态与 GC 元数据契约

- `live-map` 只记录 GC 扫描窗口（value/ptr），raw/dead 槽不进入；
- 栈/快照回溯规则：
  - 活动栈顶层用 boundary-state/当前 safepoint live-map，沿 `SFP[0]` 返回地址经
    code-map 查 live-map，沿 `SFP[1]` 到 0；
  - snapshot 顶层用 continuation.resume-addr 查 live-map，沿 `SFP[1]` 扫到 off
    边界帧；
- prompt/winder/mark/continuation 的 value 窗口与 GC 扫描窗口一致；
- GC 对 snapshot：标记/扫描 live block，Cheney 扫描后 sweep 不可达 block 到
  free-list；
- 活动栈 A/B 可搬移；snapshot block 位于 immutable arena，不随活动栈搬移。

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
- composable apply：捕获 caller C（固定单栈下 off=64 整栈切片）→ 记录
  compose-target → 恢复 k → 目标 prompt 返回时恢复 C；
- abort-to-prompt：截断 sfp 到 prompt 边界 → 恢复 prompt.parent/winders/marks →
  winder travel → 调 handler；
- restore/abort 的栈复制/控制全局恢复由 `snapshot.rt` helper 完成；helper 把目标
  `ctx.wc-scheme-sfp` 与交付值（`ctx.wc-rt-rv`）发布到稳定 per-process context，
  compiler 的 `resume-jump` 只负责重载 rv 并跳转 resume-addr，避免 snapshot 复制
  覆盖 caller frame 中的临时槽。

### 4.3 GC 与 snapshot 回收

- 活动栈块 A/B 可搬移；prompt.seg/boundary-state 更新；
- snapshot 位于 immobile snapshot arena，GC mark live + 就地扫描 owner/帧槽；
- Cheney 扫描后 sweep `[base, ap)` 重建 free-list；
- snapshot block 耗尽触发 `SNAPSHOT OVERFLOW`；
- 正在被分配的 continuation/快照在无 safepoint 区间完成 owner/stack 链接。

### 4.4 boundary 状态切换

- 每次 boundary-call 在 scheme caller frame 的 per-call raw `boundary-state` 槽中
  保存 live-map/ctx/seg/slim/sfp/heap-ap/heap-lim，并把槽地址写入 per-process
  `ctx.wc-boundary-state`；
- L2 manifest 的显式 `state-param` 槽接收稳定的 per-process `ctx` 句柄；rt helper
  从 `ctx.wc-boundary-state` 读取当前槽，`may-gc?` 返回后重新加载；
- GC 搬移活动栈 A/B 时，复制边界槽到新栈帧并更新 `ctx.wc-boundary-state` 与新槽的
  seg/slim/sfp/heap 字段；
- 每次 boundary-call 进入时把当前 scheme seg/slim/sfp/heap-ap/heap-lim 发布到
  per-process `ctx.wc-scheme-*` 稳定镜像；
- rt 返回后从 `ctx.wc-scheme-*` 恢复 scheme 现场；`ctx.wc-boundary-state` 继续用于
  rt `may-gc?` helper 与 GC 搬栈定位活动槽；
- `x22 ctx` 固定角色保存 per-process context；状态/返回路径不依赖 image-global
  cell，多进程各自持有独立 ctx/栈/heap。

## 5. 不变量

| ID | 不变量 |
|---|---|
| SS1 | 状态布局/偏移/type code/flags 在 compiler layout 与 runtime ABI 两侧一致，由 golden 测试锁定 |
| SS2 | prompt/winder/mark/continuation/snapshot 的 value 字段与 GC 扫描窗口一致；raw 字段不进 GC 根 |
| SS3 | continuation 应用前必须校验目标 prompt/extent/one-shot；非法状态 trap，不静默覆盖栈 |
| SS4 | snapshot 只能由唯一 continuation owner 持有；GC mark/sweep 后 free-list 块不残留可达引用 |
| SS5 | 活动栈搬移更新所有外部状态引用（ctx.wc-boundary-state / 新边界槽字段 / prompt.seg / world-context）；snapshot arena immobile 不搬移 |
| SS6 | 所有状态转移点必须是 safepoint/return-point 或 leaf 操作；活值在 home 槽，寄存器不是根 |
| SS7 | runtime 状态逻辑用 rt 源模块实现；compiler lowering 不承载复杂状态机 asm |
| SS8 | 模块 init/global roots/控制全局全部进入可打印确定性顺序并登记 root |
| SS9 | boundary-state/world-context/runtime-state 字段契约与 rt 侧宏常量一致 |
| SS10 | snapshot 后端可替换；上层 prompt/winder/mark/continuation 语义不依赖 snapshot 具体布局 |

## 6. 测试结构与覆盖

`rebuild/scheme/state/tests/`：

- `layout-golden-test.rkt`：布局表完整性/唯一性/对齐/范围，`rt-abi` 共享槽派生，
  `value-abi.rt` / `state-abi.rt` 逐字生成校验，rt 宏展开常量检查；
- `runtime-module-manifest-test.rkt`：runtime `.rt` 模块清单与文件存在性；
- `runtime-abi-manifest-test.rkt`：编译后的 runtime modules 作为 rt world-artifact，
  用 helper manifest 校验实际 L1 code exports；
- `runtime-rt-qemu-test.rkt` / `runtime-rt-stress-qemu-test.rkt`：独立 runtime
  模块经 rt pipeline 编译后运行 init/alloc/segment/context/GC、active/frozen
  segment、underflow、50 次 semispace 翻转与精确 root 扫描。

相关集成覆盖：

- 控制与快照：`scheme/tests/qemu/continuation-qemu-test.rkt`；
- 值对象/GC/边界：`scheme/tests/qemu/{object,record,symbol,number-hash}-qemu-test.rkt`、
  `scheme/tests/driver/boundary-reloc-test.rkt`；
- 语法与 L2 boundary：`scheme/tests/syntax/`、`rt/tests/syntax/`；
- 测试路由与分组：`../testing.md`。

状态测试使用稳定的可打印输入/期望或 QEMU 输出，不依赖随机压力。
