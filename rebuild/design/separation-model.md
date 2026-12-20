# rt / scheme 分离模型与边界状态契约

本文件描述 rt world 与 scheme world 的语言/ABI 差异、跨世界边界状态协议，以及
必须保持的隔离不变量。

## 1. 语言与 ABI 差异

| 维度 | rt world | scheme world |
|---|---|---|
| 调用语义 | 静态 `call`/`tailcall`；间接调用使用 raw function-pointer descriptor `call-ptr`/`tailcall-ptr` | 静态 `call`/`tailcall` 到 Scheme code label；动态调用走 closure `app`/`app-list`/`tailcall-app`/`tailcall-app-list` |
| 帧头 | 24B raw header：`SFP[0]=ret`、`SFP[1]=no-scan`、`SFP[2]=parent-off` | 16B header：`SFP[0]=ret`、`SFP[1]=parent-off` |
| 栈模型 | rt 分段 raw stack，带 `underflow_entry` 与 `abi-seg-ap/lim` | 固定单 Scheme stack，可在 A/B 块间由 GC 搬移，无 rt 分段 overflow/underflow 路径 |
| 值与 GC | 无 GC、无 tagged value、无 live-map/root 语义 | tagged value、closure、精确 GC、code-desc/live-map/global roots/snapshot/control 状态 |
| 局部 helper | rt artifact 自带 `underflow_entry` / `stack-fault` | scheme artifact 自带 `scheme-stack-fault` / `scheme-trap` / `scheme-snapshot-fault` |
| 跨世界调用 | 只看到 raw code/data/anchor export/import 与 raw ABI | 通过 L2 boundary manifest 描述参数/结果转换、`state-param`、`leaf`/`may-gc?` |

scheme backend profile 不定义 `call-ptr` / `tailcall-ptr`；这两个 op 只属于 rt
profile。scheme 的 `backend/emit/call.rkt` 只实现 16B 帧头与固定栈的直接
`call`/`tailcall`/`ret`。

## 2. 隔离规则

1. **profile 隔离**：scheme profile 不定义 rt 专属 op；跨世界只通过显式
   boundary/runtime ABI。
2. **helper label 隔离**：scheme 与 rt 的本地 helper label 带 world 前缀；scheme
   不引用 rt 局部 `rt-stack`/`underflow_entry`/`stack-fault`，rt 不引用 scheme
   本地 helper。
3. **boundary 状态所有权**：
   - rt 根帧基址从共享 `world-context.wc-rt-sfp` 读取；
   - per-call `boundary-state` 槽留在 scheme caller frame 中并随活动栈搬移；
   - 当前槽地址保存在 per-process `world-context.wc-boundary-state`（经固定
     `ctx` 访问），不放在 image-global 可变 cell；
   - `state-param` 传入稳定的 per-process `ctx` 句柄，rt helper 从
     `ctx.wc-boundary-state` 读取/重载当前 boundary-state。
4. **显式 state 参数**：所有 boundary-call 的 `state-param` 必须显式声明
   （L2 manifest 或 `scheme/state/compiler/gc-abi.rkt` 常量），不使用 hidden-last
   约定。
5. **GC 标记语义**：`leaf` 调用不发布 return-point live-map；`may-gc?` 调用发布
   live-map 并必须提供整数 `state-param`。
6. **global roots 边界**：`scheme-global-roots` 只包含 scheme value globals；
   boundary-state 槽是 scheme caller frame 的 raw 槽，不进入 global roots。
7. **L1/L3 校验**：拒绝重复 world 标签、重复 local label、anchor 与 local label
   冲突；image-plan 校验 boot section 属于 boot ref 所在 world。

## 3. 所有权模型

### 3.1 World 与共享上下文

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
```

共享世界上下文（208B，16B 对齐）：

```text
scheme 字段         scheme-seg/slim/sfp/heap-lim/heap-ap/live-map（0..40）
rt 字段             rt-seg/slim/sfp/arena-lim/arena-ap（48..80）
scheme 状态/栈/快照（88..184）
per-process ctx     wc-boundary-state（192）
```

布局由 `rt/compiler/core/rt-abi.rkt` 与
`scheme/state/compiler/layout.rkt` 数值对齐并由 golden 测试锁定。

### 3.2 scheme -> rt boundary call 协议

```text
scheme caller frame
  - 分配 raw boundary-state 槽（64B）：live-map/ctx/scheme 寄存器现场
  - 把该槽地址写入 per-process ctx.wc-boundary-state

rt 根帧
  - 帧基址取 world-context wc-rt-sfp
  - 写 rt 24B raw header 和 raw 8B 参数
  - 按 L2 manifest 的显式 state-param 下标写入 per-process ctx 句柄（若有）
  - 切换 rt 固定角色寄存器，检查 rt 帧空间，跳转目标

rt 调用期间的 GC（may-gc? slow path）
  - rt helper 通过 ctx.wc-boundary-state 取得当前 boundary-state
  - GC 搬移 scheme 活动栈时：
      * 新槽内容随帧复制到新栈块；
      * 更新 ctx.wc-scheme-seg/slim/sfp 以及 ctx.wc-boundary-state = new-bstate；
      * 更新新槽内的 bs-scheme-seg/slim/sfp 字段；
      * 更新 heap ap/lim 到 ctx 与新槽；
  - rt helper 在 GC 返回后从 ctx 重新加载 current boundary-state

rt 返回
  - boundary 入口已把当前 scheme 角色发布到稳定 ctx.wc-scheme-* 镜像
  - 把 rt 角色写回 world-context
  - 从 ctx.wc-scheme-* 恢复 scheme seg/slim/sfp/heap 寄存器
  - 返回 scheme ret-label（ctx.wc-boundary-state 继续供 rt helper/GC 定位活动槽）
```

约束：

- **non-reentrant**：一个 scheme world/process 同一时刻只有一个活动 boundary call。
  rt 不回调 scheme；若扩展重入，必须显式设计 per-context boundary-state 栈/prev
  链而不是回到 image-global 可变 cell。
- **per-process**：不同进程拥有各自 `ctx`/栈/heap，boundary-state 指针保存在
  `ctx.wc-boundary-state`，互不覆盖。
- **GC 搬迁**：活动栈 A/B 搬移时更新 `ctx.wc-boundary-state`、
  `ctx.wc-scheme-*` 与新槽 seg/slim/sfp/heap 字段；旧槽不作为镜像依赖。
- **snapshot restore/abort**：helper 把目标 sfp 发布到 `ctx.wc-scheme-sfp`、交付值
  发布到 `ctx.wc-rt-rv`；返回路径只读稳定 ctx 镜像，不依赖可能被切片覆盖的 caller
  frame 临时槽。
- **state-param**：`#f` 表示没有 state 形参；整数下标槽接收 per-process `ctx`
  句柄（raw 8B），不是可搬移的 boundary-state 地址。
- **label 命名**：跨世界本地 helper 不共享同名 label。

### 3.3 scheme 内部 GC slow path

scheme alloc/app 的 GC slow path 目标 `(scheme.gc gc-collect-boundary)` 是 rt
语言函数，使用 rt raw ABI：

```scheme
;; scheme/state/compiler/gc-abi.rkt
symbol       (scheme.gc gc-collect-boundary)
frame-size   32
param[0]     offset 24, raw 8
state-param  0      ; explicit per-process ctx handle
```

该导出定义在 `scheme/state/runtime/gc.rt`；compiler 侧常量与 runtime helper
manifest/rt exports 校验保持一致。

## 4. 实现组织

- **状态 compiler/runtime 分离**：
  - `scheme/state/compiler/{control-lower,snapshot-lower,boundary-state}.rkt` 生成
    状态机 lowered core IR / boundary-call / 三个 leaf op；
  - `scheme/compiler/lower/control.rkt` 只做参数个数/诊断校验并转发；
  - `scheme/compiler/backend/emit/scheme.rkt` 只保留 alloc/trap/runtime-helpers；
  - `scheme/state/compiler` 不依赖 `scheme/compiler`；
  - `scheme/state/runtime/{control,snapshot,roots,boundary,gc}.rt` 承载策略实现。
- **runtime helper manifest 单源**：
  - `scheme/compiler/boundary/helpers.rkt` 登记 116 个 objects/numbers/hash/symbol
    helper；
  - `scheme/state/compiler/runtime-helpers.rkt` 登记 control/snapshot state helper；
  - `emit-runtime-helper-call!` 只消费 manifest；lowering 调用点只传实参；
  - driver 对编译后的 rt world exports 校验全部 helper ABI。
- **布局单源**：
  - `rt/compiler/core/rt-abi.rkt` 拥有冻结 raw 块（world-context/init-desc/
    rt stack/arena）；
  - `scheme/state/compiler/layout.rkt` 派生 scheme/state/value 布局；
  - `layout-runtime.rkt` 生成 `value-abi.rt` 与 `state-abi.rt`，golden 测试锁定。
- **L1/L3 连接**：
  - L1 `validate-world-links` 校验 artifact/section/export/import、kind/ABI、
    self-import、重复 label/world 与 anchor materialization；
  - L3 `validate-image-plan` 校验 world 集合、boot/entry/init-desc/context 引用、
    冻结块 size/align、section 顺序与 boot section 所有权；
  - `scheme/state/compiler/world-init.rkt` 生成 scheme boot/dual-world `__init`/
    init-desc/context 与 boot-owned memory sections。

## 5. 不变量

| ID | 不变量 |
|---|---|
| SEP1 | scheme profile 不定义 rt 专属 op（`call-ptr`/`tailcall-ptr` 等）；跨世界只通过显式 boundary/runtime ABI |
| SEP2 | scheme world 不直接引用 rt 局部 label（`rt-stack`/`underflow_entry`/`stack-fault`）；跨世界只引用 L1 import/export 或共享 `world-context` 契约字段 |
| SEP3 | rt 不解释 scheme tagged value、closure、continuation/control 语义；rt GC 只按显式 ABI 读取 boundary-state/live-map/栈根元数据执行 raw 扫描与搬移 |
| SEP4 | 所有 boundary-call 的 state-param 必须显式（manifest 或 scheme 内部 gc-abi 常量），禁止 hidden trailing 约定 |
| SEP5 | scheme 与 rt 的 local helper label 命名按 world 隔离；链接器拒绝重复 local label/world label |
| SEP6 | scheme boundary-state 槽由 scheme caller frame 拥有并随活动栈搬移；当前地址保存在 per-process `ctx.wc-boundary-state`，GC 搬栈时更新；不使用 image-global 可变 cell |
| SEP7 | 复杂控制状态归属 `scheme/state/`；runtime 策略在 `.rt` 模块，compiler 只保留登记的最小 leaf op |
