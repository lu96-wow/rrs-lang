# rt layer（底层支持与编译器实现基础）

## 1. 定位

rt 层是整个 rebuild 的地基：

- **低层实现语言/运行时**：raw 内存布局、显式类型、place、inline asm、无 GC、
  无闭包/控制语义；用于实现所有底层 runtime helper；
- **编译器实现基础**：语言无关的数据模型、诊断、模块协议/图、宏前端、flow、
  core IR、后端算法、boot/linker/world-artifact、boundary 协议；
- **rt 语言前端**：rt reader/declare/parse/check/optimize/storage/lower。

rt 层不包含：

- scheme tagged value、GC 根、closure/box/record/hash 语言语义；
- prompt/winder/mark/continuation/snapshot 等控制状态；
- scheme 模块 value/type 投影或 scheme 语言语法糖。

## 2. 目录规划

```text
rebuild/rt/
  compiler/
    common/       sexp/syntax/scope/module-path/module-spec/module-graph/topo/
                  diagnostic/error/compiler-site/phase/protocol-path
    macro/        macro-program/model/binding/interface/graph/expand-program/
                  phase-store/phase-* /syntax-rules/syntax-case/quasiquote
    flow/         stage 依赖/产出/诊断短路
    core/         IR/schema/verify/dce/cfg/liveness/weights/interference/
                  allocate/spill/spill-plan/materialize/frame/emit/relax/
                  image/linker/world/world-init/boundary/boot/riscv-api
    driver/       rt CLI/driver、world-artifact 文件 IO（planned）
  frontend/       rt reader/loader + declare/parse/check/optimize/storage/lower
  runtime/        rt 源文件（.rt）：mem/boot/raw object/trap/raw alloc/world 初始化等
  tests/          编译器基础/后端/rt 前端/rt runtime 测试
```

具体文件从 `history/compiler/`、`history/runtime/rt/` 按职责迁入；迁入时以本目录
文档为准，不机械复制历史目录。

## 3. 职责

### 3.1 编译器实现基础（`rt/compiler/`）

拥有并维护：

- 可打印 s-exp 数据形状与通用 helper；
- macro 前端（scope/hygiene/phase/module-graph/expand-program）；
- 统一 `frontend-program` 图与 reader 选择器契约；
- 共享 core IR/schema/verify 与全部后端 pass；
- world-artifact、section 表、linker、boot stub、`init-desc`/`__init`；
- compiler-managed boundary 语法/protocol/emitter 接缝；
- flow/driver/CLI 边界（异常只在边界抛出）。

### 3.2 rt 语言前端（`rt/frontend/`）

- rt reader（拒绝 quote/quasiquote 等 rt 语言策略）；
- `declare -> parse -> check -> optimize -> storage -> lower` 纯 pass；
- 多模块 value/type require/provide 投影与 core 合并；
- 输出共享 core IR。

### 3.3 rt runtime 源文件（`rt/runtime/`）

用 rt 源语言实现：

- raw 内存操作（memcpy/memset/memcmp/memmove）；
- raw 对象头/type code/untyped 扫描原语；
- raw trap/退出/boot 辅助；
- rt 固定栈/arena/raw bump 分配；
- world init raw 辅助（不含 scheme 状态语义）。

## 4. 禁止项

- 不得 require 任何 `rebuild/scheme/**` 模块；
- 不得在 rt runtime/后端中硬编码 scheme 对象 type code、控制全局名、continuation/
  prompt/winder/mark 布局或 scheme 栈/快照语义；
- 不得把 scheme 语言特性（GC 根、动态控制、tagged value）加进 rt 前端规则；
- rt 层只提供机制（raw 内存/帧/边界/扫描/分配/跳转），不提供 scheme 策略。

## 5. 与 history 的对应

| history 位置 | rebuild 目标 |
|---|---|
| `history/compiler/common/`、`macro/`、`flow/`、`core/` | `rebuild/rt/compiler/` |
| `history/compiler/lang/rt/`、`frontend/` | `rebuild/rt/frontend/` |
| `history/compiler/driver.rkt`、`main.rkt` | `rebuild/rt/driver/` |
| `history/runtime/rt/`、`runtime/alloc/` | `rebuild/rt/runtime/` |
| `history/compiler/tests/{common,core,driver,flow,frontend,macro,graph,rt}/` | `rebuild/rt/tests/` |
| scheme 专属文件 | 不进 rt 层（按 `scheme-layer.md` / `scheme-state.md`） |
