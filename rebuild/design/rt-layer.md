# rt 层：底层支持与编译器实现基础

## 1. 定位

rt 层是整个实现的地基：

- **低层语言与运行时**：无 GC、raw 内存、显式类型、place、inline asm；用于实现
  底层 runtime helper；
- **编译器实现基础**：语言无关的数据模型、诊断、模块协议/图、共享宏前端
  （Racket 实现的 phase 解释器/transformer）、flow、core IR、后端算法、
  world-artifact/linker/boot/image plan、boundary 协议；
- **rt 语言前端**：reader/declare/parse/check/optimize/storage/lower。

rt 层不包含：

- scheme tagged value、GC 根、closure/box/record/hash 语言语义；
- prompt/winder/mark/continuation/snapshot 等控制状态；
- scheme 模块 value/type 投影或 scheme 语法糖。

## 2. 目录结构

```text
rebuild/rt/
  compiler/
    common/       sexp/syntax/scope/module-path/module-spec/module-graph/topo/
                  diagnostic/error/compiler-site/phase/protocol-path
    macro/        共享宏前端：syntax/scope/hygiene/phase、module-graph/macro-graph、
                  expand-program/module-expand、宿主 Racket phase 解释器、
                  syntax-rules/syntax-case/quasiquote、宏协议投影
    flow/         stage 依赖/产出/诊断短路
    core/         IR/schema/verify/dce/cfg/liveness/weights/interference/
                  allocate/spill/spill-plan/materialize/frame/emit/relax/
                  image/linker/world/world-init/rt-abi/boot/riscv-api
    backend/      rt world profile：ops/frame ABI/emit handlers/helpers/metadata
    driver/       rt CLI/driver、world-artifact 文件 IO
  frontend/       独立 rt reader/loader + declare/parse/check/optimize/storage/lower
                  + 多模块投影与 core 合并
  runtime/        rt 源文件（.rt）：mem/boot/raw object/trap/allocator/world init
  tests/          common/flow/core/backend/frontend/rt/syntax 测试
```

## 3. 职责

### 3.1 编译器实现基础（`rt/compiler/`）

拥有并维护：

- 可打印 s-exp 数据形状与通用 helper；
- macro 前端：scope/hygiene/phase/module-graph/expand-program；
- 共享 `module-graph` / `macro-program` 数据契约；
- 独立 rt reader 与 scheme reader 之外的混合分派由 `scheme/compiler/mixed-reader.rkt`
  负责（只选择语言，不共享 reader 核心）；
- 共享 core IR/schema/verify 与全部后端 pass；
- world-artifact、section 表、linker、boot stub、`init-desc`/`__init`、
  image-plan；
- compiler-managed boundary 协议接缝；
- flow/driver/CLI 边界（异常只在边界抛出）。

### 3.2 rt 语言前端（`rt/frontend/`）

- 独立 rt reader（拒绝 quote/quasiquote，支持 rt 默认语法模块、shorthand/module
  规范化、相对路径解析与文件依赖加载）；
- 接收共享宏前端输出的 `macro-program`；
- 多模块 value/type require/provide 投影与 core 合并；
- `declare -> parse -> check -> optimize -> storage -> lower` 纯 pass；
- 输出共享 core IR。

### 3.3 rt runtime 源文件（`rt/runtime/`）

用 rt 源语言实现：

- raw 内存操作（memcpy/memset/memcmp/memmove）；
- raw 对象头/type code/untyped 扫描原语；
- raw trap/退出/boot 辅助；
- rt 固定栈/arena/raw bump 分配；
- world init raw 辅助（不含 scheme 状态语义）。

## 4. 分层约束

- 不得 require 任何 `rebuild/scheme/**` 模块；
- 不得在 rt runtime/后端中硬编码 scheme 对象 type code、控制全局名、
  continuation/prompt/winder/mark 布局或 scheme 栈/快照语义；
- 不得把 scheme 语言特性（GC 根、动态控制、tagged value）加入 rt 前端规则；
- rt 层只提供 raw 机制（内存/帧/边界/扫描/分配/跳转），不提供 scheme 策略；
- 共享 engine 不出现 `scheme`/boundary/live-map 分支；差异化能力通过 backend
  profile 的显式 op-spec/ABI/metadata 扩展点表达；
- profile 是不可变值；阶段数据可打印、顺序确定、诊断是数据。

## 5. 不变量

| ID | 不变量 |
|---|---|
| RT1 | rt/** 不依赖 scheme/** |
| RT2 | rt 前端只实现 rt 语言语义，不承载 scheme tagged value/GC 控制状态 |
| RT2b | rt/scheme reader 完整独立；共享宏前端只处理 macro/phase 空间与模块图 |
| RT3 | 共享 core/backend 不出现 scheme 专用分支；扩展通过 profile 显式声明 |
| RT4 | rt runtime 只实现 raw 机制与 rt 语言 helper |
| RT5 | 阶段间数据可打印、确定性顺序；诊断只在 driver/CLI 边界转异常 |
