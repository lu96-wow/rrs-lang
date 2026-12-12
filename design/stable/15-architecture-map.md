> **后端分配现状（重要）**：默认且唯一 backend 是 MIR（见 `notes/mir.md`）。
> 本文下方关于 `liveness/`、`regalloc/slot`、`asm-region/allocate`、
> `slot-allocation`、`instr-homes`、`i-spill`、`i-reload` 的图与表是**历史记录**，
> 对应实现已删除。当前路径是：
> `BIR -> mir/select -> barrier -> ABI -> MIR liveness/RA/spill -> finalize -> mir/emit -> mir/sections`。

# 15 · 架构重整：功能域、主干数据流与 scheme 接入

> 本文把当前实现固定成 **8 个功能域 + 支撑层**，给出主干图和每个域的局部设计图，
> 并列出接入 `scheme` 必须补齐的共享契约。
>
> 它不改变 `01`–`13` 的语言/ABI 语义；语义仍以各专文与 `README §5` 不变量表为准。
> 本文只回答：**谁拥有什么、输入输出是什么、什么绝对不能跨过去、`scheme` 从哪里接。**
>
> 当前基线：`racket compiler/tests/run.rkt -j 8`，24/24 通过。`rt` 路径已经完整；
> `scheme` 只有设计，没有工作树实现。

---

## 1. 重整结论

### 1.1 八个功能域

| # | 功能域 | 一句话职责 | 当前目录 |
|---|---|---|---|
| F1 | 前端 · 读取器 | 文本 → 带 srcloc 的 syntax | `frontend/reader.rkt` |
| F2 | 前端 · 宏展开 | syntax → syntax + 模块图 / 三路数据 | `frontend/` |
| F3 | 核心类型 | 类型的表示、身份、检查投影 | `types/` |
| F4 | 类型检查 | unify/join/ivar/字面量收口；不含语言 AST | `typecheck/` |
| F5 | 核心语法 | core-expr、flow、BIR、machine IR、verify | `lang/*/core-expr`、`core/` |
| F6 | 活跃性分析 | machine view → use/def → CFG liveness → live interval | `liveness/` |
| F7 | 图着色 | alloc-node → 干涉图 → 贪心着色 → spawn home / spill；默认路径是 MIR vreg（legacy 仍有 slot home） | `regalloc/`、`mir/` |
| F8 | 后端 | machine-module → section/measure → link → encode → image | `backend/` |

支撑层：

| 层 | 职责 |
|---|---|
| `common/` | 无阶段语义的底座：syntax/scope/hname/key/source/graph/registers |
| `lang/rt/` | `rt` 语言消费者：declare/binders/parse/typecheck/optimize/flow/lower |
| `lang/scheme/` | `scheme` 语言消费者（目标，见 §6） |
| `lang/asm/` | 独立 asm module 消费者 |
| `layout/` | region/section/symbol/place/link；地址唯一真值 |
| `asm-region/` | 内嵌 asm 的校验、统一分配编排、spill plan、native 化 |
| `driver/` | 组合根：固定阶段顺序、runtime 文件列表、产物组合 |

### 1.2 三条不可动的线

1. **BIR 是两个运行期 profile 的唯一收敛点（R13）。**
   `rt` 与 `scheme` 只在 BIR 之前分叉；BIR 之后只有一份 verify/liveness/regalloc/backend。
2. **分配状态不写回 BIR。**
   `slot-allocation` / `asm-allocation` 是独立数据；backend 只消费 `machine-module`。
3. **layout 是地址唯一真值（E7）。**
   section 只有大小；地址由 layout link 决定；`layout-spec` 只是投影。

### 1.3 重整动作的性质

本轮重整是 **切所有权**，不是把文件搬来搬去：

- 先把每个功能域的输入/输出/禁止依赖写死；
- 再按需要拆目录、拆 `api.rkt`；
- `scheme` 接入只新增消费者与共享 BIR 契约，不复制后端。

---

## 2. 主干架构

### 2.1 总图

```text
                         ┌──────────────────────────────┐
 text ──reader──────────▶│ syntax（有 scope，有 srcloc） │
                         └──────────────┬───────────────┘
                                        │
                         ┌──────────────▼───────────────┐
                         │ frontend/expand-program       │
                         │ phase-0/1 展开 + 模块图       │
                         │ → program-expansion           │
                         │   { order, interfaces,        │
                         │     expansions, protocol }    │
                         └───────┬──────────────┬────────┘
                                 │              │
              ┌──────────────────▼───┐   ┌──────▼─────────────────┐
              │ lang/rt              │   │ lang/scheme（目标）     │
              │ binders/parse        │   │ binders/parse            │
              │ typecheck/optimize   │   │ static/free-vars/classify│
              │ flow                 │   │ （无类型检查）           │
              └──────────┬───────────┘   └──────────┬──────────────┘
                         │                          │
                         │  rt core-expr            │  scheme core-expr
                         └────────────┬─────────────┘
                                      │ lower（各自）
                                      ▼
                         ┌──────────────────────────────┐
                         │ core/BIR（唯一共同目标 R13）   │
                         │ slot + block + label/branch   │
                         └──────────────┬───────────────┘
                                      │ verify
                                      ▼
                         ┌──────────────────────────────┐
                         │ liveness                     │
                         │ machine view → live interval  │
                         └──────────────┬───────────────┘
                                      │
                                      ▼
                         ┌──────────────────────────────┐
                         │ regalloc / asm-region        │
                         │ alloc-node → 图着色 → home    │
                         └──────────────┬───────────────┘
                                      │ machine-module
                                      ▼
                         ┌──────────────────────────────┐
                         │ backend                      │
                         │ collect → measure → emit      │
                         └──────────────┬───────────────┘
                                      │
                         ┌────────────▼───────────────┐
                         │ layout：link / place / bind │
                         │ measure 后定地址（E8）      │
                         └────────────┬───────────────┘
                                      ▼
                         ┌──────────────────────────────┐
                         │ encode → image + source map   │
                         └──────────────────────────────┘
```

### 2.2 表示与产物

| 表示/产物 | 产生者 | 消费者 | 跨过后消失的东西 |
|---|---|---|---|
| text | 宿主 | `frontend/reader` | 原文 |
| syntax | reader / expander | expander / 语言 binders/parse | — |
| `program-expansion` | `frontend/expand-program` | `driver/analyze-program` | scope 仍在 syntax 里 |
| core-expr | `lang/*/parse` | 语言 static/typecheck/flow/lower | **scope 在 parse 后消失** |
| flow-core | `lang/rt/flow-core`（scheme 可选） | `lang/*/lower` | 语言 AST 形状 |
| BIR | `lang/*/lower` | verify/liveness/regalloc/backend | **语言语法在 lower 后消失** |
| machine-module | regalloc/asm-region lower | backend | 分配中间态 |
| section | backend collect/measure | layout link | 无地址 |
| image | backend encode | 宿主/QEMU | 无运行期重定位 |

### 2.3 阶段与当前代码落点

| 阶段 | 当前入口 | 输入 → 输出 |
|---|---|---|
| 读入 | `read-syntax-file` | 文件 → `(listof syntax)` |
| 展开 | `expand-program` | forms → `program-expansion` |
| 分析 | `driver/analyze-program` | expansion → `program-analysis` |
| rt 前端 | `declare-rt-module` → `annotate-rt-body` → `parse-rt-module` → `typecheck-module` → `optimize-module` → `flow-function` → `core-check!` | syntax-stream → checked rt module + flow |
| lower | `lower-program` | checked rt modules → `bir-module` |
| 验证 | `verify-module` | BIR → 校验后的 BIR |
| asm 准备 | `prepare-asm-regions` | BIR 中的 `i-asm` → checked region |
| 分配 | `allocate-registers` | BIR + asm → `allocated-module` |
| asm lower | `lower-asm-regions` | allocated → `machine-module` |
| 成段/度量 | `collect-sections` / `measure-sections` | machine-module → `b-section` + sizes |
| 布局 | `elaborate-layout` / `resolve-layout-bindings` | layout-form + sizes → `layout` |
| 编码/产物 | `emit-image` / `build->flat-image` | build → 段字节 / flat image |
| 来源映射 | `code-offset-map` / `code-positions` / `asm-listing` | build + sections → code map |

---

## 3. 功能域边界

### 3.1 总表

| 功能域 | 拥有 | 输入 → 输出 | 明确不知道 | 当前文件 |
|---|---|---|---|---|
| **F1 reader** | 词法、datum、srcloc、source | text → syntax | scope、宏、类型、IR、分配 | `frontend/reader.rkt`、`common/source.rkt` |
| **F2 expander** | scope flip、宏应用、phase 0/1、模块图、interface/require/provide/protocol | syntax → `program-expansion` | 语言 core form、类型规则、BIR、分配 | `frontend/*`、`frontend/modules/*` |
| **F3 core types** | `type` struct、整数族、label-chain、check-core、module-symbol、IntVar 表示 | 类型表示 → 类型身份/投影 | unify/join、语言 AST、BIR、分配 | `types/*` |
| **F4 typecheck** | unify/join、ivar 收口、期望类型、literal 范围 | check-core + ivar → 收口结论 | 语言 AST、节点遍历、BIR、分配 | `typecheck/engine.rkt` |
| **F5 core syntax** | core-expr 生命周期、BIR、machine IR、frame/slot、BIR CFG、verify | 语言 flow/core-expr → BIR → 校验 | reader/宏/类型规则/着色 | `lang/*/core-expr`、`core/*` |
| **F6 liveness** | machine view、use/def/clobber、CFG liveness、live interval、干涉关系 | BIR/asm events → live 集/interval | 选颜色、spill、发射 | `liveness/*` |
| **F7 graph coloring** | alloc-node、干涉图、degree order、greedy、vreg home、spill 改写；legacy 保留 slot home | MIR vreg + 候选 + 分区 → final MIR locations（legacy → `slot-allocation`） | asm 语法、section、编码 | `mir/allocate`、`regalloc/*`；legacy: `asm-region/allocate` |
| **F8 backend** | effects、section/measure、BIR→native、image、source map | machine-module + layout → 字节/镜像 | 前端、类型、liveness、着色 | `backend/*` |
| **lang consumer** | 语言 core-expr、binders、parse、语言规则、lower | syntax-stream → BIR | liveness/regalloc/backend | `lang/rt/*`，目标 `lang/scheme/*` |
| **layout** | region/section/symbol/place/link、layout datum | layout-form + sizes → `layout` | 运行期 code/data、BIR | `layout/*` |
| **asm-region** | region 模型、校验、machine events、统一分配编排、spill plan、lower | BIR + `i-asm` → `machine-module` | region 内 CFG、地址布局 | `asm-region/*` |
| **driver** | 阶段顺序、runtime 文件列表、profile 选择、错误与产物组合 | 文件 → image/analysis | 各层算法 | `driver/*` |

### 3.2 依赖 DAG

只允许箭头方向；跨边界只 require 目标边界的 `api.rkt`。

```text
common
  ▲  ▲  ▲  ▲        ▲          ▲
  │  │  │  │        │          │
frontend  types  core  layout  registers(common)
            ▲     ▲  ▲
            │     │  │
       typecheck  │  │
                  │  │
              liveness
                  ▲
                  │
              regalloc ◀──── asm-region
                  ▲              ▲
                  │              │
               backend ──────────┘
                  ▲
                  │
               driver ──▶ lang/rt, lang/asm, lang/scheme
```

更严格地说：

| 边界 | 允许依赖 | 禁止依赖 |
|---|---|---|
| `common` | 无 | 其他所有边界 |
| `frontend` | `common`；`types` 仅用于 module-symbol/macro 身份 | 语言 consumer、`core`、分配、backend |
| `types` | `common` | `typecheck`、`core`、BIR |
| `typecheck` | `types`、`common` | 语言 AST、`core`、BIR |
| `core` | `common`、`types` | liveness/regalloc/backend/语言 consumer |
| `liveness` | `common`、`core` | regalloc/backend/asm 语法 |
| `regalloc` | `common`、`types`、`core`、`liveness` | asm-region/backend |
| `backend` | `common`、`types`、`core`、`layout`、`riscv-compiler` | frontend/lang/typecheck/liveness/regalloc |
| `asm-region` | `common`、`types`、`core`、`liveness`、`regalloc` | backend |
| `lang/*` | `common`、`frontend`、`types`；`lang/rt` 另可用 `typecheck`、`core` | 分配、backend |
| `layout` | `common`、`types` | BIR、语言 consumer |
| `driver` | 所有上述边界 | 直接实现算法 |

### 3.3 当前实现中的边界注意点

- `frontend` 目前有大量文件 `require` 整个 `types/api.rkt`，但实际只有
  `phase1-prims.rkt` 用到 `module-symbol?`；其余 require 是历史遗留。
  这可直接收敛：删除未使用的 require；若要保留类型身份依赖，可把 `types` 拆成
  `types/identity.rkt`（type/label-chain/module-symbol/ivar 表示）与
  `types/check-core.rkt`（检查投影），让 `frontend` 只依赖前者。
- `frontend/api.rkt` 不 re-export `types`，这是对的；不要因为 `phase1-prims` 的
  一个谓词把整个 `types` 重新导入前端门面。
- `regalloc` 不认识 asm；asm vreg 转 `alloc-node` 的工作在
  `asm-region/asm-nodes.rkt`，统一分配编排在 `asm-region/allocate.rkt`。
- `backend` 是唯一直接 require `riscv-compiler` 的边界；其他层不得出现
  `instruction-size` / `encode` / `la-pcrel`。
- `core` 只定义 BIR/machine/frame/CFG/verify 的数据结构与查询，不决定颜色，
  也不插入 `i-spill`/`i-reload`。这些是 regalloc 的输出。

---

## 4. 局部功能设计图

### 4.1 F1 · 前端读取器

```text
bytes ──▶ rstate{src,name,pos}
              │
              ├─ skip-space/comment
              ├─ read-datum
              │    ├─ list / improper list / vector
              │    ├─ symbol / number / string / char / boolean / bytes
              │    ├─ quote sugar
              │    └─ datum comment
              │
              ▼
          stx(datum, scopes, srcloc, props)
              │
              ▼
        (listof syntax)
```

| 项 | 设计 |
|---|---|
| 输入 | 文件/字符串/port |
| 输出 | `(listof syntax)`，scope 为空，srcloc 精确到字符区间 |
| 不负责 | scope 添加、宏展开、模块、语言 core form |
| 错误 | `reader-error`，带 srcloc |
| 关键不变量 | S1（每个位置都是 syntax）、S10（确定性） |

实现入口：

```text
read-syntax-file / read-syntax-string / read-syntax-port
  → read-syntax-all
    → read-datum
```

### 4.2 F2 · 前端宏展开

```text
forms
  │
  ▼
expand-program
  ├─ 建 modules: path → module-form
  ├─ source-order
  ├─ expand-one!(path)
  │    ├─ state: unstarted | expanding | expanded   ; 宏依赖环检测
  │    ├─ language-preludes[lang] 安装到 prelude scope
  │    ├─ expand-module
  │    │    ├─ module scope
  │    │    ├─ phase 0 body walk
  │    │    │    ├─ begin / override / require / provide
  │    │    │    ├─ layout-bind / bind-rt-entry → protocol
  │    │    │    ├─ #%define-syntaxes → phase 1 eval → macro binding
  │    │    │    ├─ begin-for-syntax → phase 1
  │    │    │    └─ 其他 form → expand-generic
  │    │    ├─ require handler
  │    │    │    ├─ macro import：先展开 provider
  │    │    │    └─ value/type import：只记录，不强制展开
  │    │    └─ 输出 module-expansion
  │    │         { syntax-stream, requires, provides, protocol,
  │    │           local-macros, imported-macros }
  │    ├─ resolve-provide-macros → module-interface
  │    └─ 记录 expansion/interface/order
  └─ link-protocol 汇总
       │
       ▼
program-expansion { order, interfaces, expansions, modules, protocol }
```

核心局部设计：

| 组件 | 输入 | 输出 | 规则 |
|---|---|---|---|
| `expand` | syntax + ectx | syntax | phase 0 走 `expand-generic`；phase 1 走 `expand-phase1` |
| `apply-transformer` | transformer + use-site syntax | 展开后的 syntax | S4 双重 flip；`intro` scope 只存在于输入/输出之间 |
| `expand-generic` | syntax | syntax | 只认 phase-0 通用 form；语言 form 原样递归子节点 |
| `expand-module` | module syntax + prelude | `module-expansion` | 两遍：先登记/安装，再完整展开；protocol 单独成流 |
| `expand-program` | forms + language-preludes | `program-expansion` | 按 require 按需展开；macro 环报错；value/type 环留给语言分析 |

边界：

- 宏展开器 **不解析语言 core form**，不建立 `define-fun`/`lambda` 的局部 binder。
  这是 `lang/*/binders` 的职责。
- 语言 prelude 是数据，不是回调；`rt` 的 `cond` 是这样装的，`scheme` 也这样装。
- `program-expansion` 只传纯数据/`syntax` + interface，不传展开闭包。
- 当前代码已能由宏生成 `require`/`provide`；`expand-program` 在遇到 require 时
  展开 provider，再做 macro 环检测（`expanding` 状态）。

### 4.3 F3 · 核心类型

```text
             ┌─────────────────────────────────────────┐
             │ type                                    │
             │ labels : label-chain                    │
             │ kind   : scalar|ptr|value|lambda-ptr|...│
             │ size/align/gc                           │
             │ info   : bnum|struct|array|ptr|...      │
             └──────────────┬──────────────────────────┘
                            │ type->check-core
                            ▼
             ┌─────────────────────────────────────────┐
             │ check-type                              │
             │ kind : bnum|bool|value|void|never|ptr|  │
             │        struct|array|lambda-ptr          │
             │ width/signed?/payload                   │
             └─────────────────────────────────────────┘
```

| 文件 | 拥有 | 不拥有 |
|---|---|---|
| `types/type.rkt` | 前端 `type` struct、内置整数族、addr/typed pointer、struct/array/lambda-ptr、type-env、datum 往返 | unify/join、AST 类型字段、BIR |
| `types/check-core.rkt` | `type->check-core`、check core 谓词/相等、pointer 兼容 | 语言规则、错误上下文 |
| `types/ivar.rkt` | IntVar 表示、resolve、set | 默认化策略（在 `typecheck`） |
| `types/label-chain.rkt` | 绑定/类型身份 label chain、intern | 名字解析、作用域 |
| `types/module-symbol.rkt` | module-symbol 组合、space/kind 校验、datum 往返 | provide/require 语义 |

关键规则：

- `type-equal?` 是前端身份；`check-core-equal?` 是检查视图。
  `addr` 与 `b64` 前端不同、检查 core 相同；struct 保留 nominal label；
  `(ptr S)` 保留 pointee。
- 检查 core 不是单射，不能从 check core 恢复前端类型。AST/声明/接口必须保留
  前端 `type`，只在检查阶段投影。
- `types` 不做 unify/join；`typecheck` 不构造 AST、不遍历节点。

### 4.4 F4 · 类型检查

```text
lang/*/typecheck（语言规则 + 节点遍历）
   │  读：type / check-core / ivar
   ▼
typecheck/engine
   ├─ unify!(a,b,what)
   ├─ join(a,b,what)
   ├─ fresh-int / default-ivars!
   ├─ expect-int! / expect-check! / expect-address!
   └─ literal-fits?
   │
   ▼
语言节点：type 字段被“填满”，ivar 已收口
```

| 规则 | 设计 |
|---|---|
| unify | 先 resolve ivar；`never` 吸收；void 只与 void；check core 相等；pointer 兼容 |
| join | 分支/`if` 合并；`join(τ, never)=τ`；其余走 unify |
| 字面量 | `IntVar`；上下文统一；未约束默认 `s64`；最后检查范围 |
| 地址 | `expect-address!` 给未约束字面量 `addr` 类型 |
| 错误 | 带语言上下文与 srcloc；engine 只抛 `typecheck` 错误 |

边界：

- `typecheck` **不写回 AST**，也不保存检查 core；语言消费者把结果放在自己的节点上。
- 节点遍历、错误上下文、聚合/place 规则全部在 `lang/rt/typecheck.rkt`。
- `scheme` 不使用 F4：动态类型；只做静态折叠与槽分类（§6）。

### 4.5 F5 · 核心语法

#### 4.5.1 两个“core”必须分开

```text
语言 core-expr（rt / scheme 各一份，scope 已消失）
  │  rt:  lang/rt/core-expr.rkt
  │  sch: lang/scheme/core-expr.rkt（目标）
  │
  ├─ rt  : flow-core（ANF + blocks）→ BIR
  └─ sch : static/free-vars/classify → lower → BIR
             │
             ▼
        core/BIR（共享）
             │
             ▼
        core/machine（分配后）
```

- `lang/*/core-expr` 是语言内部表示，不是共享契约；可以按语言增删节点。
- `core/bir.rkt` 是共享契约；两个 profile 的 lower 都只能产出它。
- `core/frame.rkt` 的 `slot` 是 BIR 的槽；`core/machine.rkt` 的
  `slot-allocation` / `machine-module` 是分配后的数据。
- `lang/rt/flow-cfg.rkt` 是 rt 的流分析（定值/全路径返回/尾形状），不是 BIR CFG；
  BIR CFG 在 `core/bir-cfg.rkt`。

#### 4.5.2 rt 的语言前端

```text
syntax-stream
  → declare-rt-module        模块级 name/type/fun/global
  → annotate-rt-body         局部 binder/scope
  → parse-rt-module          syntax → rt core-expr（type = #f）
  → typecheck-module         填满 type、收口 ivar、定值/聚合规则
  → optimize-module          纯原语常量折叠
  → flow-function            core-expr → flow-core（ANF blocks）
  → core-check!              结构/定值/全路径返回/tail
  → lower-program            flow-core → BIR
```

#### 4.5.3 BIR

```text
bir-module
  ├─ globals : bir-global(label, type, init)
  └─ codes   : bir-code(label, sym, params, ret, layout, entry, blocks, src)
                 ├─ block : bir-block(label, instrs, term, src)
                 └─ term  : i-jump | i-brz | i-brnz | i-ret | i-tailcall | #f
```

当前 rt BIR 指令族：

| 族 | 指令 | 备注 |
|---|---|---|
| 常量/搬运 | `i-const` `i-mov` | `i-const` 可放整数/符号/lambda-desc |
| 算术/规范化 | `i-binop` `i-norm` `i-cmp` | 窄整数靠 `i-norm` |
| 内存 | `i-load` `i-store` `i-copy-at` `i-zero` | 聚合整体操作 |
| 地址 | `i-addrof` `i-addr` | 帧槽地址/指针偏移 |
| 控制 | `i-label` `i-jump` `i-brz` `i-brnz` `i-ret` | `i-ret` 值可为 #f |
| 调用 | `i-call` `i-tailcall` | 当前是静态目标 |
| 全局 | `i-global-get` `i-global-set` | 模块全局 |
| asm | `i-asm` | rt 表达式级 vasm |
| 分配边界 | `i-spill` `i-reload` | regalloc 插入 |

`scheme` 接入时**不把语言语义塞进 backend**。原则是：`lang/scheme` 先把 scheme 语义降成
共享 BIR，再进入 verify/liveness/regalloc/backend。

| scheme 语义 | 降到共享 BIR 的方式 |
|---|---|
| `closure` | `i-alloc` + 对象头/desc/free 的普通 store；free list 语义留在 scheme lower |
| `box` | `i-alloc` + 普通 load/store（或 runtime helper） |
| `capture` / `resume` / prompt | 共享 ABI 序列 + runtime helper；若必须改 `sfp`/`seg`，只新增 **ABI 级** `i-segment-*`，不新增“prompt 语义”指令 |
| `i-call-indirect` / `i-tailcall-indirect` | 保留为共享 ABI 指令：目标在 slot，backend 只负责 code-desc/arity/建帧/跳转 |
| `i-safepoint` | 保留为共享 GC ABI 标记：无机器码，约束活值在帧槽 |
| `i-trap` | 保留为共享 machine ABI：只带 trap code |
| `i-alloc` | 保留为共享 heap ABI（scheme-only producer；backend 不需要知道对象是什么） |

共享 BIR 允许出现 **machine/ABI 指令**，不允许出现带语言语义的构造：
闭包 free list、box 可变位置、prompt/continuation 语义、scheme 的 fixnum 检查策略，都不应
由 backend 解释。`backend` 没有 `profile`/`lang` 参数，也不按 `rt`/`scheme` 分支；它只按
opcode 发射。`i-asm` 是 machine escape，不是 rt 语言语义，属于同一个例外。

这些共享 ABI 指令必须同时进入 `core/verify`、`liveness/linearize` 的 use/def、
`backend/emit`。scheme 语义指令（closure/box/prompt）在 `lang/scheme/select` 就应消失，
不能出现在 `machine-module` 里。

#### 4.5.4 验证

`verify-module` 的定位：lower 之后、liveness/regalloc/asm/backend 之前。

它只检查：

- slot/global/code 的类型与宽度自洽；
- 聚合槽不被当值；
- 指针/地址兼容；
- 调用/返回/尾调用与签名匹配；
- `i-copy-at` / `i-zero` 的尺寸/类型；
- 未知指令一律报错（防止新 BIR 指令悄悄穿透）。

因此新增 scheme 指令时，**verify 是第一个必须更新的消费者**。

### 4.6 F6 · 活跃性分析

```text
BIR code
  │  linearize-code
  │    ├─ 展平 block/指令/term
  │    ├─ 给每个位置 SlotIndex
  │    ├─ bir-instr-use-def / bir-term-use-def
  │    └─ #:extra-events ← asm-region/events
  ▼
mfunc { blocks, positions }
  │  machine-liveness
  │    ├─ block use = upward-exposed use
  │    ├─ IN/OUT 定点
  │    └─ before/after 逐指令活跃集
  ▼
mliveness
  │  live-intervals
  │    ├─ 每个 slot 在块内的活跃区间
  │    └─ 只合并“布局相邻 + CFG 有边”的块
  ▼
live-interval（slot → ranges）
  │  interference-from-intervals
  ▼
干涉图（可选；regalloc 也可用 alloc-node 重算）
```

| 项 | 设计 |
|---|---|
| 输入 | BIR code + 可选 machine events |
| 输出 | `mfunc`、`mliveness`、`live-interval`、干涉关系 |
| 不负责 | 选颜色、spill 决策、发射 |
| 关键点 | block use 必须是 upward-exposed；interval 合并必须同时满足布局相邻与 CFG 边 |
| asm | `i-asm` 展开为 `asm-start`/`asm-sub`/`asm-end` 事件；liveness 不依赖 asm 语法 |

### 4.7 F7 · 图着色

```text
BIR slots / asm vregs
  │
  ├─ regalloc/slot.rkt            BIR 槽节点
  │    candidate-slots → collect-slot-nodes
  │
  └─ asm-region/asm-nodes.rkt     asm vreg 节点
       vreg → alloc-node（fixed/forbidden/coalesce/cost）
  │
  ▼
alloc-node { var, owner, ranges, candidates, fixed,
             forbidden, coalesce, spill-cost, spillable?, key }
  │  node-interference
  ▼
干涉图
  │  degree-order（度降序 + 字符串序，确定性）
  ▼
greedy-color
  │  fixed / forbidden / reserved / available-for
  ▼
colors
  │
  ├─ BIR：choose-slot-homes → range-states → build-instr-homes
  │         insert-local-spills / insert-clobber-spills
  │         rebuild-instr-homes
  │
  └─ asm：asm-region/allocate → asm-colors / asm-plans
  ▼
slot-allocation { regs, instr-homes } + machine-code
```

| 项 | 设计 |
|---|---|
| 分配单位 | BIR 槽的一个 live interval；asm vreg 一个节点 |
| 槽 home | 一个槽仍只有一个 home；未着色的 interval 留在帧槽 |
| spill | `i-spill`/`i-reload` 在 home/memory 边界；永远访问帧槽 |
| asm vreg | 身份只在 region 内；跨 region 的值走 rt 槽 |
| 确定性 | 相同输入 ⇒ 相同着色（E2/S10） |
| 不负责 | liveness、asm 语法、section、编码 |
| spill 后 | `i-spill`/`i-reload` 写进 BIR 后必须重建 `instr-homes`；不能继续用插入前的 home 表 |

**SP1–SP6**：每个最终指令（含插入的 spill/reload）都有位置敏感 home；
`i-spill` 的 map 是 spill 前状态，`i-reload` 的 map 是恢复后状态；
call/asm 之后被 clobber 的 home 在 reload 前不得作为有效 home；
block 入口状态来自第一条原始指令或全局 `regs`。
细节与回归测试见 `notes/regalloc-spill-home.md`。

`regalloc` 与 `asm-region` 的分工：

- `regalloc`：通用 `alloc-node`、干涉图、图着色、BIR 槽 home、local/clobber spill；
- `asm-region`：asm 模型、校验、events、vreg→node、统一分配编排、spill plan、native 化；
- `asm-region` 调 `regalloc` 的通用原语，不把 asm 语法塞进 `regalloc`。

### 4.8 F8 · 后端

```text
machine-module
  │
  ├─ emit-bir-code        BIR → native-line（每指令 mark）
  ├─ collect-sections     module/kind → b-section（无地址）
  ├─ measure-sections     instruction-size → section 大小
  │
  ▼
layout link（layout/elaborate + resolve-layout-bindings）
  │  sizes → region/place/symbol 地址
  ▼
ordered-sections（layout 是唯一真值 E7）
  │
  ├─ make-final-spec → layout-spec
  ├─ build-program → riscv-compiler bind-labels/encode
  └─ build->flat-image
  ▼
image + code-offset-map + asm-listing
```

| 文件 | 职责 |
|---|---|
| `backend/effects.rkt` | vasm 表面指令 → native；读写/effects；物理寄存器规范化 |
| `backend/emit.rkt` | BIR → native；slot home 解析；native-line + src |
| `backend/sections.rkt` | collect/measure；code-desc/layout/全局/boot data |
| `backend/image.rkt` | build → image；link 符号地址；ordered-sections |
| `backend/source-map.rkt` | 地址 ↔ BIR 指令 ↔ native 行 ↔ source |

关键顺序（E8）：

```text
collect → measure → layout link → encode
```

- measure 只依赖指令形式，不需要 label 地址；
- 地址只在 layout link 后确定；
- encode 后尺寸冻结；
- backend 不计算 liveness/着色，只读 `machine-module` 的 `slot-allocation`。

### 4.9 支撑层局部图

#### layout

```text
layout-form（展开后的 layout module）
  ├─ region
  ├─ place
  ├─ symbol
  └─ entry
       │
       ▼
elaborate-layout(sizes, module-order)
  → layout { region-order, region, section, symbol, ... }
       │
       ▼
resolve-layout-bindings(requests)
  → pinned layout
```

`layout` 只产纯数据；不生成运行期 code/data，不进入 BIR。

#### asm-region

```text
BIR i-asm
  → validate
  → prepare（checked region）
  → events（asm-start/asm-sub/asm-end）
  → 统一 allocate（slot + vreg 同图）
  → lower（materialize → machine-module）
```

asm region 内没有独立 CFG；控制流来自 BIR。跨 region 的值必须走 rt 槽。

#### driver

```text
compile-program
  = runtime 固定源文件 + 用户文件
  → expand-program
  → analyze-program
  = rt/asm/layout 分析 + runtime order + protocol 检查
  → compile-image
  = lower → verify → asm prepare → allocate → asm lower
  → collect → measure → layout → image
```

driver 只固定顺序、传数据、报错；所有算法在各自边界。

---

## 5. 当前代码 / 功能域对照与重整建议

### 5.1 可以直接保持的

| 现状 | 判断 |
|---|---|
| `common` 无依赖 | 保持 |
| 每层一个 `api.rkt` | 保持 |
| `types` 表示 / `typecheck` 引擎分离 | 保持；这是 scheme 能绕开类型检查的前提 |
| `core` 只放 BIR/machine/frame/CFG/verify | 保持 |
| `liveness` 不选色 | 保持 |
| `regalloc` 不认识 asm | 保持 |
| `asm-region` 编排统一分配 | 保持 |
| `backend` 只依赖 `machine-module` | 保持 |
| `layout` 纯数据 | 保持 |

### 5.2 建议的目录分层（不要求一次搬完）

```text
compiler/frontend/
  api.rkt
  reader/        reader.rkt
  expander/      expand.rkt, initial-env, phase1-*, syntax-*
  modules/       interface, require-spec, link-protocol
  prelude/       boot-prelude
  expand-program.rkt
```

这样 F1/F2 的边界在目录上也可见；搬迁时只动 `require` 路径，不改 API。

`core/` 不建议拆成 `bir/`、`machine/`、`frame/` 等子目录：它们共享
`slot`/`bir-code` 类型，拆开只会增加反向依赖。保持单层，用文件划分即可。

### 5.3 不建议的“重整”

| 不建 | 理由 |
|---|---|
| `scheme/backend/` | E1：两个 profile 共用 BIR→native |
| `regalloc/asm/` | asm 节点由 asm-region 转成通用 alloc-node |
| `typecheck/scheme/` | scheme 不做静态类型检查 |
| 第二个 expander | 前端按 `lang` 只安装不同的 prelude 数据 |
| 运行期模块表/动态加载 | MO8/R2 |

---

## 6. 为 `scheme` 接入做准备

### 6.1 目标管道

```text
scheme source
  → 共享 reader
  → 共享宏展开器（scheme prelude 作为数据）
  → lang/scheme/binders       #%define-values / lambda / set! 的词法绑定
  → lang/scheme/parse         syntax → scheme core-expr
  → lang/scheme/static        静态变量 + 纯表达式折叠
  → lang/scheme/free-vars     自由变量、捕获、boxed?
  → lang/scheme/classify      每个 key/expr → raw | ptr | value
  → lang/scheme/lower         scheme core-expr → BIR
  → 共享 verify
  → 共享 liveness
  → 共享 regalloc
  → 共享 backend
```

与 `rt` 的差异只在上游：

| 项 | `rt` | `scheme` |
|---|---|---|
| 类型检查 | F4 | 不做 |
| 中间分析 | typecheck/optimize/flow | static/free-vars/classify |
| 闭包 | 无 | 有；BIR `i-closure` |
| box | 无 | 有；`i-box-*` |
| 延续/prompt | 无 | 有；`i-capture`/`i-resume`/`i-prompt-*` |
| 分配 | 无 | `i-alloc` + safepoint |
| 数值 | 机器语义 | fixnum 溢出/除零 `trap` |
| asm | 有 | 不直接写 |

### 6.2 目标目录

```text
compiler/lang/scheme/
  api.rkt
  prelude.rkt        scheme 宏：define / let / cond / quasiquote / ...
  core-expr.rkt      module-expr / code-expr / app-expr / set-expr / ...
  names.rkt          hname 生成/解析（与 rt/names 同构，不共享语言规则）
  declare.rkt        模块级 #%define-values、导出表、module-symbol
  binders.rkt        lambda / #%define-values / 局部作用域
  parse.rkt          syntax → core-expr
  static.rkt         静态变量、纯表达式折叠
  free-vars.rkt      自由变量、capture、boxed?
  classify.rkt       raw/ptr/value 分类
  lower.rkt          core-expr → BIR（含 closure/box/continuation/alloc）
  prims.rkt          原语目录与内联策略
```

职责边界：

| 文件 | 输入 → 输出 | 不负责 |
|---|---|---|
| `declare.rkt` | syntax-stream + imports → 模块声明/导出 | 类型检查 |
| `binders.rkt` | syntax-stream → 带局部 scope 的 syntax | parse |
| `parse.rkt` | annotated syntax → core-expr | 宏展开、类型检查 |
| `static.rkt` | core-expr → core-expr | 运行期错误重排 |
| `free-vars.rkt` | core-expr → 捕获/box 注解 | 分配 |
| `classify.rkt` | core-expr → 槽类注解 | 帧布局 |
| `lower.rkt` | 注解 core-expr → BIR | liveness/着色 |

> 与 Racket CS / Chez 的逐项对照、ABI decision 与准备清单见
> `design/notes/racket-chez-scheme-prep.md`。

### 6.3 共享层需要的扩展

#### A. driver 的 profile 适配

当前 `driver/analyze-program.rkt` 用 `cond` 只处理 `rt`/`asm`，其他 lang 直接
跳过；`driver/compile-program.rkt` 调 `expand-rt-program`；`compile-image.rkt`
只收集 `checked` 里的 rt 模块。`scheme` 接入前必须把这些改成 profile 适配：

```text
lang/rt/api.rkt      提供 rt-analyze-module / rt-lower-program
lang/scheme/api.rkt  提供 scheme-analyze-module / scheme-lower-program

driver/analyze-program
  language-preludes = merge(rt-language-preludes, scheme-language-preludes)
  profile-adapter(lang) → analyze-module

driver/compile-image
  checked 模块按 profile 分组
  → 各自 lower 成 bir-module
  → 合并成一个 program BIR（模块 path 唯一）
  → 共享 verify/liveness/regalloc/backend
```

原则：**driver 只做分派与合并，不实现语言算法**。

#### B. 共享 BIR 与 profile 降级

不要做“rt BIR + scheme BIR”两套后端。做法是：两个 profile 各自 lower 到**同一套 profile-neutral
BIR**，backend 只认 opcode，不认 profile。

```text
text
  -> frontend/expand-program
  -> lang/rt/binders/parse/flow/lower ──┐
  -> lang/scheme/parse/select/lower ────┼→ 共享 BIR
                                        │   （无 lang/profile 字段）
  -> core/verify → liveness → regalloc → machine-module
  -> backend/emit → native
```

共享 BIR 的扩展只允许两类：

1. **machine/ABI 指令**：`i-call-indirect`、`i-tailcall-indirect`、`i-trap`、`i-safepoint`、
   `i-alloc`（heap ABI）、必要时 `i-segment-*`（分段栈 ABI）。
2. **machine escape**：`i-asm`（已有）。

scheme 的 `closure`/`box`/`capture`/`resume`/`prompt` **不进入共享 BIR**；它们在
`lang/scheme/select` 里展开成上述 ABI 指令 + 普通 load/store/branch/call。这样：

- `core/bir`、`core/machine`、`backend` 都不需要 `scheme` 分支；
- `liveness`/`regalloc` 只处理共享 ABI 指令；
- scheme 的 free list、box 规则、prompt 语义只存在于 `lang/scheme`；
- `rt` 仍只产出原来的 BIR，行为不变。

`i-call-indirect` 是当前最关键的共享 ABI 缺口：当前 `i-call` 的目标是静态 `sym`，
而 scheme 的 `#%app` 目标在 closure 的 `rator` 槽里。不要把它塞进 `i-call`；给它独立
ABI 指令，backend 展开为：

```text
检查 target 是 closure，否则 trap
rdesc = mem[rator+8]
arity check
stack check
frame build
jump rentry
```

backend 仍然不知道“这是 scheme 调用”；它只实现“目标在 slot 的 ABI 调用”。

#### C. frame/layout 的 `ptr` 区

`02/03` 要求三区：`raw` / `ptr` / `value`。当前 `frame-layout` 已有
`ptr-base`/`ptr-n` 字段，但 `layout-add-slot!` 只按 `type-value?` 分到
`value`，其余全进 `raw`；`ptr` 区恒为 0。`scheme` 需要：

- 添加显式槽类参数：`layout-add-slot! #:class raw|ptr|value`；
- `rt` 由 `type` 推导 class（`val`→value，其余→raw）；
- `scheme` 由 `classify` 给出 class；
- `frame-layout-add-raw-slots` 只动 raw 区，不能破坏 ptr 区；
- `layout` 描述符的 `ptr-base`/`ptr-n` 真正参与 GC 扫描；
- prologue 初始化 `value` 区；`ptr` 区要么同样初始化成 `undefined`，
  要么由定值/分类保证 safepoint 前不含垃圾。不得把 0 当合法堆指针。

#### D. safepoint 与 GC 契约

`scheme` 在以下位置需要 safepoint 语义：

1. `#%app` 求值完成、跳转前；
2. 分配点（`i-alloc` / `i-box-new` / `i-closure`）；
3. `i-resume` 恢复点。

实现选择：

- `i-safepoint` 作为 BIR 标记，无 native 字节；liveness 只把它当位置；
- regalloc 保证所有 `value`/`ptr` 活值在 safepoint 处有帧槽 home；
  当前 `register-slot?` 只分配 raw 标量，因此 `value` 天然在帧槽；
- 若将来给 `ptr` 槽分配寄存器，safepoint 前必须 spill；
- `i-spill`/`i-reload` 永远访问帧槽，可作为 safepoint 的落点。

#### E. 调用/返回/聚合 ABI 不变

`scheme` 复用 `04` 的 caller 建帧、`SFP[0]` 返回、hidden sret、尾调用转发。
不同点只在“取目标”：

- `rt`：编译期 label；
- `scheme`：closure → code-desc → entry/layout/arity。

因此 `i-call`（静态）与 `i-call-indirect`（动态）共享同一套建帧/参数复制/
返回序列；不要为 scheme 复制一套调用 ABI。

#### F. 入口/初始化

`bind-rt-entry` 仍是全程序唯一的 rt 启动标记；`scheme` 的初始化入口
（`scheme.init` / 顶层表达式 / 模块初始化顺序）属于 `T3` 待定项。
架构上只要求：

- `driver` 不把“入口一定是 rt”写死在语言 consumer 里；
- 入口解析保持在 `driver`/`layout`，语言 consumer 只提供 code 标签；
- 在 `T3` 定案前，不新增运行期模块加载或动态重定位。

### 6.4 当前实现中已确认的 scheme 缺口

| 位置 | 当前 | 需要 |
|---|---|---|
| `driver/analyze-program.rkt` | `cond` 只认 rt/asm，其他 lang 跳过 | profile 适配表；scheme 分析 |
| `driver/compile-program.rkt` | `expand-rt-program` 只装 rt prelude | 合并 rt + scheme prelude |
| `driver/compile-image.rkt` | 只收集 rt checked modules，`lower-program` 只 lower rt | 多 profile 分组 lower + 合并 BIR |
| `core/bir.rkt` | 只有 rt 指令 | 共享 ABI 指令（`i-call-indirect`/`i-trap`/`i-safepoint`/`i-alloc`）；scheme 语义指令不进共享 BIR |
| `core/verify.rkt` | 未知指令报错 | 共享 ABI 指令校验 |
| `liveness/linearize.rkt` | 只匹配 rt 指令 | 共享 ABI 指令 use/def |
| `backend/emit.rkt` | 只匹配 rt 指令 | 共享 ABI 指令发射；无 profile 分支 |
| `core/frame.rkt` | `ptr` 区未使用；class 从 type 推导 | 显式 class；ptr 区 |
| `lang/rt/typecheck.rkt` | rt 专用规则 | scheme 不接；新增 `lang/scheme/static` |
| `lang/*/lower` | 只有 rt lower | scheme lower（closure/box/continuation/alloc） |
| `runtime/` | rt 运行时库 | scheme init/原语/GC 接口（与 T2/T3 同步） |
| `tests/` | 24 个 rt/backend/program 测试 | scheme 单测 + rt+scheme 混合端到端 |

### 6.5 实施顺序

**阶段 0 · 冻结现状**

- 保持 24/24 测试；
- 把本文 §3.1 的功能域边界作为 review checklist；
- 不再往 `driver/analyze-program` 加语言特判。

**阶段 1 · 共享契约**

1. BIR 增加 scheme 指令（先 struct + verify + use/def，不接 lower）；
2. `liveness`、`backend` 补最小发射/防御；
3. `frame` 增加显式 `class`，启用 `ptr` 区；
4. `i-safepoint` 语义写进 verify/regalloc 注释与测试；
5. `driver` 引入 profile 适配骨架，rt 先走新骨架，保持行为不变。

**阶段 2 · scheme 前半段**

1. `lang/scheme/core-expr.rkt` + `names.rkt`；
2. `declare`/`binders`/`parse`；
3. `static`（只做 01 §9.4 的两件事）；
4. `free-vars` + `classify`；
5. 单模块 scheme 程序能 lower 到 BIR（先不分配/不发射）。

**阶段 3 · 闭包与分配**

1. `i-closure` / `i-box-*` / `i-alloc`；
2. `i-call-indirect` / `i-tailcall-indirect`；
3. `scheme` lower 的 closure/free 变量/box 策略；
4. 共享 verify/liveness/regalloc/backend 打通；
5. QEMU 上最小 scheme 程序（无 GC）。

**阶段 4 · 控制与 GC**

1. `i-capture` / `i-resume` / prompt / trap；
2. safepoint + 可扫描帧 + `ptr` 区；
3. 运行时库 GC 接口；
4. rt+scheme 混合程序；
5. 与 `T2`/`T3` 对齐段分配、GC、初始化。

### 6.6 验收面

| 功能域 | 必测 |
|---|---|
| reader | srcloc、注释、vector/bytes、错误定位 |
| expander | hygiene、macro 环、宏生成 require/provide、prelude 遮蔽 |
| types/typecheck | check-core 投影、addr/b64、ptr pointee、ivar 默认、literal 范围 |
| core | BIR 结构/verify、rt lower 稳定性、scheme 指令 use/def |
| liveness | block use、while 定点、interval 合并、asm events |
| regalloc | 度序确定性、clobber spill、local spill、asm 同图 |
| backend | section/measure/link/encode 顺序、code map、golden 字节 |
| scheme | parse/static/classify、closure、box、indirect call、safepoint、最小 GC 程序 |
| 跨层 | `tests/golden` 全管道、`tests/e2e` QEMU、rt+scheme 混合 |

---

## 7. 最终形态（一页速查）

```text
                     ┌──────────────┐
                     │    common    │  无阶段语义
                     └──────┬───────┘
                            │
        ┌───────────────────┼────────────────────┐
        │                   │                    │
  ┌─────▼─────┐      ┌──────▼──────┐      ┌──────▼──────┐
  │ frontend  │      │   types     │      │   core      │
  │ reader    │      │ type        │      │ BIR         │
  │ expander  │      │ check-core  │      │ machine     │
  │ modules   │      │ label-chain │      │ frame       │
  └─────┬─────┘      │ module-sym  │      │ BIR CFG     │
        │            └──────┬──────┘      │ verify      │
        │                   │             └──────┬──────┘
        │            ┌──────▼──────┐             │
        │            │  typecheck  │             │
        │            │ unify/join  │             │
        │            └─────────────┘             │
        │                                        │
        ├────────────────────────────────────────┤
        │                                        │
  ┌─────▼────────────────────────────────────────▼─────┐
  │ lang/rt        lang/scheme（目标）                  │
  │ parse/check    parse/static/classify                │
  │ flow/lower     free-vars/lower                      │
  └─────┬───────────────────────────────────────────────┘
        │ BIR
  ┌─────▼─────┐    ┌──────────────┐
  │ liveness  │───▶│  regalloc    │
  │ interval  │    │  graph color │
  └───────────┘    └──────┬───────┘
                          │ machine-module
                   ┌──────▼───────┐
                   │   backend    │
                   │ section/emit │
                   └──────┬───────┘
                          │
                   ┌──────▼───────┐
                   │   layout     │
                   │ link/bind    │
                   └──────┬───────┘
                          │
                   ┌──────▼───────┐
                   │ image/map    │
                   └──────────────┘
```

一句话：

> **F1/F2 只处理 syntax；F3/F4 只处理类型；F5 负责把语言 core-expr 变成
> 共享 BIR；F6 只算活跃性；F7 只选颜色；F8 只发射和成像。
> `scheme` 是新的语言消费者，不是新的后端。**
