# rebuild 总体架构

## 1. 分层结论

```text
                      ┌──────────────────────────────────────────────────┐
                      │ frontend layer                                   │
                      │  independent rt reader / scheme reader           │
                      │  mixed-reader selector                           │
                      │  shared macro frontend + module-graph            │
                      │  Racket-hosted phase evaluator / transformers    │
                      └──────────────────────┬───────────────────────────┘
                                             │ macro-program（可打印 syntax +
                                             │ module-graph + phase-store）
                      ┌──────────────────────▼───────────────────────────┐
                      │ language layers                                  │
                      │  rt language frontend + rt runtime sources       │
                      │  scheme frontend/lower/boundary + runtime        │
                      │  scheme/state（复杂语言状态）                     │
                      └──────────────────────┬───────────────────────────┘
                                             │ core IR / boundary manifest /
                                             │ printable s-exp 数据
                      ┌──────────────────────▼───────────────────────────┐
                      │ rt foundation layer                              │
                      │  common / flow / core / backend / linker / boot  │
                      │  world / image-plan / boundary runtime            │
                      └──────────────────────────────────────────────────┘
```

核心原则：

1. **前端是独立大层**：
   - rt 与 scheme 各自拥有完整独立 reader（词法/datum/module/loader），不共享
     reader 核心或语言策略参数；
   - mixed-reader 只做顶层 header/语言选择与分派，不解析 datum；
   - 共享宏前端负责 scope/hygiene/phase、宏展开、宏协议投影和模块图；
   - phase 1 代码由宿主 Racket 解释执行，transformer 是宿主 Racket 过程，
     展开结果与下游数据保持可打印 s-exp。
2. **rt 是底层支持和编译器实现基础**：
   - rt 语言本身（无 GC、raw 内存、显式类型/place/inline asm）是低层实现语言；
   - 共享编译器实现（s-exp 数据、诊断、模块图、宏前端、flow、core IR、
     cfg/liveness/allocate/spill/frame/emit/relax/image、world-artifact/linker/
     boot/image-plan、boundary 协议）属于 rt 层；
   - rt 语言前端也属于 rt 层。
3. **scheme 构建在 rt 上，并以 rt 作为 runtime 实现语言**：
   - scheme 前端把源码降到共享 core IR + boundary manifest；
   - scheme runtime 的对象/数字/hash/符号/GC/状态 helper 都写成 `.rt` 源模块，
     由 rt 前端/后端编译进 scheme 镜像的 rt world；
   - scheme 不把复杂状态逻辑退化为编译器内联 asm 或宿主 Racket 运行时。
4. **scheme 复杂语言状态隔离**：
   - 状态布局、状态转移、GC 根与快照、边界状态统一在 `scheme/state/`；
   - 实现、测试、设计入口分别为 `scheme/state/{compiler,runtime,tests}` 与
     `design/scheme-state.md`。
5. **单向依赖**：
   - `scheme -> rt`；
   - `rt` 绝不依赖 `scheme` 的模块、类型、状态布局或语义；
   - 跨世界只允许 scheme -> rt，参数/返回值仅 raw 标量/地址（由 boundary
     manifest 描述转换）。

## 2. 实现语言与执行角色

| 概念 | 所在层 | 说明 |
|---|---|---|
| 编译器实现代码 | `rt/compiler/` + 各语言 `*/compiler/` | 宿主 Racket 实现的纯 pass/驱动；产出可打印 s-exp / 目标镜像 |
| 宏展开期执行 | `rt/compiler/macro/` | 宿主 Racket 直接解释 phase core、执行 transformer；不进入目标代码 |
| 编译目标/低层 runtime | `rt/runtime/` + rt 前端 | rt 源语言；raw 内存、对象头/扫描原语、trap、boot/world init |
| scheme runtime 实现 | `scheme/runtime/` + `scheme/state/runtime/` | 用 rt 源文件实现 scheme 对象、GC、控制/状态、边界 helper |
| scheme 复杂状态契约 | `scheme/state/compiler/` + `scheme/state/runtime/` | 编译器侧布局/元数据/降低 + rt 侧状态机/扫描/分配/恢复 |

`rt/compiler/` 不是“用 rt 语言写的编译器”，而是编译器实现基础与 rt world
profile 所在层；runtime 库则使用 rt 源语言实现。

## 3. 编译流水线

```text
source (.rt / .scm)
  -> independent rt reader / scheme reader
       （混合源文件由 mixed-reader 仅按 header/语言标签分派）
  -> normalized module syntax（shorthand module、default syntax require、
     相对 require 路径解析、文件依赖列表）
  -> shared macro frontend（rt/compiler/macro）:
       expand-program -> module-graph / macro-graph / phase-store
       expand-module  -> macro-module（宏定义/绑定/接口 + language syntax）
  -> macro-program
  -> per-language frontend:
       rt/frontend:     declare -> parse -> check -> optimize -> storage -> lower
       scheme/compiler: declare -> parse -> closure -> lower
                        （状态相关走 scheme/state/compiler）
  -> 可打印 core IR
  -> 共享后端 rt/compiler/core + profile:
       verify -> dce -> cfg -> liveness -> ... -> frame -> emit -> relax
  -> world-artifact / section-table linker / image-plan
  -> QEMU / 硬件

scheme runtime/state 源文件
  -> 作为 rt 模块进入 rt world
  -> backend 编译为 rt-text / rt-data 等 section
  -> scheme compiler 通过 boundary manifest 调用
```

## 4. 模块与数据契约

- 前端分层与 reader/macro/mixed-reader 详细契约见 `frontend-layer.md`；
- 独立 reader：`rt/frontend/reader/` 与 `scheme/compiler/reader/` 各自完成
  词法、datum、module 规范化、默认语法模块注入、相对路径解析与 loader；
- mixed-reader：`scheme/compiler/mixed-reader.rkt` 只扫描顶层 span/header 并
  委托对应 reader，负责按语言分区默认模块与去重；
- 共享宏前端：`rt/compiler/macro/` 只处理 macro/phase 空间与共享 module-graph；
  `require`/`provide` 形式保留到语言语法中，由 rt/scheme 各自投影
  value/type/label；
- 共享 module graph：`rt/compiler/common/module-graph.rkt` 记录完整模块节点与
  require 边（form/spec/phase/origin/replace?/form-index）；宏图、语言 import
  投影与跨世界依赖都是该图的只读投影；
- `macro-program` 是跨语言前端交接物：source-order、expansion-order、modules、
  module-graph、macro-graph、phase-store；
- 跨世界连接按 `link-layer.md` 分为 L1 raw 符号/ABI、L2 scheme boundary
  manifest、L3 boot/image-plan；三层字段不得混入彼此；
- 所有阶段之间交换可打印 s-exp，pass 是纯函数；诊断是数据，只在 driver/CLI
  边界抛异常；
- core IR 与 backend 共享，scheme 专属 op/元数据通过显式 profile 扩展点登记；
- `world-artifact`、section 表、`init-desc`/`__init`、linker 属于
  `rt/compiler` 基础；scheme section 内容与 state 元数据由 `scheme/state` 生成。

## 5. 运行时边界

```text
scheme values (tagged, GC managed)  │  boundary manifest (raw scalar/addr/void)
────────────────────────────────────┼────────────────────────────────────────
scheme heap / stack / snapshot      │  raw rt stack / arena
scheme GC roots & live-map          │  rt 只做 raw 扫描/复制/分配原语
scheme state objects (prompt/... )  │  rt 不识别这些语义，只按 raw 字段/契约扫描
```

规则：

- scheme -> rt 只有 compiler-managed `boundary-call`（或显式 raw helper 调用）；
- rt 不长期保存 scheme 指针/值；GC 根只在 scheme world 的栈/全局/snapshot；
- scheme 对象布局和 GC 扫描窗口由 `scheme/state`（布局）与 `scheme/runtime`
  （对象库）定义，rt GC/core 只消费可打印描述/宏常量与扫描入口；
- scheme runtime 与状态 helper 用 rt 源文件实现，由 rt 前端编译。

## 6. 目录与依赖方向

| 目录 | 层 | 可依赖 |
|---|---|---|
| `rebuild/rt/compiler/common/` | 共享数据、诊断、模块协议/图、路径/phase | 仅标准库/自身 |
| `rebuild/rt/compiler/macro/` | 共享宏前端、phase 解释器、宏协议投影 | `rt/compiler/common`、`rt/compiler/core`（L1 数据） |
| `rebuild/rt/frontend/` | 独立 rt reader + rt 语言前端 + rt program 分析 | `rt/compiler/**` |
| `rebuild/rt/compiler/{flow,core,backend,driver}/` | flow、共享 core/backend、L1/L3、rt profile/driver | 仅标准库/自身；不得依赖 scheme |
| `rebuild/rt/runtime/` | rt 低层 runtime（rt 源） | rt ABI/raw 原语；不得依赖 scheme |
| `rebuild/scheme/compiler/` | 独立 scheme reader + mixed-reader、scheme parse/closure/lower/boundary/backend/driver | `rt/compiler/**`、`scheme/state/compiler/**` |
| `rebuild/scheme/runtime/` | scheme 一般 runtime（rt 源） | rt 低层原语、state 接口 |
| `rebuild/scheme/state/compiler/` | scheme 状态布局/降低/元数据 | `rt/compiler/**` |
| `rebuild/scheme/state/runtime/` | scheme 状态/GC/快照/控制（rt 源） | rt 低层原语、scheme runtime 对象布局 |
| `rebuild/scheme/state/tests/` | 状态专项测试 | 上述模块 + rt driver/linker |

禁止：

- `rt/**` require `scheme/**`；
- rt/scheme 共享 reader 核心或通过语言策略参数复用同一 reader 实现；
- scheme 通用 runtime 里出现 continuation/prompt/winder/mark/snapshot 状态实现；
- 编译器在 lowering 里硬编码整段状态机 asm；
- 宏前端读写语言 value/type/label 语义。

## 7. 顶层不变量

| ID | 不变量 |
|---|---|
| RA1 | rt 层不依赖 scheme；scheme 只通过 raw boundary 调用 rt |
| RA2 | rt 低层 runtime 与共享 backend 不识别 scheme tagged value/closure/控制语义 |
| RA3 | scheme runtime/state helper 以 rt 源文件实现，并随 rt 前端/后端编译 |
| RA4 | scheme 复杂语言状态只在 `scheme/state/` 实现与测试，设计以 `design/scheme-state.md` 为准 |
| RA5 | 阶段间数据可打印、确定顺序；诊断只在 driver 边界转异常 |
| RA6 | 当前 bounded-snapshot 后端被隔离在 `scheme/state/runtime/snapshot.rt` 与 `state/compiler/snapshot-lower.rkt` 后方，可替换而不改上层控制语义 |
| RA7 | rt/scheme reader 完整独立；mixed-reader 只做 header 选择与分派 |
| RA8 | 宏前端只处理 macro/phase；phase 1 由宿主 Racket 解释执行；下游数据保持可打印 s-exp |
