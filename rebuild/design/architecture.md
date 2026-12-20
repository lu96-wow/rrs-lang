# rebuild 总体架构

## 1. 分层结论

```text
                      ┌──────────────────────────────────────────────┐
                      │ scheme language layer                         │
                      │  reader/macro 展开后前端 + lower + boundary     │
                      │  scheme/runtime（rt 源文件实现）                 │
                      │  scheme/state（复杂语言状态，独立目录/测试/设计）  │
                      └──────────────────────┬───────────────────────┘
                                             │ core IR / boundary manifest /
                                             │ printable s-exp 数据
                      ┌──────────────────────▼───────────────────────┐
                      │ rt foundation layer                          │
                      │  compiler implementation infrastructure      │
                      │  common / macro / flow / core / backend      │
                      │  linker / boot / world / boundary runtime    │
                      │  rt language frontend + rt runtime sources   │
                      └──────────────────────────────────────────────┘
```

核心原则：

1. **rt 是底层支持和编译器实现基础**：
   - rt 语言本身（无 GC、raw 内存、显式类型/place/inline asm）是低层实现语言；
   - 共享的编译器实现基础设施（s-exp 数据、诊断、模块图、宏前端、flow、core IR、
     cfg/liveness/allocate/spill/frame/emit/relax/image、world-artifact/linker/boot、
     boundary 协议）属于 rt 层；
   - rt 前端也属于 rt 层。
2. **scheme 构建在 rt 上，并以 rt 作为 runtime 实现语言**：
   - scheme 语言前端把源码降到共享 core IR + boundary manifest；
   - scheme runtime 的对象/数字/hash/符号/GC/状态 helper 都写成 `.rt` 源模块，
     由 rt 前端/后端编译进 scheme 镜像的 rt world；
   - scheme 不能把复杂状态逻辑退化为编译器内联 asm 或宿主 Racket 运行时。
3. **scheme 复杂语言状态隔离**：
   - 状态布局/状态转移/GC 根与快照/边界状态统一在 `scheme/state/`；状态边界与所有权见 `scheme-state.md` 与 `separation-model.md`；
   - 实现、测试、设计都有独立入口（`scheme/state/{compiler,runtime,tests}` 与
     `design/scheme-state.md`）。
4. **单向依赖**：
   - `scheme -> rt`；
   - `rt` 绝不能 require/依赖 `scheme` 的模块、类型、状态布局或语义；
   - 跨世界只允许 scheme → rt 方向，参数/返回值仅 raw 标量/地址（由 boundary
     manifest 描述转换）。

## 2. 两种“实现语言”的区分

| 概念 | 所在层 | 说明 |
|---|---|---|
| 编译器实现代码 | `rt/compiler/` + 各语言 `*/compiler/` | 宿主语言（当前沿用 Racket）实现的纯 pass/驱动；产出可打印 s-exp / 目标镜像 |
| 编译目标/低层 runtime | `rt/runtime/` + rt 前端 | rt 源语言；提供 raw 内存、对象头/扫描原语、trap、boot/world init 等 |
| scheme runtime 实现 | `scheme/runtime/` + `scheme/state/runtime/` | **用 rt 源文件实现** scheme 对象、GC、控制/状态、边界 helper |
| scheme 复杂状态契约 | `scheme/state/compiler/` + `scheme/state/runtime/` | 编译器侧布局/元数据/降低 + rt 侧状态机/扫描/分配/恢复 |

注意：`rt/compiler/` 不是“用 rt 语言写的编译器”，而是**编译器实现基础归 rt 层所有**；
它承载语言无关/低层基础设施，供 rt 与 scheme 前端共用。runtime 库则确实使用 rt 源语言实现。

## 3. 编译流水线

```text
source (.rt / .scm)
  -> reader selector / language readers
  -> shared macro frontend (rt/compiler/macro)
  -> frontend-program 图（模块语言/角色/依赖/boundary 边/entry）
  -> per-language frontend:
       rt/frontend:     declare -> parse -> check -> optimize -> storage -> lower
       scheme/compiler: declare -> parse -> closure -> lower（状态相关走 scheme/state/compiler）
  -> 可打印 core IR
  -> 共享后端 rt/compiler/core:
       verify -> dce -> cfg -> liveness -> ... -> frame -> emit -> relax
  -> world-artifact / section-table linker / image
  -> QEMU / 硬件

scheme runtime/state 源文件
  -> 作为 rt 模块随统一前端进入 rt world
  -> backend 编译为 rt-text / rt-data 等 section
  -> scheme 编译器通过 boundary manifest 调用
```

## 4. 模块与数据契约

- 跨世界连接按 `design/link-layer.md` 分为 L1（raw 符号/ABI）、L2（scheme
  boundary manifest，位于 `scheme/compiler/boundary/`）、L3（boot/image composition，位于 `rt/compiler/core/`）；三层字段不得混入彼此；
- 所有阶段之间交换**可打印 s-exp**，pass 是纯函数；
- 诊断是数据 `(diagnostic ...)`，仅在 driver/CLI 边界抛异常；
- core IR 与 backend 是共享的，但 scheme 扩展点（状态指令/元数据/boundary-call）
  必须显式列出并在 schema/verify/liveness/emit 文档中登记；
- `frontend-program` 图仍是统一入口：按语言选择前端，scheme 依赖 rt 产生 boundary
  边并进入 rt world；
- `world-artifact`、section 表、`init-desc`/`__init`、linker 属于 rt/compiler 基础；
  scheme 的具体 section 内容与 state 元数据由 scheme/state 负责生成。

## 5. 运行时边界

```text
scheme values (tagged, GC managed)  │  boundary manifest (raw scalar/addr/void)
────────────────────────────────────┼────────────────────────────────────────
scheme heap / stack / snapshot      │  raw rt stack / arena
scheme GC roots & live-map          │  rt 只做 raw 扫描/复制/分配原语
scheme state objects (prompt/... )  │  rt 版本不识别这些语义，只按 raw 字段/回调扫描
```

规则：

- scheme → rt 只有 compiler-managed `boundary-call`（或显式 raw helper 调用）；
- rt 不长期保存 scheme 指针/值；GC 根只在 scheme world 的栈/全局/snapshot；
- scheme 对象布局和 GC 扫描窗口由 scheme/state（布局）与 scheme/runtime（对象库）
  定义，rt GC core 只消费可打印描述/宏常量与扫描入口；
- scheme runtime 与状态 helper 用 rt 源文件实现，经 rt 前端编译，不靠编译器生成
  大段状态机 asm。

## 6. 目录与依赖方向

| 目录 | 层 | 可依赖 |
|---|---|---|
| `rebuild/rt/compiler/` | rt 编译器实现基础 | 仅标准库/自身；不得依赖 scheme |
| `rebuild/rt/frontend/` | rt 语言前端 | `rt/compiler` |
| `rebuild/rt/runtime/` | rt 低层 runtime（rt 源） | rt ABI/raw 原语；不得依赖 scheme |
| `rebuild/scheme/compiler/` | scheme 前端/lowering | `rt/compiler`、`scheme/state/compiler` |
| `rebuild/scheme/runtime/` | scheme 一般 runtime（rt 源） | rt 低层原语、state runtime 接口 |
| `rebuild/scheme/state/compiler/` | scheme 状态布局/降低/元数据 | `rt/compiler`、`rt/frontend` 元数据约定 |
| `rebuild/scheme/state/runtime/` | scheme 状态/GC/快照/控制（rt 源） | rt 低层原语、scheme runtime 对象布局 |
| `rebuild/scheme/state/tests/` | 状态专项测试 | 上述模块 + rt driver/linker |

禁止：

- `rt/**` require `scheme/**`；
- scheme 通用 runtime 里出现 continuation/prompt/winder/mark/snapshot 状态实现；
- 编译器在 lowering 里硬编码整段状态机 asm（状态逻辑应落到 `scheme/state`）。

## 7. 顶层不变量

| ID | 不变量 |
|---|---|
| RA1 | rt 层不依赖 scheme；scheme 只通过 raw boundary 调用 rt |
| RA2 | rt 低层 runtime 与共享 backend 不识别 scheme tagged value/closure/控制语义 |
| RA3 | scheme runtime/state helper 以 rt 源文件实现，并随 rt 前端/后端编译 |
| RA4 | scheme 复杂语言状态只在 `scheme/state/` 实现与测试，设计以 `design/scheme-state.md` 为准 |
| RA5 | 阶段间数据可打印、确定顺序；诊断只在 driver 边界转异常 |
| RA6 | 当前 bounded-snapshot 后端被隔离在 `scheme/state/runtime/snapshot.rt` 与 `state/compiler/snapshot-lower.rkt` 后方，可替换为其它栈/快照后端而不改上层控制语义 |
