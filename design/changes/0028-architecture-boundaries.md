# 0028 · 架构重整：八个边界与主干设计图

- **状态**：已实现（边界、目录、门面与阶段 1–5 搬迁完成）
- **日期**：2026-12-12
- **修改**：只新增设计文档；本记录不直接改代码
- **关联**：`14 §1/§2/§3`、`08 §5`、`13`、`0022`、`0023`、`0027`、`0029`

## 0. 一句话

把当前“目录按阶段混放、分析代码散在多个 pass 里”的结构，重整成八个所有权明确的边界：

```text
common      公共底座（无阶段语义）
frontend    读取器 + 宏展开 + 模块协议
types       核心类型（前端身份 + 检查 core）
typecheck   类型检查引擎（rt 规则是消费者）
core        核心语法（BIR、帧/槽、CFG、verify）
liveness    活跃性分析（machine view、CFG liveness、interval）
regalloc    图着色与分配（干涉图、着色、slot/region 分配）
backend     后端（section、measure、emit、镜像、位置映射）
```

`lang/rt`、`lang/asm`、`layout`、`asm-region`、`driver` 是边界之外的**消费者/组合层**，
只通过边界 `api.rkt` 使用它们。本文给出主干图、依赖 DAG、局部调用图、文件映射和迁移顺序。

---

## 1. 为什么要重整

当前功能已经基本齐全，但“功能存在”与“边界清楚”是两件事。具体问题：

1. **`common/` 没有一个单一职责。**
   它同时放着 syntax/scope/key（底座）、type/check-type（类型）、bir（IR）、frame（帧）、
   graph（图算法）、registers（目标寄存器分区）。任何一层都能从 `common/api` 拿到不相干的东西。

2. **类型检查与核心类型没有真正分层。**
   `common/type.rkt` 同时承担前端身份和检查语义；检查 core 在 `common/check-type.rkt`；
   检查算法在 `lang/rt/typecheck.rkt`。三者没有 API 边界，`addr`/`b64` 的投影规则只能靠注释维持。

3. **活跃性分析有两套、位置也不对。**
   函数级 CFG liveness 在 `machine/liveness.rkt`；asm region 的直线 liveness 在
   `asm-region/analysis.rkt`。两者都不在“活跃性”这个边界里，而是被寄存器分配顺手包含。

4. **图着色没有独立边界。**
   `common/graph.rkt` 同时提供图容器、可达性和 `greedy-color`；`bir/slot-regs.rkt` 和
   `asm-region/regalloc.rkt` 各自构造干涉图并调用着色。着色策略、干涉图构造、分配策略混在一起。

5. **`bir/` 既是核心 IR，又是局部 lowering，又是寄存器分配。**
   `common/bir.rkt`（IR 定义）在 common；`bir/lower-rt.rkt` 是 rt 局部 lowering；
   `bir/slot-regs.rkt` 是分配 pass；`bir/verify.rkt`/`bir-cfg.rkt` 是核心校验。
   目录名无法说明“哪些是共享核心，哪些是 rt 私有”。

6. **层门面不纯。**
   `syntax/api.rkt` 重导出 `common/api.rkt`，`lang/rt/api.rkt` 也重导出
   `common/api.rkt`，`bir/api.rkt` 也重导出 common。层外消费者无法从 require 看出真实依赖，
   也无法机械检查“只依赖本层”。

7. **`driver/` 知道太多局部细节。**
   `driver/image.rkt` 直接知道 BIR、vasm、layout、backend 的调用顺序和数据结构；
   `driver/analyze-program.rkt` 同时处理 rt 和 asm 两个语言消费者。组合层应只做编排。

8. **设计文档的 DAG 没有落到代码约定。**
   `14 §1 P4` 写了依赖方向，但当前跨层直接 require 内部文件、门面重导出都靠人看。

这次重整的目标不是改语义，而是让每个功能只有一个所有者、每个边界只有一个门面、
每条依赖都遵守同一条 api-only 约定。

---

## 2. 八个边界

| # | 边界 | 拥有什么 | 输入 → 输出 | 不允许知道 |
|---|---|---|---|---|
| 1 | `common` | syntax/scope/key/source/module-form、hash、图容器与可达性、目标寄存器常量 | 无阶段数据 → 无阶段数据 | 类型、IR、宏、分配、后端 |
| 2 | `frontend` | reader、phase-0 展开器、phase-1 解释器、模块 interface/require/provide/protocol、模块图 | 文本 → `program-expansion`（三条流） | 语言 core form、类型、BIR |
| 3 | `types` | 前端 `type`、`check-type` 检查 core、`module-symbol`、IntVar | 类型构造/投影/相等 | 类型检查算法、IR、分配 |
| 4 | `typecheck` | 检查引擎（unify/join/ivar 收口/literal 范围）、rt 规则适配层 | 带 `#f` 类型的 core-expr → 填满类型的 core-expr | 后端、BIR 分配 |
| 5 | `core` | BIR 结构、frame/slot、BIR CFG、verify | flow-core → BIR → 校验后的 BIR | reader、宏、类型检查规则、着色 |
| 6 | `liveness` | machine view、use/def/clobber、CFG liveness、live interval、region 直线 liveness | BIR/region → live 集合与 interval | 颜色选择、spill 策略、发射 |
| 7 | `regalloc` | 干涉图构造、贪心着色、slot home 分配、asm region 分配、clobber spill/reload | interval/region + 候选 → 颜色与 spill | 编码、section、layout |
| 8 | `backend` | native 指令展开、section/measure、镜像、code map、asm listing | BIR（已分配）+ layout + asm → 字节/镜像 | 前端、宏、类型检查、着色算法 |

### 2.1 公共范围（common）的硬规则

`common` 只允许放“跨阶段存在、但不携带阶段语义”的东西：

- syntax 对象、srcloc、props；
- scope set、binding table、`resolve`；
- 局部 `key`；
- source/provenance 记录；
- `(module path lang body …)` 的 datum 访问；
- hash/set 小工具；
- **图容器与可达性**（`make-graph`、`graph-add-edge!`、`graph-reachable`）；
- **目标事实**（物理寄存器分区常量），因为它同时被分配和后端需要，且没有算法。

`common` 明确**不**放：

- 前端/检查类型（→ `types`）；
- BIR、frame（→ `core`）；
- `greedy-color`、度序、干涉图（→ `regalloc`）；
- 任何 `parse`、`check`、`lower`、`emit` 函数。

### 2.2 为什么图着色和活跃性要分开

两者是不同问题：

```text
liveness：给定 CFG，算“谁在某个程序点还活着”
regalloc：给定 live interval/干涉关系和寄存器集合，选颜色；选不上就 spill
```

`liveness` 的输出是 `mliveness` / `live-interval` / `ar-liveness`；
`regalloc` 的输入是这些结构 + 候选集合 + 寄存器分区，输出是 `slot -> preg` 或
`ar-allocation`。这样 asm region 可以复用同一套着色器，但不复用 CFG 算法；
未来 interval spill 也只在 regalloc 里改。

### 2.3 为什么“核心类型”和“类型检查”要分开

`types` 只回答两个问题：

- 前端身份：`type-equal?`（`addr ≠ b64`，`struct S` nominal）；
- 检查可替换性：`type->check-core` / `check-core-equal?`（`addr` 与 `b64` 投影相同）。

`typecheck` 才回答“这个表达式合不合法”：unify、join、字面量默认、范围检查、诊断。
检查器不允许把 check core 写回 AST；AST 永远保留前端 `type`（`0022`）。

### 2.4 为什么“核心语法”只指 BIR

`rt` 的 core-expr 与未来 `scheme` 的 core-expr 是**语言私有**的（闭包、box、prompt 等不同）。
两者唯一共同目标是 BIR（`R13`）。因此：

```text
core-expr（rt）  -> lang/rt 私有
core-expr（scheme）-> lang/scheme 私有
BIR              -> core 共享
```

`core` 不试图统一 core-expr；它只拥有 BIR、slot/frame、CFG、verify。

---

## 3. 主干架构图

```text
                              ┌────────────────────────────────────┐
 source text ──reader────────▶│             frontend               │
                              │  reader → expander → modules       │
                              │  phase-0 / phase-1 / 三条流         │
                              └───────────────┬────────────────────┘
                                              │ program-expansion
                                              │ syntax-stream / interface / protocol
                                              ▼
                              ┌────────────────────────────────────┐
                              │             lang/rt                │
                              │  declare → scope → parse           │
                              └───────┬───────────────────┬────────┘
                                      │                   │
                         ┌────────────▼──────┐   ┌────────▼─────────┐
                         │      types        │◀──│    typecheck     │
                         │ 前端 type / core  │   │ engine + rt 规则 │
                         └────────────┬──────┘   └──────────────────┘
                                      │
                                      ▼
                              rt core-expr (lang/rt/core-expr)
                                      │ optimize
                                      │ flow-core / flow-cfg
                                      ▼
                              flow-core (blocks)
                                      │ lower-rt
                                      ▼
                         ┌──────────────────────────────┐
                         │            core              │
                         │ BIR + frame/slot + CFG + verify │
                         └───────┬──────────────┬───────┘
                                 │              │
                    ┌────────────▼────┐   ┌─────▼─────────────┐
                    │    liveness     │──▶│     regalloc      │
                    │ machine view    │   │ range 干涉 + 着色  │
                    │ CFG liveness    │   │ slot / region 分配 │
                    │ live intervals  │   │ local/clobber spill│
                    └─────────────────┘   └─────┬─────────────┘
                                                │ regs + instr-homes
                                                ▼
                                        ┌───────────────────┐
                                        │    asm-region     │
                                        │  lower / region   │
                                        │  coalesce@home    │
                                        └─────────┬─────────┘
                                                │ 已 native 的 i-asm
                                                ▼
                                        ┌───────────────┐
                                        │    backend    │
                                        │ collect/measure│
                                        │ layout link    │
                                        │ emit / image   │
                                        └───────┬───────┘
                                                ▼
                                          flat image
```

横向的“公共底座”：

```text
common ◀──────────── 所有边界
types  ◀──────────── core / typecheck / regalloc / lang/rt / layout
layout ◀──────────── backend / driver
```

---

## 4. 依赖 DAG

箭头 = `A ──▶ B` 表示 A 依赖 B。**只允许向下**。

```text
                         ┌──────────────┐
                         │    driver    │  组合层：可以依赖所有
                         └──────┬───────┘
              ┌─────────────────┼─────────────────┐
              ▼                 ▼                 ▼
       ┌────────────┐   ┌──────────────┐  ┌────────────┐
       │  lang/rt   │   │  lang/asm    │  │  backend   │
       └──┬──┬──┬───┘   └──────┬───────┘  └──┬──┬──┬───┘
          │  │  │              │             │  │  │
          │  │  └──────┐       │             │  │  └────────▶ layout
          │  │         ▼       │             │  └───────────▶ types
          │  │   ┌──────────┐  │             └──────────────▶ core
          │  │   │typecheck │  │
          │  │   └────┬─────┘  │
          │  │        ▼        │
          │  │   ┌────────┐    │
          │  └──▶│ types  │◀───┘
          │      └───┬────┘
          │          │
          ▼          ▼
       ┌─────────────────┐
       │      core       │◀──────────── liveness ◀── regalloc
       └────────┬────────┘                  ▲            │
                │                           └────────────┘
                ▼
       ┌─────────────────┐
       │     common      │
       └─────────────────┘
```

精确允许边（代码约定，评审时对照）：

| 边界 | 允许依赖 |
|---|---|
| `common` | 无（只允许 Racket 标准库） |
| `frontend` | `common`；`types/api` 仅用于 `module-symbol`/macro 值 |
| `types` | `common` |
| `core` | `common`、`types` |
| `typecheck` | `common`、`types` |
| `liveness` | `common`、`core` |
| `regalloc` | `common`、`types`、`core`、`liveness` |
| `asm-region` | `common`、`types`、`core`、`liveness`、`regalloc` |
| `lang/rt` | `common`、`frontend`、`types`、`typecheck`、`core` |
| `lang/asm` | `common`、`frontend`、`types` |
| `layout` | `common`、`types` |
| `backend` | `common`、`types`、`core`、`layout` |
| `driver` | 所有边界 |

`asm-region` 位于 `regalloc` 与 `backend` 之间：它依赖 `common`/`types`/`core`/
`liveness`/`regalloc`，把 BIR `i-asm` 变成已 native 的 BIR；`backend` 不依赖
`asm-region`，只读已 native 的 BIR。`vasm/` 不再作为独立边界，已并入
`asm-region/lower.rkt`。

禁止边（代码约定）：

```text
frontend  -/-> types(除 module-symbol) / core / typecheck / liveness / regalloc / backend
types     -/-> typecheck / core / liveness / regalloc / backend
core      -/-> frontend / typecheck / liveness / regalloc / backend
liveness  -/-> regalloc / backend
regalloc  -/-> backend
backend   -/-> frontend / lang / typecheck / liveness / regalloc
common    -/-> 任何其他边界
```

---

## 5. 目标目录树

```text
compiler/
  common/
    api.rkt
    syntax.rkt          ; stx / srcloc / props
    scope.rkt           ; scope-set / binding / resolve
    key.rkt             ; 局部 key（IntVar 在 types/ivar.rkt）
    source.rkt          ; source / derived-source
    module-form.rkt     ; (module path lang body …) datum 访问
    hash.rkt            ; hash/set 小工具
    graph.rkt           ; 图容器 + 可达性（不含着色）
    registers.rkt       ; 物理寄存器分区常量
  frontend/
    api.rkt
    reader.rkt
    expand.rkt
    initial-env.rkt     ; 原 env.rkt：phase-0/1 初始环境
    phase1-env.rkt      ; phase-1 词法帧
    phase1-eval.rkt     ; 原 eval.rkt：phase-1 解释器
    phase1-prims.rkt    ; 原 prim.rkt：phase-1 原语表
    boot-prelude.rkt    ; 原 prelude.rkt：宿主 bootstrap 宏
    syntax-rules.rkt
    syntax-case.rkt
    syntax-pattern.rkt
    expand-program.rkt  ; 原 driver/expand-program.rkt：模块图 + 三条流
    modules/
      api.rkt
      interface.rkt
      require-spec.rkt
      link-protocol.rkt ; 原 protocol.rkt：layout-bind / bind-rt-entry
  types/
    api.rkt
    ivar.rkt            ; IntVar
    label-chain.rkt     ; 从 module-symbol.rkt 拆出
    type.rkt            ; type struct + builtins + struct/array/lambda-ptr + type-env
    check-core.rkt      ; 原 check-type.rkt：检查 core 投影与相等
    module-symbol.rkt   ; module-symbol；依赖 label-chain + type
  typecheck/
    api.rkt
    engine.rkt          ; unify/join/ivar 收口/literal 范围；不含 rt 规则
  core/
    api.rkt
    bir.rkt             ; BIR 结构体 + i-src + regs/instr-homes 查询
    frame.rkt           ; slot / frame-layout / builder
    bir-cfg.rkt         ; 原 cfg.rkt：BIR block/目标/fallthrough/可达性
    verify.rkt          ; BIR 类型/宽度校验
  liveness/
    api.rkt
    machine-view.rkt    ; 原 model.rkt：minstr / mblock / mfunc / mliveness / live-interval
    linearize.rkt       ; BIR -> machine view；use/def/clobber
    cfg.rkt             ; CFG liveness + intervals
    region-liveness.rkt ; asm region 直线 liveness
  regalloc/
    api.rkt
    color.rkt           ; degree-order / greedy-color / forbidden / reserved
    slot.rkt            ; range 着色 + 每槽 home + local/clobber spill
    region-alloc.rkt    ; asm region 分配
  lang/
    rt/
      api.rkt
      core-expr.rkt     ; 原 model.rkt：rt core-expr
      declare.rkt
      binders.rkt       ; 原 scope.rkt：rt 局部 binder/scope
      parse.rkt
      typecheck.rkt     ; rt 规则；engine 在 typecheck/
      optimize.rkt
      flow-core.rkt     ; 原 flow.rkt：flow-core（ANF + blocks）
      flow-cfg.rkt      ; 原 core-cfg.rkt：flow-core 定值/可达性/尾形状
      lower.rkt         ; 原 bir/lower-rt.rkt：flow-core -> BIR
      provide.rkt
      prelude.rkt
      prims.rkt
    asm/
      api.rkt
      asm-module.rkt    ; 原 model.rkt：asm module 数据
      parse.rkt
  layout/
    api.rkt
    plan.rkt            ; 原 layout/layout.rkt：region/section/symbol/layout datum
    mexpr.rkt           ; 链接脚本整数表达式
    link.rkt            ; layout-bind 链接侧
    elaborate.rkt       ; region/symbol/place -> layout
  asm-region/
    api.rkt
    region-model.rkt    ; 原 model.rkt：ar-bind / ar-region / ar-instr / ar-checked-region
    validate.rkt
    elaborate.rkt       ; validate -> liveness -> allocate
    lower.rkt           ; 原 vasm/elaborate.rkt + adapter.rkt：BIR i-asm -> region -> native
  backend/
    api.rkt
    effects.rkt         ; asm 表面指令 -> native + reads/writes/effects
    sections.rkt        ; 原 emit.rkt 的 b-section / collect / measure
    emit.rkt            ; native 指令发射
    image.rkt           ; 原 emit.rkt 的 build-program / emit-image / flat image
    source-map.rkt      ; 原 emit.rkt 的 code-position / code-offset-map / listing
  driver/
    api.rkt
    compile-program.rkt ; 原 program.rkt：读文件 + 运行时链接 + 编排
    analyze-program.rkt ; 语言分析编排（长期可下沉到 lang/rt）
    compile-image.rkt   ; 原 image.rkt：整程序 compile-image
    cli.rkt             ; 原 cli-rt.rkt
  tests/
    manifest.rkt
    run.rkt
    ...
```

### 5.1 命名约定

1. **门面固定叫 `api.rkt`。**
   边界外只认 `api.rkt`，层内文件可以随意拆。
2. **数据文件用名词，pass 文件用动词。**
   - 名词：`bir.rkt`、`frame.rkt`、`core-expr.rkt`、`flow-core.rkt`、`machine-view.rkt`、`region-*.rkt`、`plan.rkt`
   - 动词：`parse.rkt`、`typecheck.rkt`、`lower.rkt`、`verify.rkt`、`validate.rkt`、`elaborate.rkt`、`emit.rkt`
3. **禁止通用名。**
   不再新增 `model.rkt`、`util.rkt`、`common.rkt`、`misc.rkt`、`main.rkt`。
   现有 `model.rkt` 全部改成领域名：`core-expr.rkt`、`machine-view.rkt`、`region-model.rkt`、`asm-module.rkt`。
4. **避免跨边界同名。**
   - `common/scope.rkt`（scope 机制） vs `lang/rt/binders.rkt`（rt 局部绑定 pass）
   - `core/bir-cfg.rkt`（BIR 结构） vs `liveness/cfg.rkt`（CFG liveness）
   - `lang/rt/flow-cfg.rkt`（flow-core 检查） vs 上面两者
   - `backend/image.rkt`（后端镜像构造） vs `driver/compile-image.rkt`（整程序编排）
   - `asm-region/region-model.rkt`（region 数据） vs `liveness/region-liveness.rkt`
     （region 活跃性） vs `regalloc/region-alloc.rkt`（region 分配）
5. **`-cfg` 表示“某个 IR 的 CFG”。**
   `core/bir-cfg.rkt` 是 BIR 结构；`liveness/cfg.rkt` 是 CFG 活跃性；
   `lang/rt/flow-cfg.rkt` 是 flow-core 的定值/可达性检查。
6. **保留领域术语。**
   `bir`、`mexpr`、`asm-region`、`regalloc` 不为了“统一”而改成泛名；
   `syntax-rules`/`syntax-case` 是语言形式名，保留。

### 5.2 改名决策

| 现名/旧目标 | 新目标 | 理由 |
|---|---|---|
| `common/target.rkt` | `common/registers.rkt` | 内容只有寄存器分区，没有其他 target facts |
| `frontend/env.rkt` | `frontend/initial-env.rkt` | 它不是词法环境，是 phase-0/1 初始环境 |
| `frontend/eval.rkt` | `frontend/phase1-eval.rkt` | 明确是 phase-1 解释器 |
| `frontend/prim.rkt` | `frontend/phase1-prims.rkt` | 明确是 phase-1 原语表，避免与 rt/prims 混淆 |
| `frontend/prelude.rkt` | `frontend/boot-prelude.rkt` | 宿主 bootstrap，区别于 `lang/rt/prelude.rkt` |
| `frontend/program.rkt` | `frontend/expand-program.rkt` | 文件做的就是 expand-program |
| `frontend/modules/protocol.rkt` | `frontend/modules/link-protocol.rkt` | 只处理 layout-bind / bind-rt-entry |
| `types/check-type.rkt` | `types/check-core.rkt` | 它是检查 core 投影，不是 typecheck pass |
| `types/module-symbol.rkt`（含 type struct） | `types/label-chain.rkt` + `types/type.rkt` + `types/module-symbol.rkt` | 文件名只覆盖三分之一内容 |
| `core/cfg.rkt` | `core/bir-cfg.rkt` | 明确是 BIR 的 CFG；避免与 liveness/cfg 混淆 |
| `liveness/model.rkt` | `liveness/machine-view.rkt` | 它是 machine view/liveness 数据，不是泛 model |
| `lang/rt/model.rkt` | `lang/rt/core-expr.rkt` | 内容是 rt core-expr |
| `lang/rt/scope.rkt` | `lang/rt/binders.rkt` | 避免与 `common/scope.rkt` 同名；它是 binder pass |
| `lang/rt/flow.rkt` | `lang/rt/flow-core.rkt` | 文件名应对应 IR 名 flow-core |
| `lang/rt/core-cfg.rkt` | `lang/rt/flow-cfg.rkt` | 它分析 flow-core，不是 core BIR |
| `lang/asm/model.rkt` | `lang/asm/asm-module.rkt` | 内容是 asm-module/block/instr |
| `layout/layout.rkt` | `layout/plan.rkt` | 避免 `layout/layout.rkt` 重复；内容是 layout plan |
| `asm-region/model.rkt` | `asm-region/region-model.rkt` | 内容是 region 数据 |
| `vasm/elaborate.rkt` + `asm-region/adapter.rkt` | `asm-region/lower.rkt` | `vasm` 是旧名；实际是 BIR i-asm -> region -> native |
| `backend/emit.rkt`（单文件） | `backend/sections.rkt` + `emit.rkt` + `image.rkt` + `source-map.rkt` | 单文件同时做 collect/measure/build/emit/map，名字覆盖不了 |
| `driver/program.rkt` | `driver/compile-program.rkt` | 文件做的是 compile-program |
| `driver/image.rkt` | `driver/compile-image.rkt` | 避免与 backend/image 混淆；文件做的是 compile-image |
| `driver/cli-rt.rkt` | `driver/cli.rkt` | rt 只是当前实现，CLI 是一个 |

**不采用的改名**

- `syntax-rules.rkt` / `syntax-case.rkt` 不改：它们是语言形式名。
- `backend/effects.rkt` 不改：表里同时有 effects 和 native 映射，但 effects 是主契约；
  真要改可叫 `asm-instr.rkt`，但收益小于路径 churn。
- `lang/rt/prims.rkt` 不改：`prims` 是项目内通用缩写。
- `frontend/modules/interface.rkt` 不改：在 `modules/` 下语义完整。
- 不新增 `target/` 边界：寄存器常量仍放 `common/registers.rkt`。

---

## 6. 八个边界的局部设计

### 6.1 common：无阶段语义的底座

```text
common/
  syntax.rkt ──▶ scope.rkt ──▶ key.rkt
       │              │
       └──────▶ module-form.rkt
       │
  source.rkt   hash.rkt   graph.rkt   registers.rkt
```

**数据**

```racket
(struct srcloc (source start end))          ; 只在 reader/datum->syntax 产生
(struct stx (e scopes srcloc props))        ; 树节点都是 stx
(struct scope (id kind table))
(struct scope-set (scopes key))             ; key = 降序 id 列表
(struct binding (kind payload))
(struct key (name id))
(graph adj order)                           ; 容器 + 可达性
```

**关键函数**

| 文件 | 函数 | 契约 |
|---|---|---|
| `syntax.rkt` | `stx->datum` / `stx->list` / `stx-map` | 递归压平，不复制语义 |
| `syntax.rkt` | `stx-property` / `stx-track-origin` | 属性哈希；`'origin` 保留 |
| `scope.rkt` | `new-scope` / `add-binding!` / `resolve` | 最大子集解析；重复定义报错 |
| `scope.rkt` | `free-identifier=?` / `bound-identifier=?` | 绑定身份 / scope-set 相等 |
| `key.rkt` | `make-key` | 单调递增，不复用 |
| `source.rkt` | `direct-source` / `derived-source` | 宏生成节点继承父来源 |
| `module-form.rkt` | `module-form-path/lang/body/require-specs` | 只读 datum |
| `graph.rkt` | `make-graph` / `graph-add-edge!` / `graph-reachable` | 无着色策略 |
| `registers.rkt` | `slot-home-registers` / `asm-region-registers` / … | 纯常量；加载时检查不相交 |

**局部调用图**

```text
reader ──▶ stx
expander ──▶ scope/binding/resolve
lang/rt declare/binders ──▶ key/scope
layout ──▶ module-form
core/liveness/regalloc ──▶ hash/graph
regalloc/backend ──▶ registers
```

**不变量**

- `common` 不 require 任何其他边界；
- 不出现 `type`、`bir`、`slot`、`preg`（`registers.rkt` 的常量名除外）、`parse`、`emit`；
- `graph.rkt` 不出现 `greedy-color` / 度序 / `forbidden`。

---

### 6.2 frontend：读取器 + 宏展开 + 模块协议

```text
                 ┌───────────────┐
text ──reader────▶│  syntax tree  │
                 └───────┬───────┘
                         ▼
              ┌──────────────────────┐
              │   expand-program     │
              │  DFS：unstarted      │
              │      → expanding     │
              │      → expanded      │
              └──────┬───────────────┘
                     │ expand-module
       ┌─────────────┼──────────────────────────┐
       ▼             ▼                          ▼
  phase-0       phase-1 evaluator         module protocol
  dispatch      #%define-syntaxes          require/provide
  macro/core    begin-for-syntax           override/layout-bind
  form          syntax-rules/syntax-case   bind-rt-entry
       │             │                          │
       └─────────────┴──────────────┬───────────┘
                                    ▼
                    module-expansion
                    ├─ syntax-stream
                    ├─ requires
                    ├─ provides
                    ├─ protocol
                    ├─ local-macros
                    └─ imported-macros
                                    │
                                    ▼
                    module-interface
                    ├─ macro-exports
                    ├─ value-exports（后填）
                    ├─ type-exports（后填）
                    ├─ label-exports（asm）
                    └─ requires/provides/protocol
                                    │
                                    ▼
                          program-expansion
                          （order / interfaces / expansions / protocol）
```

**数据**

```racket
(struct module-expansion
  (path lang syntax-stream requires provides protocol
        local-macros imported-macros))

(struct module-interface
  (path lang macro-exports value-exports type-exports label-exports
        requires provides protocol))

(struct program-expansion
  (order interfaces expansions modules protocol))

(struct link-protocol (entries))
(struct protocol-entry (kind form override?))
```

**关键函数与调用关系**

```text
read-syntax-file/string/port
  └─ read-syntax-all
       └─ read-datum
            └─ make stx（空 scope set + 精确 srcloc）

expand-program(forms, #:language-preludes)
  ├─ 收集 modules/source-order
  ├─ expand-one!(path)
  │    ├─ prelude = language-preludes[lang]
  │    ├─ expand-module(form, require-cb, #:prelude-macros)
  │    │    ├─ expand / expand-form / expand-id / expand-implicit
  │    │    ├─ apply-transformer（宏）
  │    │    ├─ core-form dispatch（module/begin/require/provide/...）
  │    │    ├─ eval-for-syntax（phase-1）
  │    │    └─ 收集三条流
  │    ├─ resolve-provide-macros
  │    └─ make-module-interface
  ├─ handle-require!（依赖发现）
  │    ├─ parse-require-spec / require-spec-paths
  │    ├─ 宏导入：先 expand provider
  │    └─ resolve-require-macros / install-macro-imports
  └─ protocol 聚合 → link-protocol
```

**不变量**

- phase 0 只认识 `module`、`begin`、`require`、`provide`、`override`、
  `#%define-syntaxes`、`begin-for-syntax`、`quote`、`quote-syntax`、`#%datum`、
  `layout-bind`、`bind-rt-entry`；
- `syntax-stream` 不含宏调用和模块协议形式；
- 语言 binder 由语言声明阶段建立，不由通用展开器建立；
- 宏图与运行期图分开；value/type-only require 不产生宏边；
- 同一模块的 interface 在 dependent 的语言声明前固定。

---

### 6.3 types：核心类型

```text
                    ┌─────────────────────────────┐
                    │          front-end type      │
                    │ labels / kind / size/align   │
                    │ gc / info                    │
                    └──────────────┬──────────────┘
                                   │ type->check-core
                                   ▼
                    ┌─────────────────────────────┐
                    │          check core          │
                    │ bnum(width,signed)           │
                    │ bool/value/void/never        │
                    │ struct(labels)               │
                    │ array(elem-core, n)          │
                    │ lambda-ptr(params, ret)      │
                    └─────────────────────────────┘
```

**前端身份 vs 检查 core**

| 前端类型 | 前端身份 | 检查 core |
|---|---|---|
| `b64` | `b64` | `bnum(64,#f)` |
| `addr` / `ptr` | `addr` | `bnum(64,#f)` |
| `s64` | `s64` | `bnum(64,#t)` |
| `struct S` | labels（nominal） | `(struct labels(S))` |
| `array T n` | `array(T,n)` | `(array core(T),n)` |
| `lambda-ptr` | 签名 | `(lambda core(params) core(ret))` |

**关键函数**

```text
type.rkt
  ├─ type struct / builtin-type / type->datum / datum->type
  ├─ mk-int-type / b8..s64
  ├─ make-struct-type / struct-fields / struct-field
  ├─ make-array-type / array-elem / array-len
  ├─ lambda-ptr-type / lambda-ptr-params / lambda-ptr-result
  ├─ type-equal?          ; 前端身份
  ├─ type->string
  └─ type-env-add!/lookup/has?

check-core.rkt
  ├─ type->check-core
  ├─ check-core-equal?
  ├─ check-bnum? / check-bnum-width / check-bnum-signed?
  ├─ check-address? / check-bool? / check-value? / check-void? / check-never?
  ├─ check-struct? / check-array? / check-lambda-ptr?
  └─ check-load-store?

label-chain.rkt
  ├─ label-chain / make-label-chain
  └─ label-chain->datum / datum->label-chain

module-symbol.rkt
  ├─ module-symbol
  └─ make-module-symbol / module-symbol->datum / datum->module-symbol
```

**不变量**

- `type-equal? addr b64` 为假；
- `check-core-equal? (type->check-core addr) (type->check-core b64)` 为真；
- 两个字段相同的不同 struct 前端与 core 都不相等；
- check core 只读，不写回 AST；
- `types` 不做 unify/join/诊断。

---

### 6.4 typecheck：类型检查

```text
                 ┌──────────────────────────────┐
                 │        typecheck/engine      │
                 │ unify! / join / fresh-int    │
                 │ default-ivars! / expect*     │
                 │ literal-fits? / 范围检查     │
                 └──────────────┬───────────────┘
                                │ 只依赖 types/common
                                │
                 ┌──────────────▼───────────────┐
                 │      lang/rt/typecheck       │
                 │  tctx / check-stmts          │
                 │  check-expr / check-prim     │
                 │  check-lvalue / check-asm    │
                 └──────────────┬───────────────┘
                                │
                                ▼
                    rt core-expr（每个节点填满 type）
```

**局部调用图**

```text
typecheck-rt-module(m, #:funs, #:globals)
  ├─ 建 funs/globals
  ├─ for define-var
  │    ├─ check-expr(init)
  │    └─ default-ivars!
  ├─ for define-fun
  │    ├─ ctx = {keys, funs, ret, ivars, locals}
  │    ├─ check-stmts(begin body)      ; 先绑定块顶层 define-var
  │    │    └─ check-expr
  │    │         ├─ literal  → fresh-int
  │    │         ├─ var-ref  → keys 查找
  │    │         ├─ assign   → check-lvalue + unify
  │    │         ├─ if       → bool test + join
  │    │         ├─ when/while → bool test + void
  │    │         ├─ begin    → seq-type
  │    │         ├─ call/call-ptr → arity + unify
  │    │         ├─ prim     → check-prim
  │    │         ├─ field/index → check-load-store
  │    │         ├─ asm      → out/inout 类型
  │    │         └─ trap     → never
  │    └─ default-ivars!
  └─ check-literal-ranges!
```

**引擎边界**

`engine.rkt` 只接受 `type`/`check-core` 和错误回调，不 require `lang/rt/core-expr.rkt`。
`lang/rt/typecheck.rkt` 负责节点分发和错误上下文。这样未来若 `scheme` 需要检查，
可以复用引擎而不用复制 unify/join；当前 `scheme` 按设计没有类型检查，因此 `engine`
保持小而稳定，不强行抽象通用 AST。

**不变量**

- 每个节点有确定的 `type`；
- 除受限 `bnum` 属性变量统一外不做推断；
- 不做隐式转换、整数提升、符号混合；
- 类型相等一律走 check core；
- 定值检查**不在这里**，在 `lang/rt/flow-cfg`；
- 错误带 srcloc 和源码形态。

---

### 6.5 core：核心语法（BIR）

```text
flow-core（rt 私有）
      │ lang/rt/lower
      ▼
┌─────────────────────────────────────────────┐
│                  BIR                        │
│ bir-module(path globals codes)              │
│ bir-global(label type init)                 │
│ bir-code(label sym params ret layout entry  │
│          blocks regs instr-homes src)       │
│ bir-block(label instrs term src)            │
│ i-const/i-mov/i-binop/.../i-asm/i-spill     │
└───────────────┬─────────────────────────────┘
                │ core/bir-cfg
                ▼
        successors / reachable / unreachable
                │ core/verify
                ▼
        slot/global/call/asm 类型与宽度校验
```

**frame/slot**

```text
make-builder
  ├─ layout-add-slot!(key, type, name, temp?)   ; raw 或 value 区
  ├─ layout-add-param!
  ├─ layout-add-temp!
  └─ layout-finish!
       → frame-layout{size, align, ptr-base, raw-base, raw-n,
                      val-base, val-n, param-slots, slot-map, slots}
```

**关键函数**

| 文件 | 函数 | 职责 |
|---|---|---|
| `core/bir.rkt` | `bir-code-instrs` / `i-src` | 纯数据访问与兼容展平 |
| `core/bir.rkt` | `bir-code-home-map-at` / `bir-code-home-at` | 当前指令处 home 查询；缺失回退 `regs` |
| `core/frame.rkt` | `make-builder` / `layout-add-*` / `layout-finish!` | 槽与帧布局 |
| `core/bir-cfg.rkt` | `bir-successors` / `bir-reachable` / `bir-unreachable` | BIR CFG 结构与可达性 |
| `core/verify.rkt` | `verify-module` | 指令类型/宽度、调用、asm bind |
| `lang/rt/lower.rkt` | `lower-module` / `lower-program` | rt core-expr → BIR |

**不变量**

- BIR 是 `rt`/`scheme` 唯一共同目标（`R13`）；
- 槽级、显式基本块、有 label/branch，没有虚拟寄存器（`i-spill`/`i-reload` 是帧槽操作）；
- 每条指令有 source；`i-asm` 的每条 raw 指令也有 source；
- `bir-code.regs : slot -> preg` 是槽的**唯一 home**；由 `regalloc` 写；
- `bir-code.instr-homes : (eq?) instr/term -> slot -> preg | #f` 是逐指令注解：
  `#f` 表示该 instruction 处该槽走帧槽；缺失的指令/槽回退到 `regs`；
- `instr-homes` 只描述“home 是否生效”，不引入第二种 home；
- `core` 只定义 `regs`/`instr-homes` 字段与查询函数，不决定颜色；
- `core` 不 require `frontend` / `typecheck` / `liveness` / `regalloc` / `backend`。

---

### 6.6 liveness：活跃性分析

```text
BIR code
  │
  ├─ linearize-code
  │    ├─ bir-instr-use-def / bir-term-use-def
  │    ├─ asm-clobbers / canonical-preg
  │    └─ mfunc{blocks, positions}
  │
  ├─ machine-liveness
  │    ├─ block-use-def（upward-exposed use）
  │    ├─ 定点：IN = use ∪ (OUT - def)
  │    │        OUT = ∪ IN[succ]
  │    └─ mliveness{live-in/out, live-before/after}
  │
  ├─ live-intervals
  │    ├─ live-at?
  │    ├─ block-ranges
  │    └─ merge-block-ranges（布局相邻 + CFG 边）
  │
  └─ interference-from-intervals
       → graph（通用 interval 级工具）
```

槽分配现在把 interval 再拆成单个 `reg-range`，在图着色前用
`regalloc/slot` 的 `range-interference` 建图；`interference-from-intervals`
仍是通用的 interval 级工具。

**region 直线 liveness**

```text
checked region
  → region-liveness（从后向前）
       live-out = next live-in / end-live
       live-in  = reads ∪ (live-out - writes)
       forbidden = 物理 clobber 与重叠 vreg
       interference = reads ∪ writes ∪ live-out 的团
  → ar-liveness{live-in/out, interference, forbidden, fixed, end-live}
```

**关键函数**

| 文件 | 函数 | 职责 |
|---|---|---|
| `liveness/machine-view.rkt` | `minstr` / `mblock` / `mfunc` / `mliveness` / `live-interval` | 机器视图数据 |
| `liveness/linearize.rkt` | `linearize-code` / `bir-instr-use-def` / `bir-term-use-def` | 位置与 use/def/clobber |
| `liveness/cfg.rkt` | `machine-liveness` / `live-intervals` / `interference-from-intervals` | 函数级分析；slot RA 另按 range 建图 |
| `liveness/region-liveness.rkt` | `region-liveness` | asm region 直线分析 |

**不变量**

- block use 必须是 upward-exposed use；
- 逐指令 live 集从 `live-out` 反向算，不能从 `live-in` 正向扩展；
- interval 只跨“布局相邻且 CFG 有边”的块合并；
- `liveness` 不选颜色、不做 spill 决策、不发射。

---

### 6.7 regalloc：图着色与分配

```text
                    ┌─────────────────────────┐
                    │      regalloc/color     │
                    │ degree-order            │
                    │ greedy-color            │
                    │ fixed/forbidden/reserved│
                    └───────────┬─────────────┘
                                │
          ┌─────────────────────┴─────────────────────┐
          ▼                                           ▼
┌───────────────────────┐                 ┌───────────────────────┐
│   regalloc/slot       │                 │   regalloc/region     │
│ range 拆分            │                 │ fixed 冲突检查         │
│ range 干涉图          │                 │ 每 region 独立着色     │
│ 每槽选一个 home       │                 │ 失败直接报错           │
│ local spill/reload    │                 │                       │
│ call/asm clobber      │                 │                       │
└───────────┬───────────┘                 └───────────┬───────────┘
            │ regs + instr-homes                      │ ar-allocation
            ▼                                         ▼
        core BIR 注解                          asm-region 消费
```

**slot 分配调用图**

```text
assign-slot-registers(m)
  ├─ address-taken-slots          ; i-addrof 的槽排除
  ├─ candidate-slots              ; raw scalar/ptr/lambda/bool，非 value/聚合/取址
  ├─ linearize-code
  ├─ machine-liveness
  ├─ live-intervals
  ├─ candidate-ranges             ; 每个 (slot,start,end) 一个 reg-range
  │    └─ 同一个 slot 的 range 之间不建干涉边
  ├─ range-interference           ; 不同 slot 的 range 重叠才干涉
  ├─ color-ranges → greedy-color
  ├─ choose-slot-homes            ; 每个槽选总长度最大的已着色颜色作为唯一 home
  ├─ range-states                 ; 每个 range：home / memory
  ├─ build-instr-homes            ; 每个指令位置：slot -> preg | #f
  ├─ insert-local-spills
  │    ├─ 块内 home -> memory：指令后 i-spill
  │    ├─ 块内 memory -> home：指令前 i-reload
  │    ├─ 跨块 home -> memory：源块末尾 i-spill
  │    ├─ 跨块 memory -> home：目标块开头 i-reload
  │    └─ 混合前驱：目标块首为 home 时，memory 前驱存在 → home 前驱末尾也 spill
  └─ insert-clobber-spills
       ├─ 只在当前指令处 home 仍生效时考虑
       ├─ call：live home（dst 除外）→ i-spill/i-reload
       └─ asm：live home 命中 fixed/clobber 且不是 out/inout → i-spill/i-reload
```

**region 分配调用图**

```text
allocate-region(cr, lv)
  ├─ fixed 相邻同色检查
  ├─ greedy-color(fixed=lv.fixed, forbidden=lv.forbidden, vertices=binds)
  ├─ 任一 vreg 无颜色 → 报错（region 没有 spill）
  └─ ar-allocation{colors, fixed, forbidden, instrs, effects, binds}
```

region 的 available 直接取 `common/registers.rkt` 的 `asm-region-registers`，
不在 `regalloc` 里重复常量；槽 home 与 asm-region 的集合不相交由 common 的常量表保证。

**关键函数**

| 文件 | 函数 | 职责 |
|---|---|---|
| `regalloc/color.rkt` | `degree-order` / `greedy-color` | 通用图着色 |
| `regalloc/slot.rkt` | `assign-slot-registers` / `candidate-ranges` / `range-interference` | range 级干涉与着色 |
| `regalloc/slot.rkt` | `choose-slot-homes` / `build-instr-homes` | 每槽唯一 home；逐指令 home 表 |
| `regalloc/slot.rkt` | `insert-local-spills` / `insert-clobber-spills` | 局部 interval 与破坏点 spill |
| `regalloc/region-alloc.rkt` | `allocate-region` | region 局部着色 |

**不变量**

- 分配单位是**单个 live interval**，不是槽的 range 并集；
- 一个槽仍只有一个 home：`choose-slot-homes` 选该槽已着色 range 中总长度最大的颜色；
- 同一个槽的其它颜色 range 标为 `memory`，通过 `i-spill`/`i-reload` 在边界切换；
- `instr-homes` 里 `#f` 表示该指令处走帧槽；缺失的指令/槽回退到 `regs`；
- `instr-homes` 以指令对象 `eq?` 为 key，任何替换指令对象的 pass 都必须同步复制；
- 局部 spill 的跨块规则必须覆盖混合前驱，否则 reload 会读到旧帧值；
- clobber spill 只处理当前指令处 home 仍生效的槽；
- 确定性：度降序 + 顶点 key 字符串升序；
- `fixed` 预着色、`forbidden` 禁用、`reserved` 全局禁用；
- 槽 home / asm-region / emitter scratch / fixed-role 四集合不相交；
- region 失败 = 报错（region 没有 spill）；
- `regalloc` 不计算 liveness，只消费 `liveness` 的输出。

---

### 6.8 backend：后端

```text
BIR（regs + instr-homes）+ layout + asm sections
  │
  ├─ collect-sections
  │    → b-section{key, blocks, items, labels, marks}
  │      key = (module-path kind), kind ∈ text|rodata|data|bss
  │
  ├─ measure-sections
  │    → sizes[(module,kind)] = 字节数
  │
  ├─ layout/elaborate
  │    → layout{regions, sections, symbols, bindings}
  │
  ├─ resolve-layout-bindings
  │    → layout + pinned
  │
  ├─ build-program
  │    → build{ordered-sections, layout-spec, compile}
  │
  ├─ emit-image
  │    → 段字节 + flat image + entry
  │
  └─ code-offset-map / code-positions / asm-listing
       → 地址 ↔ BIR 指令 ↔ native 行 ↔ source
```

**函数级 emit 的 home 解析**

```text
emit-bir-code(c)
  ├─ prologue
  │    ├─ value 槽填 undefined
  │    └─ 参数槽：只在 entry 处 home 仍生效时从帧槽装入
  ├─ for each i in bir-code-instrs(c)
  │    └─ parameterize current-instr-homes = bir-code-home-map-at(c, i)
  │         ├─ slot-load/store → 当前指令处的 home；#f 走帧槽
  │         ├─ i-asm → emit-asm-lines 使用当前指令处的 home
  │         └─ i-spill/i-reload → slot-global-home 强制访问帧槽
  └─ source marks / positions
```

关键点：

- `slot-home` 查当前指令的 `instr-homes`，缺失的指令回退到 `bir-code.regs`；
- `i-spill` / `i-reload` 不使用逐指令 home，而是用 `slot-global-home` 强制读/写帧槽；
- asm 的边界 load/store 与 coalesce 都按当前 `i-asm` 处的 home 判定；
- 参数 prologue 只看入口 block 的第一条指令/term 的 home，不能假设整函数 home 一直生效。

**关键函数**

| 文件 | 函数 | 职责 |
|---|---|---|
| `backend/effects.rkt` | `vasm-instr-effects` / `vasm-instr->native` | asm 读写集合、effects、native 化 |
| `backend/sections.rkt` | `collect-sections` / `measure-sections` | BIR → section（无地址）；section → 字节数 |
| `backend/emit.rkt` | `emit-bir-code` / `emit-bir` / `emit-asm-lines` | native 指令发射 |
| `backend/emit.rkt` | `slot-home` / `slot-global-home` | 逐指令 home / 帧槽强制访问 |
| `backend/image.rkt` | `build-program` / `emit-image` / `emit-program` | 固定 measure→link→encode 顺序；出段字节与镜像 |
| `backend/source-map.rkt` | `code-offset-map` / `code-positions` / `asm-listing` | 位置与来源 |

**不变量**

- 度量先于 link，编码晚于 link（`E8`）；
- measure 与 emit 使用同一份 section 内容，尺寸不漂移；
- `ordered-sections` 双向校验 `layout` 与 `collect-sections`（`E7`）；
- 地址常量 `li`+`nop` 固定 16B，使编码长度与地址值无关；
- 无重定位（`E5`）；
- `backend` 不计算 liveness/着色，只读 `bir-code.regs` + `bir-code.instr-homes`；
- `i-spill`/`i-reload` 永远走帧槽；普通 `slot-load/store` 按当前指令处 home 决定路径。

---

## 7. 语言消费层与组合层

### 7.1 `lang/rt`：rt 前端 + lowering

```text
expanded syntax-stream + imported value/type
  │
  ├─ declare-rt-module
  │    → rt-declarations{types, structs, funs, globals, decls}
  ├─ resolve-rt-provides
  │    → value/type export tables
  ├─ annotate-rt-body
  │    → 带局部 scope/binding 的 syntax stream
  ├─ parse-rt-module
  │    → rt-module{types, structs, inits, defs, exports}
  ├─ typecheck-module
  │    → 每个节点填满 type
  ├─ optimize-module
  │    → 常量折叠
  ├─ flow-function
  │    → flow-code（ANF + blocks）
  ├─ core-check!
  │    → 定值/全路径返回/可达性/尾形状
  └─ lower-module / lower-program
       → core BIR
```

`lang/rt` 允许知道 `frontend` 的 syntax-stream/interface、`types` 的 type、
`typecheck` 的 API、`core` 的 BIR。它不 require `liveness`、`regalloc`、`backend`。

### 7.2 `lang/asm`：asm 模块消费者

```text
expanded syntax-stream
  → parse-asm-module
      ├─ labels / blocks / instrs
      ├─ imported rt procedure labels
      └─ imported asm labels
  → asm-module{path, blocks, exports}
  → driver/image 转成 b-section
```

### 7.3 `layout`：布局边界（支持边界）

```text
layout-form + sizes + module-order + pre-place
  → elaborate-layout
      ├─ region（base/after + size/align/flags）
      ├─ symbol（at / region+offset / size cursor）
      ├─ place（显式 / 默认）
      ├─ 开放 region 收尾
      └─ 区间/容量检查
  → layout
  → link（layout-bind 的链接侧）
  → backend
```

`layout` 依赖 `common` + `types`；不依赖前端展开器或 BIR 分配。

### 7.4 `asm-region`：asm 局部作用域与 lower

```text
BIR i-asm + regs/instr-homes
  → asm-region/lower
      ├─ coalesce
      │    ├─ 只看 out/inout 的 BIR slot
      │    ├─ 只有当该 i-asm 处 home 仍生效时才加 fixed-reg
      │    └─ memory interval 不 coalesce，保留边界 load/store
      ├─ i-asm->region
      ├─ asm-region/validate
      ├─ liveness/region
      ├─ regalloc/region
      ├─ rewrite vreg → preg + native 指令
      └─ 同步 instr-homes
           ├─ coalesce/elaborate 会替换 i-asm 对象
           ├─ 旧对象的 home 表复制到新对象
           └─ 未同步 → backend 会丢掉该指令处的 home
  → BIR with native i-asm
```

**asm 后端的变换链**

```text
slot RA
  ├─ 每个 live interval 单独着色
  ├─ 每槽只保留一个 home
  ├─ memory interval 在指令/块边界插入 i-spill / i-reload
  └─ 生成 regs + instr-homes
        │
        ▼
asm-region/lower
  ├─ i-asm 处 home 生效 → coalesce 成 region fixed-reg
  ├─ i-asm 处 memory → 不 coalesce，边界 load/store 保留
  ├─ region 内部仍独立 vreg/fixed/着色
  └─ i-asm 对象被替换 → instr-homes 重新挂到新对象
        │
        ▼
backend
  ├─ slot-load/store 按当前 i-asm 处 home 选寄存器或帧槽
  └─ i-spill/i-reload 强制帧槽
```

`asm-region` 保留 region/validate/elaborate；liveness 和 regalloc 分别下沉到
`liveness/region-liveness.rkt` 与 `regalloc/region-alloc.rkt`，`vasm` 的桥接并入
`asm-region/lower.rkt`。

**当前约束**

- asm region 仍是直线块，没有 CFG liveness，也不做 region 内 spill；
- asm 块之间不共享 vreg/temp/fixed；跨块值走 BIR 槽；
- `instr-homes` 以指令对象 `eq?` 为 key，`asm-region/lower`/未来任何替换指令对象的 pass 都必须
  把 home 表同步到新对象；
- `machine-test` 与 `rt-asm-ext-test` 已覆盖“lower 替换后新 i-asm 仍在 instr-homes 中”。

### 7.5 `driver`：组合根

```text
driver/compile-program
  ├─ read-program-files
  ├─ link-runtime（rt.mem + rt + 按需 alloc + rt.boot）
  ├─ frontend/expand-program
  ├─ driver/analyze-program（语言分析编排）
  ├─ driver/compile-image
  └─ driver/cli / write image
```

`driver` 可以依赖所有边界，但**不实现算法**：它只固定阶段顺序、传数据、报错。
`driver/analyze-program.rkt` 目前包含 rt/asm 的具体分析分支；长期可拆成
`lang/rt/analyze.rkt` + `lang/asm`，driver 只调用。

---

## 8. 当前文件 → 目标位置

| 当前 | 目标 | 动作 |
|---|---|---|
| `common/syntax.rkt` | `common/syntax.rkt` | 保留 |
| `common/scope.rkt` | `common/scope.rkt` | 保留 |
| `common/key.rkt` | `common/key.rkt` + `types/ivar.rkt` | 拆 IntVar |
| `common/source.rkt` | `common/source.rkt` | 保留 |
| `common/module-form.rkt` | `common/module-form.rkt` | 保留 |
| `common/hash.rkt` | `common/hash.rkt` | 保留 |
| `common/graph.rkt` | `common/graph.rkt` + `regalloc/color.rkt` | 拆着色 |
| `common/registers.rkt` | `common/registers.rkt` | 保留 |
| `common/type.rkt` | `types/type.rkt` | 移动 |
| `common/check-type.rkt` | `types/check-core.rkt` | 移动 + 改名 |
| `common/module-symbol.rkt` | `types/label-chain.rkt` + `types/type.rkt` + `types/module-symbol.rkt` | 拆文件 |
| `common/frame.rkt` | `core/frame.rkt` | 移动 |
| `common/bir.rkt` | `core/bir.rkt` | 移动 |
| `syntax/api.rkt` | `frontend/api.rkt` | 移动 + 去重导出 |
| `syntax/reader.rkt` | `frontend/reader.rkt` | 移动 |
| `syntax/expand.rkt` | `frontend/expand.rkt` | 移动 |
| `syntax/env.rkt` | `frontend/initial-env.rkt` | 移动 + 改名 |
| `syntax/prim.rkt` | `frontend/phase1-prims.rkt` | 移动 + 改名 |
| `syntax/prelude.rkt` | `frontend/boot-prelude.rkt` | 移动 + 改名 |
| `syntax/eval.rkt` | `frontend/phase1-eval.rkt` | 移动 + 改名 |
| `syntax/phase1-env.rkt` | `frontend/phase1-env.rkt` | 移动 |
| `syntax/syntax-pattern.rkt` | `frontend/syntax-pattern.rkt` | 移动 |
| `syntax/syntax-rules.rkt` | `frontend/syntax-rules.rkt` | 移动 |
| `syntax/syntax-case.rkt` | `frontend/syntax-case.rkt` | 移动 |
| `modules/api.rkt` | `frontend/modules/api.rkt` | 移动 |
| `modules/interface.rkt` | `frontend/modules/interface.rkt` | 移动 |
| `modules/require-spec.rkt` | `frontend/modules/require-spec.rkt` | 移动 |
| `modules/protocol.rkt` | `frontend/modules/link-protocol.rkt` | 移动 + 改名 |
| `driver/expand-program.rkt` | `frontend/expand-program.rkt` | 下沉 |
| `lang/rt/model.rkt` | `lang/rt/core-expr.rkt` | 改名 |
| `lang/rt/declare.rkt` | `lang/rt/declare.rkt` | 保留 |
| `lang/rt/scope.rkt` | `lang/rt/binders.rkt` | 改名 |
| `lang/rt/parse.rkt` | `lang/rt/parse.rkt` | 保留 |
| `lang/rt/typecheck.rkt` | `lang/rt/typecheck.rkt` | 保留；引擎拆到 `typecheck/engine.rkt` |
| `lang/rt/optimize.rkt` | `lang/rt/optimize.rkt` | 保留 |
| `lang/rt/flow.rkt` | `lang/rt/flow-core.rkt` | 改名 |
| `lang/rt/core-cfg.rkt` | `lang/rt/flow-cfg.rkt` | 改名 |
| `lang/rt/provide.rkt` | `lang/rt/provide.rkt` | 保留 |
| `lang/rt/prelude.rkt` | `lang/rt/prelude.rkt` | 保留 |
| `lang/rt/prims.rkt` | `lang/rt/prims.rkt` | 保留 |
| `lang/rt/api.rkt` | `lang/rt/api.rkt` | 移动 + 去重导出 |
| `lang/asm/model.rkt` | `lang/asm/asm-module.rkt` | 改名 |
| `lang/asm/parse.rkt` | `lang/asm/parse.rkt` | 保留 |
| `bir/lower-rt.rkt` | `lang/rt/lower.rkt` | 移动 |
| `bir/bir-cfg.rkt` | `core/bir-cfg.rkt` | 移动 + 改名 |
| `bir/verify.rkt` | `core/verify.rkt` | 移动 |
| `bir/slot-regs.rkt` | `regalloc/slot.rkt` | 移动 |
| `bir/api.rkt` | `core/api.rkt` + `regalloc/api.rkt` | 拆分门面 |
| `machine/model.rkt` | `liveness/machine-view.rkt` | 移动 + 改名 |
| `machine/linearize.rkt` | `liveness/linearize.rkt` | 移动 |
| `machine/liveness.rkt` | `liveness/cfg.rkt` | 移动 |
| `machine/api.rkt` | `liveness/api.rkt` | 移动 |
| `asm-region/model.rkt` | `asm-region/region-model.rkt` | 改名 |
| `asm-region/validate.rkt` | `asm-region/validate.rkt` | 保留 |
| `asm-region/elaborate.rkt` | `asm-region/elaborate.rkt` | 保留 |
| `asm-region/analysis.rkt` | `liveness/region-liveness.rkt` | 下沉 |
| `asm-region/regalloc.rkt` | `regalloc/region-alloc.rkt` | 下沉 |
| `asm-region/adapter.rkt` | `asm-region/lower.rkt` | 合并 |
| `vasm/elaborate.rkt` | `asm-region/lower.rkt` | 合并 + 去 vasm 名 |
| `vasm/api.rkt` | `asm-region/api.rkt` | 合并门面 |
| `layout/layout.rkt` | `layout/plan.rkt` | 改名 |
| `layout/mexpr.rkt` | `layout/mexpr.rkt` | 保留 |
| `layout/link.rkt` | `layout/link.rkt` | 保留 |
| `layout/elaborate.rkt` | `layout/elaborate.rkt` | 保留 |
| `layout/api.rkt` | `layout/api.rkt` | 保留 |
| `backend/emit.rkt` | `backend/sections.rkt` + `backend/emit.rkt` + `backend/image.rkt` + `backend/source-map.rkt` | 拆文件 |
| `backend/effects.rkt` | `backend/effects.rkt` | 保留 |
| `backend/api.rkt` | `backend/api.rkt` | 更新导出 |
| `driver/program.rkt` | `driver/compile-program.rkt` | 改名 |
| `driver/analyze-program.rkt` | `driver/analyze-program.rkt` | 先保留 |
| `driver/image.rkt` | `driver/compile-image.rkt` | 改名 |
| `driver/cli-rt.rkt` | `driver/cli.rkt` | 改名 |
| `asm-region/tests.rkt` | `tests/asm-region-test.rkt` | 收进统一 tests |
| `tests/*` | `tests/*` | 保持；测试名跟随功能，不做批量改名 |

---

## 9. 边界契约

| API | 输入 | 输出 | 规范形式 |
|---|---|---|---|
| `common/api` | 无 | syntax/scope/key/source/module-form/hash/graph/registers | 记录树 + 纯数据 |
| `frontend/api` | 文本/路径/forms | `program-expansion` / `module-interface` | 记录 + syntax，可 `stx->datum` |
| `types/api` | 前端类型 | type/core 投影/相等/`module-symbol` | 记录树，可 datum 往返 |
| `typecheck/api` | core-expr + 环境 | 填满 type 的 core-expr | 记录树 |
| `core/api` | flow-core | BIR / 校验 | 记录树 + `regs`/`instr-homes` 注解 |
| `liveness/api` | BIR/region | live 集/live interval/干涉图 | 记录 + hash/vector |
| `regalloc/api` | interval/range + candidates + 分区 | `regs + instr-homes` / `ar-allocation` | 记录 + hash |
| `backend/api` | BIR（regs + instr-homes）+ layout + asm | 字节/镜像/build/source map | 字节 + 纯数据 |
| `layout/api` | layout-form + sizes | `layout` / bind | 纯数据（L12） |
| `asm-region/api` | raw region / BIR i-asm | checked region / allocation / 已 native 化 BIR（instr-homes 已同步） | 记录树 |

**门面规则**

- 边界外只 `require` 目标边界的 `api.rkt`；
- `api.rkt` 不 `all-from-out` 其他边界的 `api.rkt`；
- 层内文件可以互相 require，但不能把内部路径泄漏给层外；
- 跨边界只传纯数据或“记录 + s-expression 形式”，不传闭包/AST/编译期对象（`14 §1 P5`）。

---

## 10. 依赖纪律

本次重整**不新增架构测试文件**（包括 `tests/arch-test.rkt`）。

理由：搬迁阶段目录和门面会持续变化，依赖白名单需要反复改，维护成本高于收益。
边界稳定后是否值得机械化，留到以后再讨论。当前用三条代码约定维持：

1. 跨边界只 `require` 目标边界的 `api.rkt`；
2. `api.rkt` 不 `all-from-out` 其他边界的 `api.rkt`；
3. 依赖方向以 §4 的表为准，代码评审时对照。

搬迁时可以用下面的只读检查辅助 review（不落成测试文件）：

```sh
# 跨边界 require 的实际落点
grep -rn 'require.*"\.\./.*api\.rkt"' compiler --include='*.rkt'

# api 是否重导出别的边界
grep -rn 'all-from-out ".*api\.rkt"' compiler --include='api.rkt'
```

约束仍然成立：`common` 不 require 其他边界；`core` 不 require `liveness`/`regalloc`/`backend`；
`liveness` 不 require `regalloc`/`backend`；`backend` 不 require `frontend`/`lang`/`typecheck`。

---

## 11. 迁移顺序

每一步结束都要求：

```sh
racket compiler/tests/run.rkt -j 4
```

全绿，且 QEMU 样例输出不变。路径改动与行为改动分开提交。

### 阶段 0：依赖与命名盘点（不新增测试）

- 盘点当前所有跨边界 require 和 api 重导出，形成清单；
- 按 §5.2 的改名表盘点路径改动，标出需要兼容重导出的文件；
- 不改代码。

**验收**：清单完整；不新增测试文件。

### 阶段 1：纯数据拆分（不改变行为）

- `common/type.rkt` → `types/type.rkt`；
- `common/check-type.rkt` → `types/check-core.rkt`；
- `common/module-symbol.rkt` → `types/label-chain.rkt` + `types/type.rkt` + `types/module-symbol.rkt`；
- `common/key.rkt` 的 IntVar → `types/ivar.rkt`；
- `common/frame.rkt` → `core/frame.rkt`；
- `common/bir.rkt` → `core/bir.rkt`；
- `common/registers.rkt` 保持 `common/registers.rkt`；
- 更新所有 require，保持 `api.rkt` 暂时兼容重导出。

**验收**：全量测试通过；`common` 不再包含 type/BIR/frame。

### 阶段 2：活跃性 + 图着色

- `machine/model.rkt` → `liveness/machine-view.rkt`；
- `machine/linearize.rkt` → `liveness/linearize.rkt`；
- `machine/liveness.rkt` → `liveness/cfg.rkt`；
- `asm-region/analysis.rkt` → `liveness/region-liveness.rkt`；
- `common/graph.rkt` 的 `degree-order`/`greedy-color` → `regalloc/color.rkt`；
- `bir/slot-regs.rkt` → `regalloc/slot.rkt`；
- `asm-region/regalloc.rkt` → `regalloc/region-alloc.rkt`；
- `regalloc` 只依赖 `liveness`，不反向；
- 保留 `regs + instr-homes` 的分配结果与局部 interval spill（`0029`）。

**验收**：`liveness-test`、`regalloc-test`、`local-spill-test`、`machine-test`、`srcloc-test` 全绿；
asm/alloc 的 QEMU 输出不变；`asm-region/lower` 替换后的 `i-asm` 仍在 `instr-homes` 中。

### 阶段 3：前端收口

- `syntax/*` → `frontend/*`，同时完成 §5.2 的改名：
  `env.rkt` → `initial-env.rkt`，`eval.rkt` → `phase1-eval.rkt`，
  `prim.rkt` → `phase1-prims.rkt`，`prelude.rkt` → `boot-prelude.rkt`；
- `modules/protocol.rkt` → `frontend/modules/link-protocol.rkt`；
- `driver/expand-program.rkt` → `frontend/expand-program.rkt`；
- `frontend/api.rkt` 不再重导出 `common/api`；
- `driver` 只调用 `frontend/api`。

**验收**：`generic-expand`、`expand-program` 全绿；frontend 的 require 只指向 `common/api` 与 `types/api`。

### 阶段 4：类型检查引擎

- `typecheck/engine.rkt` 抽出 unify/join/ivar/literal 范围；
- `lang/rt/typecheck.rkt` 只保留 rt 规则和节点遍历；
- `typecheck/api.rkt` 暴露引擎接口；
- `types` 不依赖 `typecheck`。

**验收**：`rt-typecheck` 全绿；`typecheck` 边界可单独 require。

### 阶段 5：核心语法、asm 与后端边界

- `bir/bir-cfg.rkt` → `core/bir-cfg.rkt`；
- `bir/verify.rkt` → `core/verify.rkt`；
- `bir/lower-rt.rkt` → `lang/rt/lower.rkt`；
- `vasm/elaborate.rkt` + `asm-region/adapter.rkt` → `asm-region/lower.rkt`；
  coalesce 只在当前 `i-asm` 处 home 生效时发生，并把 `instr-homes` 同步到新 `i-asm`；
- `asm-region/model.rkt` → `asm-region/region-model.rkt`；
- `layout/layout.rkt` → `layout/plan.rkt`；
- `backend/emit.rkt` 拆成 `backend/sections.rkt`、`backend/emit.rkt`、
  `backend/image.rkt`、`backend/source-map.rkt`；
- `driver/program.rkt` → `driver/compile-program.rkt`；
  `driver/image.rkt` → `driver/compile-image.rkt`；
  `driver/cli-rt.rkt` → `driver/cli.rkt`；
- `backend` 只读 `bir-code.regs` + `bir-code.instr-homes`，不 require `regalloc`。

**验收**：`rt-lower`、`rt-vasm`、`image`、`program` 全绿；QEMU 输出不变；
`i-spill`/`i-reload`、局部 interval、asm coalesce 的现有测试不变。

### 阶段 6：清理与收紧

- 删除所有临时 `api.rkt` 重导出；
- `driver/analyze-program.rkt` 的语言分支下沉（可选）；
- 做一次人工依赖复查，确认跨边界 require 全部走 `api.rkt`；
- 更新 `compiler/README.md`、`design/stable/14-engineering.md` 的目录表和 DAG；
- 更新 `design/notes/` 的实现地图与文件名索引。

**验收**：全量测试 + QEMU 通过；文档与目录一致；跨边界 require 全部走 `api.rkt`。

---

## 12. 决策、风险、未决

### 已决定

1. **`common` 只放无阶段语义的底座。**
   类型、BIR、frame、着色都不在 common。

2. **`types` 与 `typecheck` 分开。**
   `types` 只做表示/投影/相等；`typecheck` 才做 unify/join/诊断。

3. **`liveness` 与 `regalloc` 分开。**
   liveness 产出 live 集/interval；regalloc 产出颜色与 spill。

4. **BIR 是唯一共享核心语法。**
   不统一 rt/scheme 的 core-expr（`R13`）。

5. **`bir-code.regs` + `instr-homes` 是注解。**
   `core` 定义字段；`regalloc` 写值；`backend`/`asm-region/lower` 读值。
   `regs` 是槽的唯一 home；`instr-homes` 只表示该指令处 home 是否生效。

6. **api 不重导出其他边界。**
   消费者 require 每个边界自己的 `api.rkt`。

7. **不新增 `tests/arch-test.rkt`。**
   搬迁期不维护依赖白名单；边界靠 api-only 约定和代码评审维持。

8. **槽分配单位是 live interval，每槽仍只有一个 home。**
   未着色的 interval 留在帧槽；局部 spill/reload 在指令/块边界插入；
   asm coalesce 只在当前 `i-asm` 处 home 生效时发生。

### 风险

| 风险 | 处理 |
|---|---|
| 文件移动导致大量路径改动 | 阶段 1/2 只改路径，不改行为；每步全量测试 |
| `typecheck` 抽引擎过度抽象 | 引擎只做 unify/join/ivar/literal；节点遍历留在 `lang/rt` |
| `liveness` 和 `asm-region` 的 live 结构不同 | 只共享概念和 regalloc 着色器，不强行共用记录 |
| `instr-homes` 以指令对象 `eq?` 为 key，pass 替换对象会丢表 | `asm-region/lower` 已同步复制；新增 pass 若替换指令对象必须同步；`machine-test`/`rt-asm-ext-test` 覆盖 |
| 局部 spill 的混合前驱 | 目标块首为 home 且存在 memory 前驱时，home 前驱末尾也必须 spill；`local-spill-test` 覆盖 |
| `module-symbol` 归属导致 frontend → types | 允许 frontend 只 import `types/api` 的 `module-symbol`，并在代码注释/评审中记录为例外边 |
| `registers.rkt` 放 common 是否合适 | 它是目标 ABI 常量，不含算法；先放 `common/registers.rkt`，若 target 内容增长再拆 `target/` 边界 |
| `driver` 继续知道局部细节 | 先保留编排，阶段 6 再下沉；`driver` 不实现算法是底线 |

### 未决

1. `layout` 是否升级为第 9 个正式边界，还是保持“支持边界”？
2. `typecheck/engine` 的接口形态：回调表还是显式 `check-node` 协议？
3. `driver/analyze-program.rkt` 是否拆成 `lang/rt/analyze.rkt` + `lang/asm/analyze.rkt`？
4. `backend/emit.rkt` 的四文件拆分是否在阶段 5 一次完成，还是先留单文件、只改名？

这些未决项不阻塞阶段 1；阶段 1 只做纯数据移动，不碰这些选择。
