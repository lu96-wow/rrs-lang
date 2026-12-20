# rt / scheme 分离模型与边界状态契约

> 状态：本文件记录当前已落地的分离边界、明确保留的语言/ABI 差异，以及尚未迁移的
> 过渡项。目标是让“语言差异”和“耦合错误”不再混在一起。

## 1. 结论：哪些是语言差异，哪些是耦合错误

### 1.1 保留的语言 / ABI 差异（不是 bug）

| 维度 | rt world | scheme world |
|---|---|---|
| 调用语义 | 静态 `call`/`tailcall`；需要间接调用时用 raw function-pointer descriptor `call-ptr`/`tailcall-ptr` | 静态 `call`/`tailcall` 到 Scheme code label；动态调用走 closure `app`/`app-list`/`tailcall-app`/`tailcall-app-list`；**不设计 raw function-pointer 调用语义** |
| 帧头 | 24B raw header：`SFP[0]=ret`、`SFP[1]=no-scan`、`SFP[2]=parent-off` | 16B header：`SFP[0]=ret`、`SFP[1]=parent-off` |
| 栈模型 | rt 分段 raw stack，带 `underflow_entry` 与 `abi-seg-ap/lim` | 固定单 Scheme stack（GC 可在 A/B 块间搬移），没有 rt 分段 overflow/underflow 路径 |
| 值与 GC | 无 GC、无 tagged value、无 live-map/root 语义 | tagged value、closure、精确 GC、code-desc/live-map/global roots/snapshot/control 状态 |
| 局部 runtime helper | rt artifact 自带 `underflow_entry` / `stack-fault` | scheme artifact 自带 `scheme-stack-fault` / `scheme-trap` / `scheme-snapshot-fault` |
| 跨世界调用 | 只看到 raw code/data/anchor export/import 与 raw ABI | 通过 L2 boundary manifest 描述参数/结果转换、`state-param`、`leaf`/`may-gc?` |

因此 scheme backend profile **不包含** `call-ptr` / `tailcall-ptr` op；这两个 op 只在
rt profile 中存在。scheme 的 `backend/emit/call.rkt` 只实现 scheme 16B 头与固定栈的
直接 `call`/`tailcall`/`ret`。

### 1.2 本轮修复的耦合错误

1. **删除 scheme 的 `call-ptr`/`tailcall-ptr`**：之前 scheme profile 复制了 rt 的
   emitter，导致 16B scheme 帧头与 24B rt 帧头/分段栈混用。
2. **scheme/rt helper label 分离**：scheme 固定栈溢出走 scheme 自己的
   `scheme-stack-fault`，不再引用 rt 的 `stack-fault`/`underflow_entry`。
3. **scheme boundary 不再直接访问 rt 局部 `rt-stack` 符号**：
   - rt 根帧基址从共享 `world-context.wc-rt-sfp` 读取；
   - per-call boundary-state 槽留在 scheme caller frame 中并随活动栈搬移，
     当前地址记录在 per-process `world-context.wc-boundary-state`（经固定
     `ctx` 访问），不再使用 image-global 可变 cell；
   - `state-param` 传入的是稳定的 per-process `ctx` 句柄，rt helper 从
     `ctx.wc-boundary-state` 读取/重载当前 boundary-state；
   - 不再占用 `rt-stack+56` 这种 rt 栈头隐式保留字。
4. **去掉 hidden-last state 参数约定**：boundary emitter 的 state-param 下标必须显式
   （来自 L2 manifest，或 scheme state 的内部 `gc-abi.rkt` 常量）。
5. **leaf/may-gc? lowering 语义对齐**：只有 `may-gc?` boundary call 在 lowering 侧发
   safepoint/发布 live-map；`leaf` 仍保存/恢复 per-call boundary-state 槽，但不写
   live-map。
6. **L1/L3 小校验补强**：拒绝重复 world 标签、重复 local label、anchor 与 local label
   冲突；image-plan 校验 boot section 属于 boot ref 所在 world。
7. **scheme GC global roots 只包含 scheme value globals**：boundary-state 槽是
   scheme caller frame 的 raw 槽，不进入 `scheme-global-roots`；其当前地址在
   `world-context.wc-boundary-state` 中由 GC 搬栈时更新。

## 2. 分离后的所有权模型

### 2.1 World / 连接层

```text
rt world artifact
  - rt sections / raw code-data
  - L1 exports: rt runtime/helper 的 raw code/data/anchor
  - 不包含 scheme 状态、live-map、转换语义

scheme world artifact
  - scheme code/data/metadata sections
  - scheme 自有 runtime helpers 与 per-process control/state globals
    （boundary-state 槽本身在 scheme 栈帧中）
  - 只通过 L1 imports 引用 rt world 的导出符号
  - 通过 L2 manifest 描述 scheme -> rt 调用转换/state-param/flags

共享世界上下文（冻结 208B，尾部 8B padding 保持 16B 对齐）
  - scheme 字段：scheme-seg/slim/sfp/heap-lim/heap-ap/live-map（0..40）
  - rt 字段：rt-seg/slim/sfp/arena-lim/arena-ap（48..80）
  - scheme 状态指针/栈/快照字段（88..184）
  - per-process 当前 boundary-state 指针：wc-boundary-state（192）
  - 布局由 rt-abi.rkt 与 scheme/state/compiler/layout.rkt 数值对齐
```

### 2.2 scheme -> rt boundary call 协议

```text
scheme caller frame
  - 分配 raw boundary-state 槽（64B）：live-map/ctx/scheme 寄存器现场
  - 把该槽地址写入 per-process ctx.wc-boundary-state

rt 根帧
  - 帧基址取 world-context wc-rt-sfp（不引用 rt-stack label）
  - 写 rt 24B raw header 和 raw 8B 参数
  - 按 L2 manifest 的显式 state-param 下标写入稳定的 per-process ctx 句柄（若有）
  - 切换 rt 固定角色寄存器，检查 rt 帧空间，跳转目标

rt 调用期间的 GC（may-gc? slow path）
  - rt helper 通过 ctx.wc-boundary-state 取得当前 boundary-state
  - GC 搬移 scheme 活动栈时：
      * 新槽内容随帧复制到新栈块；
      * 更新 ctx.wc-scheme-seg/slim/sfp 以及 ctx.wc-boundary-state = new-bstate；
      * 更新新槽内的 bs-scheme-seg/slim/sfp 字段；
      * 更新 heap ap/lim 到 ctx 与新槽；
  - rt helper 在 GC 返回后从 ctx 重新加载 current boundary-state（stable handle）

rt 返回
  - 从 ctx.wc-boundary-state 取回当前 boundary-state 指针
  - 把 rt 角色写回 world-context
  - 从 boundary-state 恢复 scheme ctx/seg/slim/sfp/heap 寄存器
  - 返回 scheme ret-label
```

约束：

- **non-reentrant**：一个 scheme world/process 同一时刻只有一个活动 boundary call。
  rt 不得回调 scheme；未来支持重入时必须显式设计 per-context boundary-state 栈/
  prev 链（不能回到 image-global 可变 cell）。
- **per-process 而非 image-global**：当前 boundary-state 指针在
  `ctx.wc-boundary-state`；不同进程拥有各自 `ctx`/栈/heap，因此多进程互不覆盖。
- 若 rt GC 触发 scheme 活动栈 A/B 搬移，GC 必须更新
  `ctx.wc-boundary-state = new-bstate` 以及新槽内的 seg/slim/sfp/heap 字段；旧槽
  不再作为镜像依赖。rt 侧仅持有稳定的 `ctx` 句柄，may-gc? helper 在 GC 返回后
  必须从 `ctx.wc-boundary-state` 重载 boundary-state。
- `state-param` 永远显式；`#f` 表示该 rt 调用没有 state 形参（leaf 也可为 `#f`），
  被调 rt 函数的 ABI 由 L1 export 描述，由 L2 diagnostics 校验。整数 state-param
  槽接收 per-process `ctx` 句柄（raw 8B），而不是可搬移的 boundary-state 地址。
- scheme 与 rt 的本地 helper label 必须带 world 前缀，不能依赖同名 local label 跨
  world 共享。

### 2.3 scheme 内部 GC slow path

scheme alloc/app 的 GC slow path 目标 `(scheme.gc gc-collect-boundary)` 是 scheme
state 侧选择的 runtime entry，编译成 rt-language 函数，因此调用帧使用 rt raw ABI：

```scheme
;; scheme/state/compiler/gc-abi.rkt
symbol       (scheme.gc gc-collect-boundary)
frame-size   32
param[0]     offset 24, raw 8
state-param  0      ; explicit index; receives per-process ctx handle, no hidden-last
```

迁移 scheme runtime/state `.rt` 后，driver 应通过 `boundary-exports`/L1 export 校验
该内部 entry 的 ABI；当前常量是 compiler-side 冻结契约，用于在 runtime 存在前保持
emit 可测试。

## 3. 尚未迁移 / 仍需收敛的耦合（明确标注）

1. **scheme runtime/state `.rt` 首轮迁入 + scheme driver/L3 多 world 已闭环**：
   - `scheme/runtime/{objects,numbers,hash,trap}.rt` 与
     `scheme/state/runtime/{state-abi,context,init,alloc,segment,gc,world_init}.rt`
     已迁入 rebuild 路径，删除全部旧 `boundary-export`，`object-alloc` 使用显式
     per-process `ctx` state 参数；
   - runtime 源模块清单统一由 `scheme/compiler/runtime-sources.rkt` 维护，
     scheme driver 与 `scheme/state/tests` 共用同一列表并全部编入真实 rt world
     （`state/tests/runtime-module-manifest-test.rkt` 防止 .rt 文件漏登记）；
   - `state/runtime/init.rt` 的 `scheme-init-from-desc` 是真实 boot 初始化；
     `state/runtime/world_init.rt/scheme-world-init` 仅保留 init-desc 入口并委托
     给它。`context.rt`/`alloc.rt`/`segment.rt` 作为 raw helper 编入真实 rt world
     并由 state runtime 测试覆盖；compiler-generated boundary/snapshot/allocation
     路径仍为 inline leaf 操作或 `objects.rt`，hot-path 接入属于后续迁移；
   - 通过 rt pipeline 编译并新增 QEMU runtime/GC/stress 测试；helper manifest
     在 `state/tests/runtime-abi-manifest-test.rkt` 与实际 rt exports 校验通过；
   - 新增 `scheme/compiler/program.rkt`（多模块分析/合并/`__scheme-start`）、
     `driver.rkt` 与 `api.rkt`：scheme world 与 rt runtime world 分别生成
     `world-artifact`，scheme world 显式 import rt exports，经 L1 校验与 L3
     `image-plan` / `compose-image` 组合并运行 QEMU；`state/compiler/world-init.rkt`
     负责 scheme boot stub、dual-world `__init`、init-desc 与 boot-owned memory
     sections；
   - 已迁移并通过：backend/constant/object/record/symbol/number-hash/continuation/
     tco/function-value/module-init/multi-module QEMU 测试与 driver/world 序列化测试；
   - 混合语言 reader 已实现（`scheme/compiler/mixed-reader.rkt`）；driver 支持同源
     混写 rt 模块 + `#:rt-manifests` 外部 L2 manifest（`driver/cross-world-test.rkt`
     QEMU 通过），并在编译前对照 rt exports 校验；
   - `state/compiler/roots-lower.rkt` 已接管控制全局 cells、symbol intern table
     常量与 `scheme-global-roots` 元数据生成；module init / `__scheme-start` 的
     lowering 编排仍在 `compiler/lower.rkt`；
   - 仍待拆分/补齐：`state/runtime/{control,snapshot,roots,boundary}.rt`（策略仍在
     `state/compiler/`）、module-init/`__scheme-start` 编排迁入 roots-lower、以及
     boundary/syntax-qemu 旧用例按新 L2 manifest 语义重写迁移。
2. **built-in primitive helper ABI 已收口（过渡调用签名待清理）**：新增
   `scheme/compiler/boundary/helpers.rkt`，以同一 `scheme-boundary-manifest` /
   `boundary-entry` 形状登记 116 个 objects/numbers/hash/symbol helper 的
   `args/ret/state-param/flags`；`emit-runtime-helper-call!` 只消费该表，
   `may-gc?` 的显式 state-param（`object-alloc` = 1，传入 per-process `ctx`）
   不再由 lowering 推导。
   `lower/{object,number,hash,symbol}.rkt` 现有 `rt-call!` 调用参数暂时保留为
   断言，用于交叉校验 manifest（不一致会在 lowering 失败）；迁移 runtime /
   拆 state 时再移除这层声明参数。
3. **状态 lowering/emit 已迁入 scheme/state，runtime 策略拆分是下一步**：
   - `scheme/state/compiler/control-lower.rkt` 承载 prompt/winder/mark/
     continuation 状态机 lowering；`scheme/compiler/lower/control.rkt` 只保留
     参数个数/诊断校验并转发；
   - `scheme/state/compiler/snapshot-lower.rkt` 承载 `state-get` 与
     snapshot-capture/resume/abort 的 leaf machine op 发射；
     `scheme/compiler/backend/emit/scheme.rkt` 仅保留 alloc/trap/runtime-helpers；
   - `scheme/state/compiler/boundary-state.rkt` 承载 boundary-call emitter，
     `scheme/compiler/backend/emit/boundary.rkt` 为 facade；
   - `scheme/state/compiler/{lowering-state,meta,layout,gc-abi,gc-meta,api}.rkt`
     提供 lowering-state/元数据/布局/公开接口；`scheme/state/compiler` 不再依赖
     `scheme/compiler`（`gc-meta -> meta` 已改为 state 内部依赖，接入
     `scheme/tests/architecture/layer-test.rkt` 回归检查）；
   - 仍待完成：`roots-lower.rkt`（module init/`__scheme-start`/global roots
     状态）与 `state/runtime/{control,snapshot,roots,boundary}.rt`；`snapshot-lower.rkt`
     中 leaf machine asm 将随 runtime 迁移替换为 rt helper。
4. **布局单源已落地（rt-abi → layout 表 → 生成 ABI 宏）**：
   - `rt/compiler/core/rt-abi.rkt` 是冻结 raw 块（208B world-context、176B
     init-desc 槽表、rt stack/arena）的唯一 owner；
   - `scheme/state/compiler/layout.rkt` 用声明表派生全部 binding/alist/lookup/
     `state-layout-constants`，共享槽从 `rt-abi` 派生；golden 测试校验对齐/范围/
     不重叠/全槽覆盖；
   - `layout-runtime.rkt` 从布局表生成 `scheme/runtime/value-abi.rt`（67 宏）与
     `state/runtime/state-abi.rt`（144 宏），golden 测试逐字比对 checked-in 文件；
   - runtime `.rt`（objects/numbers/hash/gc 等）与 lowering 的对象字段/偏移/
     immediate/tag 已改用生成宏或 layout 常量；snapshot-lower 的 control 标签也
     改引用 `lowering-state.rkt` 常量。
5. **L1/L3 深层校验仍缺**：data export 声明的 size/align 尚未对照实际 section 数据
   验证；image-plan 的 `entry` 仍只验证存在性，未强制与 `init-desc.entry` 一致。
   scheme 多模块 driver（type-code 分配、core 合并、global/init 去重）已实现。
6. **文档与测试范围**：布局/ABI/状态文档已同步到当前实现；测试按
   `rt / scheme 前端 / 语言核心 / 后端 / qemu-basic / qemu-continuation /
   qemu-runtime` 分类，局部验证入口与修改路径矩阵见 `design/testing.md`。

## 4. 不变量

| ID | 不变量 |
|---|---|
| SEP1 | scheme profile 不定义 rt 专属 op（`call-ptr`/`tailcall-ptr` 等）；跨世界只能通过显式 boundary/runtime ABI |
| SEP2 | scheme world 不直接引用 rt 局部 label（`rt-stack`/`underflow_entry`/`stack-fault`）；跨 world 只引用 L1 import/export 或共享 `world-context` 的契约字段 |
| SEP3 | rt 不解释 scheme tagged value、closure、continuation/control 语义；rt GC 只按显式 ABI 读取 boundary-state/live-map/栈根元数据执行 raw 扫描与搬移 |
| SEP4 | 所有 boundary-call 的 state-param 必须显式（manifest 或 scheme 内部 gc-abi 常量），禁止 hidden trailing 约定 |
| SEP5 | scheme 与 rt 的 local helper label 命名按 world 隔离；链接器拒绝重复 local label/world label |
| SEP6 | scheme boundary-state 槽由 scheme caller frame 拥有并随活动栈搬移；当前地址保存在 per-process `ctx.wc-boundary-state`，GC 搬栈时更新；不得使用 image-global 可变 cell，未来重入必须显式扩展 per-context 协议 |
| SEP7 | 方案的复杂控制状态目标归属 `scheme/state/`；迁移完成前，过渡位置必须在本文件与 README 中明确标注，不能伪装成已完成 |
