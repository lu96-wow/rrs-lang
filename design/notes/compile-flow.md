> **现状提示（2026-12）**：默认 backend 已切到 MIR。本文保留的是旧
> `slot-allocation` / `asm-region/allocate` 流程记录；当前流程见
> `design/notes/mir.md` 与 `compiler/mir/`。

# 编译流图（当前工作树）

> 本文只描述**当前实现**，以 `compiler/` 下的代码为准；`design/stable/` 仍是语义与边界规范。
> 实线 = 已在工作树打通；虚线 = `scheme` 设计目标，当前没有 consumer。

---

## 0. 读图约定

- 每个节点尽量标出**入口函数**与**产物类型**；边上是阶段之间传递的纯数据。
- “语言前端”只出现在 `rt` / `asm` / `layout` 三条 consumer 路径；`scheme` 尚未落地。
- 关键硬约束：
  1. `BIR` 是唯一收敛点（R13）；
  2. 分配状态不写回 BIR；
  3. `layout` 是地址唯一真值（E7）；
  4. 后端硬顺序：`collect → measure → layout link → encode`（E8）。

---

## 1. 主干图

### 1.1 一张图看完整编译

```mermaid
flowchart TD
    U["用户源文件<br/>.rt / .asm"] --> RD
    RT["runtime 固定源文件<br/>rt/mem.rt · rt/rt.rt · alloc/alloc.rt · rt/boot.asm"] --> RD

    RD["frontend/reader<br/>read-syntax-file<br/>text → (listof syntax)"] --> EXP
    EXP["frontend/expand-program<br/>expand-rt-program<br/>reader/phase-0/1 + 模块图<br/>→ program-expansion"] --> ANA

    ANA["driver/analyze-program<br/>依赖递归 + 语言消费者<br/>→ program-analysis"] --> IMG
    ANA -->|asm-modules| ASM

    subgraph IMG["driver/compile-image"]
        direction TB
        LAY0["layout module<br/>展开后的 layout form"] --> EL
        ENTRY["layout (entry …)"] --> EI

        LB["layout-bind requests<br/>key → symbol"] --> LOW
        CK["checked rt modules<br/>runtime-order"] --> LOW
        LOW["lang/rt/lower<br/>lower-program<br/>→ bir-module"] --> VER
        VER["core/verify<br/>verify-module"] --> PREP

        PREP["asm-region/prepare<br/>validate-region<br/>i-asm → checked region"] --> ALLOC
        ALLOC["asm-region/allocate<br/>allocate-registers<br/>slot + asm vreg 同图"] --> LOWER

        LOWER["asm-region/lower<br/>lower-asm-regions<br/>→ machine-module"] --> COLL
        ASM["lang/asm<br/>parse-asm-module"] --> BSEC["asm-module->b-section<br/>独立 text section"]
        BSEC --> COLL

        COLL["backend/sections<br/>collect-sections"] --> MEAS
        MEAS["backend/sections<br/>measure-sections<br/>→ sizes"] --> EL
        EL["layout/elaborate<br/>elaborate-layout<br/>→ layout"] --> RESOLVE
        RESOLVE["layout/link<br/>resolve-layout-bindings<br/>→ layout + pinned"] --> EI

        EI["backend/image<br/>emit-image<br/>build-program → encode<br/>→ build + flat image + entry"] --> SM
        SM["backend/source-map<br/>code-offset-map<br/>code-positions<br/>asm-listing"]
    end

    IMG --> OUT["image-result<br/>image · entry · layout · code-map · positions · listing"]
```

### 1.2 表示与产物

| 表示 / 产物 | 产生者 | 消费者 | 跨过后消失 |
|---|---|---|---|
| `text` | 宿主 | `frontend/reader` | 原文 |
| `syntax` | reader / expander | expander / `lang/rt/parse` | — |
| `program-expansion` | `expand-program` | `analyze-program` | 宏展开闭包、模块图局部状态 |
| `rt core-expr` | `lang/rt/parse` | `typecheck` / `optimize` / `flow` / `lower` | **scope 在 parse 后消失** |
| `flow-core` | `lang/rt/flow-core` | `lang/rt/lower` | 语言 AST 形状 |
| `BIR` | `lang/rt/lower` | `verify` / `liveness` / `regalloc` / `backend` | **语言语法在 lower 后消失** |
| `allocated-module` | `allocate-registers` | `lower-asm-regions` | 半分配态 |
| `machine-module` | `lower-asm-regions` | `collect-sections` / `emit` | 未 native 的 asm 形状 |
| `b-section` + `sizes` | `collect/measure-sections` | `elaborate-layout` / `emit-image` | 无地址 |
| `layout` | `elaborate-layout` + `resolve-layout-bindings` | `emit-image` | 无字节 |
| `build` / `flat image` | `emit-image` / `build->flat-image` | 宿主 / QEMU | 无运行期重定位 |
| `code-map` / `positions` / `listing` | `source-map` | 调试 / 诊断 | — |

### 1.3 纯文本主干

```text
runtime 固定源文件 + 用户文件
  └─ read-syntax-file
       └─ syntax
            └─ expand-rt-program / expand-program
                 └─ program-expansion
                      { order, interfaces, expansions, modules, protocol }
                      └─ analyze-program
                           ├─ asm module  → parse-asm-module → asm-module
                           ├─ rt module   → declare → binders → parse → typecheck
                           │                → optimize → flow → core-check
                           └─ layout module（只保留展开结果，等 compile-image）
                                └─ program-analysis
                                     { runtime-order, declarations, bodies,
                                       checked, asm, interfaces }
                                     └─ compile-image
                                          ├─ layout-bind requests
                                          ├─ lower-program      → BIR
                                          ├─ verify-module
                                          ├─ prepare-asm-regions
                                          ├─ allocate-registers → allocated-module
                                          ├─ lower-asm-regions  → machine-module
                                          ├─ collect-sections   → b-section
                                          ├─ measure-sections   → sizes
                                          ├─ elaborate-layout   → layout
                                          ├─ resolve-layout-bindings
                                          └─ emit-image         → image
                                               └─ source-map    → code-map / listing
```

---

## 2. 驱动层：阶段调用图

### 2.1 `compile-program`

```text
compile-program(forms0, params)
  ├─ runtime-source-files                         ; 固定列表，顺序稳定
  │    ├─ runtime/rt/mem.rt
  │    ├─ runtime/rt/rt.rt
  │    ├─ runtime/alloc/alloc.rt
  │    └─ runtime/rt/boot.asm
  ├─ read-syntax-file × runtime 文件
  ├─ forms = runtime-syntax + 用户 syntax
  ├─ expand-rt-program(forms)
  │    └─ expand-program(#:language-preludes {rt: rt-prelude-macros})
  ├─ 检查 program-expansion 中存在 bind-rt-entry
  ├─ analyze-program(pe)                          → program-analysis
  └─ compile-image(pa, params)                    → image-result
```

### 2.2 `analyze-program`

```text
analyze-program(pe)
  ├─ interfaces ← pe.interfaces
  ├─ 从 protocol 里取 bind-rt-entry 的 name → rt-entry-chain
  ├─ for path in pe.order
  │    └─ analyze-one!(path)
  │         ├─ state: unstarted | analyzing | analyzed
  │         ├─ 先递归分析 require 的依赖（value/type/label 边）
  │         │
  │         ├─ lang = asm
  │         │    ├─ 导入 label / procedure label-chain
  │         │    ├─ parse-asm-module
  │         │    └─ 更新 module-interface.label-exports
  │         │
  │         ├─ lang = layout
  │         │    └─ 不在这里编译，只保留展开结果
  │         │
  │         └─ lang = rt
  │              ├─ 收集 imported-values / imported-types
  │              ├─ normalize-rt-forms
  │              ├─ declare-rt-module
  │              ├─ annotate-rt-body
  │              ├─ resolve-rt-provides
  │              ├─ parse-rt-module（带 program-wide hname 表）
  │              ├─ typecheck-module
  │              ├─ optimize-module
  │              ├─ 每个 define-fun：flow-function → core-check!
  │              └─ 记录 declarations / bodies / checked
  │
  ├─ runtime-order = 依赖后序（provider 先于 dependent）
  └─ 全部模块分析完后：check-protocol!
       ├─ layout-bind / override-layout-bind 目标必须是本模块值
       ├─ bind-rt-entry：必须是本模块 define-fun、零参数
       └─ 全程序恰好一个 bind-rt-entry
```

### 2.3 `compile-image` 的固定顺序

```text
compile-image(pa, params)
  1. find-layout-expansion                    ; 恰好一个 layout module
  2. layout-form + layout-entry-of            ; (entry …)
  3. checked = runtime-order 中的 checked rt modules
  4. pick-rt-entry / find-fun-key             ; bind-rt-entry → BIR code key
  5. layout-bind-requests                     ; path/name/key/kind/type/symbol
  6. pinned-names = key → layout symbol       ; 注意：这里只有符号名，还没有地址
  7. lower-program(checked, #:pinned)         ; → bir-module
  8. verify-module(bir0)
  9. prepare-asm-regions(bir0)                ; i-asm → checked region
 10. allocate-registers(bir0, asm-prep)       ; slot + asm vreg 统一分配
 11. lower-asm-regions(allocated, asm-prep)   ; → machine-module
 12. asm-module->b-section × asm modules      ; 独立 asm text section
 13. collect-sections(machine, extra=asm-sections,
                       extra-modules=asm-paths,
                       rt-entry=rt-entry-key)
 14. measure-sections(sections)               ; → (module,kind) → size
 15. elaborate-layout(layout-form, #:sizes, #:module-order)
 16. resolve-layout-bindings(layout0, requests)
 17. emit-image(machine, #:image layout,
                #:extra-sections asm-sections,
                #:entry-chain entry-chain,
                #:rt-entry rt-entry-key)
 18. code-offset-map / code-positions / asm-listing
```

> 关键点：第 6 步的 `pinned` 只是 **key → layout symbol 名**；真正地址在第 16 步由
> layout 链接确定，第 17 步编码时才把符号解析成地址。

---

## 3. 前端局部图

### 3.1 reader

```text
bytes / string / port
  └─ rstate{src,name,pos}
       ├─ skip-space / block-comment
       ├─ read-datum
       │    ├─ list / improper list / vector
       │    ├─ symbol / number / string / char / boolean / bytes
       │    ├─ quote sugar
       │    └─ datum comment
       └─ stx(datum, scopes, srcloc, props)
            └─ (listof syntax)
```

输出：scope 为空、srcloc 精确到字符区间的 syntax。

### 3.2 expand-program：按需展开与模块图

```mermaid
flowchart TD
    M["module forms"] --> REG["collect modules<br/>path → module-form"]
    REG --> SRC["source-order"]
    SRC --> E1["expand-one!(path)<br/>state: unstarted / expanding / expanded"]
    E1 --> PRE["取 language-preludes[lang]<br/>安装 prelude 宏"]
    PRE --> EM["expand-module"]

    subgraph EM["expand-module"]
        direction TB
        P0["phase-0 遍历"]
        P0 --> B1["begin / override / require / provide"]
        P0 --> B2["layout-bind / bind-rt-entry<br/>→ protocol 流"]
        P0 --> B3["#%define-syntaxes<br/>→ phase-1 eval → 宏绑定"]
        P0 --> B4["begin-for-syntax<br/>→ phase-1 eval"]
        P0 --> B5["其他 form<br/>→ expand-generic 递归"]

        B1 --> REQ["require handler"]
        REQ --> MAC["macro spec：先 expand provider<br/>再 install 宏"]
        REQ --> VT["value/type/label spec：只记录"]
        B5 --> OUT["module-expansion<br/>{ syntax-stream, requires, provides,
             protocol, local-macros, imported-macros }"]
        MAC --> OUT
        VT --> OUT
    end

    EM --> RPF["resolve-provide-macros<br/>→ module-interface"]
    RPF --> ORD["记录 expansion / interface / order"]
    ORD --> LP["link-protocol 汇总"]
    LP --> PE["program-expansion<br/>{ order, interfaces, expansions, modules, protocol }"]

    E1 -. "宏依赖环" .-> ERR["macro require cycle"]
```

### 3.3 rt 前端：从 syntax 到 checked rt module

```mermaid
flowchart TD
    S["module-expansion.syntax-stream"] --> N["normalize-rt-forms<br/>整理 lambda-ptr 表面形式"]
    N --> D["declare-rt-module<br/>模块级声明"]
    D --> D1["type-env：struct / layout-struct"]
    D --> D2["预绑定 define-fun 的 key / code label"]
    D --> D3["define-var → var-binding"]
    D --> D4["imports：value / type"]

    D1 --> A["annotate-rt-body<br/>局部 binder / scope / hname"]
    D2 --> A
    D3 --> A
    D4 --> A

    A --> PR["resolve-rt-provides<br/>→ value-exports / type-exports"]
    PR --> P["parse-rt-module<br/>syntax → rt core-expr<br/>type 字段先置 #f"]
    P --> TC["typecheck-module<br/>填满 type / unify / join / ivar 收口<br/>place / aggregate / literal 范围"]
    TC --> OPT["optimize-module<br/>纯原语常量折叠<br/>（包括 cond 的常量 test）"]
    OPT --> FL["每个 define-fun：<br/>flow-function → flow-core"]
    FL --> CFG["core-check!<br/>结构 / 可达 / 定值 / 全路径返回 / tail 形状"]
    CFG --> CH["checked rt module"]
```

说明：

- `declare` 先建立模块级名字与签名；`annotate` 才建立局部绑定。
- `typecheck` 填满每个表达式节点的 `type`；聚合按值、place 规则在这一层检查。
- `optimize` 在 `core-check!` 之前运行，因此常量 `cond` 选中的分支会先变成
  `jump`，死分支随后被 CFG 裁剪。
- `flow` 在当前实现里会跑两次：`analyze` 一次用于检查，`lower-code` 再一次用于
  生成 BIR（`lower-code` 内部会 `core-prune-unreachable`）。

---

## 4. core-expr → flow-core → BIR

### 4.1 flow-core 的形状

```text
flow-code
  ├─ formals
  ├─ ret
  ├─ entry
  ├─ locals : (listof key)        ; 用于定值分析
  └─ blocks : (listof f-block)

f-block
  ├─ id
  ├─ stmts : f-define | f-set | f-eval
  └─ term  : f-jump | f-branch | f-return | f-tailcall

atom : f-var | f-lit | f-void | f-deref | f-addr-of
```

### 4.2 控制结构到基本块

```text
if:
  test
  brz → else
  then-block（必须紧跟当前块，作为 fallthrough）
  jump join
  else-block
  jump join
  join-block

when:
  test
  brz → exit
  body-block
  jump exit
  exit-block

while:
  jump head
  head: test
        brz → exit
  body: …
        jump head
  exit:

return / tailcall:
  f-return / f-tailcall 终止当前路径
```

`core-cfg` 要求：`branch` 的 then 块必须是布局上的下一个块；不可达块在 lower 前裁掉。

### 4.3 `lower-program` 的局部逻辑

```text
lower-program(checked-modules, #:pinned)
  ├─ code-labels : define-fun key → (module-path … name)
  ├─ globals
  │    ├─ layout-bind/pinned key → global-ref 'image symbol
  │    └─ 普通全局       → bir-global(label, type, init)
  ├─ fun-rets : define-fun key → ret type
  └─ lower-code × define-fun
       ├─ sret：聚合返回追加 hidden 参数 (ptr ret)
       ├─ params：layout-add-param!
       ├─ core-prune-unreachable(flow-function d)
       ├─ 标签计数器推到 flow block id 之后
       ├─ lower-flow-code
       └─ bir-code { label, sym, params, ret, layout, entry, blocks }
```

### 4.4 flow / core-expr 到 BIR 的对应

| flow / core-expr | BIR |
|---|---|
| `f-define` 标量 | `i-mov` 到槽；`init` 为空则不产生指令 |
| `f-define` 聚合 | 临时槽 + `i-copy-at` |
| `f-set` 标量 place | `i-mov` / `i-store` |
| `f-set` 聚合 place | 计算地址 + `i-copy-at` |
| `f-eval`（`f-call`） | `i-call dst sym rands ret-id`；聚合返回追加 sret 地址 |
| `f-eval`（`f-prim`） | `i-binop` / `i-cmp` / `i-norm` / `i-load` / `i-store` 等 |
| `f-eval`（`f-field` / `f-index`） | 地址计算 + `i-load`；聚合则 `i-copy-at` |
| `f-eval`（`f-zero`） | `i-zero` |
| `f-eval`（`f-asm`） | `i-asm`；全局 bind 展开成 asm 前 load / 后 store |
| `f-lambda-ptr` | `i-const (entry . chain)` |
| `f-call-ptr` | 目标类型 `(lambda-ptr f)` 已确定 → 直接 `i-call f` |
| `f-jump` | `i-jump` |
| `f-branch` | `i-brz`，then 作为 fallthrough |
| `f-return` | 标量 `i-ret v`；聚合复制到 sret 后 `i-ret` |
| `f-tailcall` | `i-tailcall`；参数先 stage 到高位临时槽；聚合返回转发 sret |

### 4.5 调用 / 返回 / 聚合的 ABI 落点

```text
i-call（BIR 只表达“调用 + 参数槽”）
  └─ backend/emit-call
       ├─ new = sfp + 当前帧大小
       ├─ new[0] = 返回地址 label
       ├─ new[1] = callee layout 指针
       ├─ new[2] = sfp - seg
       ├─ 参数 ← 调用者临时槽（标量复制；聚合按字节复制）
       ├─ sfp = new
       └─ jump callee entry
       返回点 label
       标量返回值从 a0 写回 dst；聚合不经过 a0

i-ret
  └─ 固定四条：ld 返回地址 / ld 父帧偏移 / sfp = seg + p / jr

i-tailcall
  ├─ 目标帧 ≤ 当前帧：就地在 sfp 重建目标帧，覆盖 layout，复制参数，跳转
  └─ 目标帧 > 当前帧：v1 退化为普通调用 + 当前帧返回
```

---

## 5. BIR 验证

```text
verify-module(bir-module)
  ├─ 每个 code 的 params / ret / frame layout 自洽
  ├─ slot 类型与宽度
  ├─ 聚合槽不能当标量值
  ├─ 指针 / 地址兼容
  ├─ i-call / i-tailcall / i-ret 签名匹配
  ├─ i-copy-at / i-zero 的尺寸与类型
  └─ 未知指令一律报错
```

定位：`lower` 之后、`liveness` / `regalloc` / `asm-region` / `backend` 之前。
新增 BIR 指令时，`verify` 是第一个必须更新的消费者。

---

## 6. 活跃性分析与 live interval

```mermaid
flowchart TD
    BIR["BIR code"] --> LIN["liveness/linearize<br/>linearize-code"]
    EV["asm-region/events<br/>asm-start / asm-sub / asm-end"] --> LIN

    LIN --> MF["mfunc<br/>{ blocks, positions }<br/>每个位置一个 SlotIndex"]
    MF --> LV["liveness/cfg<br/>machine-liveness"]
    LV --> ML["mliveness<br/>{ live-in, live-out,
         live-before, live-after }"]
    ML --> LI["live-intervals<br/>slot → ranges"]
    LI --> G["interference-from-intervals<br/>（可选）"]

    LIN --> UD["bir-instr-use-def<br/>bir-term-use-def<br/>asm-clobbers"]
    UD --> LV
```

局部规则：

- **block use 必须是 upward-exposed use**：只算“本块首次 def 之前”的 use。
- `IN[b] = use(b) ∪ (OUT[b] - def(b))`，`OUT[b] = ⋃ IN[succ]`，迭代到定点。
- 逐指令活跃集从 `live-out` 反向计算：
  `before = use ∪ (after - def)`。
- `live-interval` 只合并**布局相邻且 CFG 有边**的块；否则中间块会被错误并入。
- `asm` 在 machine view 中展开成 `asm-start` / `asm-sub` / `asm-end` 事件；
  `liveness` 不依赖 asm 语法。

---

## 7. 统一分配：BIR 槽 + asm vreg

### 7.1 总图

```mermaid
flowchart TD
    BIR["BIR code"] --> CAND["candidate-slots<br/>raw 区、非取地址、非 sret<br/>int / ptr / lambda-ptr / bool"]
    BIR --> ADDR["address-taken-slots"]
    ADDR --> CAND

    CAND --> SN["collect-slot-nodes<br/>slot + interval → alloc-node"]

    BIR --> PREP["prepare-asm-regions<br/>i-asm → checked region"]
    PREP --> EVT["asm-extra-events<br/>use / def / clobber"]
    EVT --> LIN["linearize + liveness"]
    SN --> NODES
    PREP --> AN["asm-nodes<br/>vreg → alloc-node<br/>fixed / forbidden / coalesce / cost"]
    AN --> NODES

    NODES["nodes = slot-nodes + asm-nodes"] --> IG["node-interference"]
    IG --> GC["greedy-color<br/>统一着色"]

    GC --> SPLIT{"asm 节点未着色？"}
    SPLIT -- "是" --> VICT["choose-spill-victim<br/>按 spill cost"]
    VICT --> GC
    SPLIT -- "否" --> HOME["choose-slot-homes<br/>range-states<br/>build-instr-homes"]

    HOME --> LSPILL["insert-local-spills<br/>home ↔ memory 边界"]
    LSPILL --> CSPILL["insert-clobber-spills<br/>call / asm 破坏点"]
    CSPILL --> ASMPLAN["build-asm-plans<br/>asm colors + spill plan"]
    ASMPLAN --> ALLOC["allocated-module<br/>{ allocated-code, slot-allocation, asm-allocation }"]
```

### 7.2 BIR 槽的局部逻辑

```text
candidate-slots
  ├─ 必须是 raw 区
  ├─ 不能是 i-addrof 取过地址的槽
  ├─ 不能是 hidden sret 参数
  └─ 类型只能是 int / ptr / lambda-ptr / bool

slot interval
  └─ collect-slot-nodes
       └─ 每个 interval 一个 alloc-node
            ├─ candidates = slot-registers
            ├─ fixed / coalesce = #f
            ├─ spillable? = #f
            └─ key = "s:off:name:start:end"
```

- 槽节点**不可 spill**：未着色就留在帧槽。
- `choose-slot-homes` 按颜色统计使用长度，选一个 register home。
- `range-states` 把每个节点标成 `home` 或 `memory`。
- `build-instr-homes` 生成“每条 BIR 指令处，每个槽是否在寄存器 home”的表。
- `insert-local-spills` 在 home/memory 状态切换处插入 `i-spill` / `i-reload`；
  跨块边和“同一块既有 memory 前驱又有 home 前驱”的情况都单独处理。
- `insert-clobber-spills` 在 `i-call` / `i-asm` 破坏物理寄存器前 spill、后 reload。

### 7.3 内嵌 asm region 的局部逻辑

```mermaid
flowchart TD
    IASM["BIR 中的 i-asm"] --> R["i-asm->region<br/>vreg hname → symbol<br/>fixed-reg 提升为 region 声明"]
    R --> VAL["validate-region"]
    VAL --> V1["bind：mode / 重复 / temp 无 source / bound 有 source"]
    VAL --> V2["fixed：必须是 GPR、不可 x0/x1/x2、不可重复"]
    VAL --> V3["指令：只允许 straight-line；禁止分支/跳转/ret"]
    VAL --> V4["effects：声明的 effects 覆盖指令 required"]
    VAL --> V5["数据流：读前必须定义；out/inout 必须写；fixed 活到 region 末"]
    V4 --> CR["checked region<br/>{ binds, fixed, effects, instrs, end-live }"]
    V5 --> CR

    CR --> EV["asm-extra-events"]
    EV --> E1["asm-start：in/inout + fixed 在入口定义"]
    EV --> E2["asm-sub：逐条 raw 指令的 reads/writes/clobbers"]
    EV --> E3["asm-end：out/inout/fixed 活到 region 末"]

    CR --> UNI["与 slot 节点同图着色"]
    UNI --> COL["asm-colors + spill plan"]
    COL --> LOW["lower-asm-regions"]
    LOW --> L1["bind*：只保留拿到物理寄存器的 bind"]
    LOW --> L2["slot bind 的边界 i-spill / i-reload"]
    LOW --> L3["materialize-plan：spill load/store + native 指令"]
    LOW --> L4["vreg → preg 重写；i-asm 对象替换后同步 instr-homes"]
    L4 --> MM["machine-module"]
```

补充：

- `asm` 是 region 局部的：asm 块之间不共享 vreg；跨块值走 rt 槽。
- `asm` 指令只认 vreg；物理寄存器只能通过 `fixed-reg` 进入分配。
- `asm` region 内没有独立 CFG；控制流完全来自 BIR。

### 7.4 独立 asm module 的旁路

```text
asm module（例如 runtime/rt/boot.asm）
  └─ analyze-program
       ├─ 导入 label / procedure label-chain（含 rt-entry alias）
       └─ parse-asm-module
            └─ asm-module { blocks, exports }
                 └─ compile-image
                      ├─ asm-module->b-section
                      └─ 作为 extra-sections 直接进入 collect/measure/encode
```

独立 asm module **不经过** BIR / liveness / regalloc；它只是后端的一段 text section。

---

## 8. 后端：section → measure → layout → encode → image

### 8.1 总图

```mermaid
flowchart TD
    MM["machine-module"] --> COL["collect-sections"]
    ASM["extra asm sections"] --> COL
    BOOT["make-boot-data<br/>arena / heap / 段头 / 首帧"] --> COL

    COL --> C1["每个 module：text / rodata / data / bss"]
    COL --> C2["code-desc + layout 描述符 → rodata"]
    COL --> C3["全局：有 init → data；无 init → bss<br/>pinned 全局不进 data/bss"]

    C1 --> SEC["sections + collect-order"]
    C2 --> SEC
    C3 --> SEC

    SEC --> MEA["measure-sections<br/>instruction-size + layout-program"]
    MEA --> SIZES["(module, kind) → size"]

    LAYOUTFORM["展开后的 layout form<br/>region / place / symbol / entry"] --> ELAB["elaborate-layout"]
    SIZES --> ELAB
    ELAB --> L0["layout0<br/>region / section / symbol / placed"]

    REQ["layout-bind requests"] --> RES["resolve-layout-bindings"]
    L0 --> RES
    RES --> L1["layout<br/>+ pinned 地址表"]

    L1 --> ORDER["ordered-sections<br/>E7：layout 与 collected section 双向一致"]
    L1 --> SPEC["make-final-spec<br/>region → segment / place"]
    ORDER --> BUILD["build-program<br/>code + data-items + layout-spec"]
    SPEC --> BUILD

    BUILD --> ENC["riscv-compiler<br/>bind-labels / encode"]
    ENC --> FLAT["build->flat-image<br/>→ flat image"]
    ENC --> ENTRY["link-symbol-address<br/>→ entry"]
    FLAT --> RESULT["image-result"]
    ENTRY --> RESULT

    ENC --> MAP["code-offset-map / code-positions / asm-listing"]
    MAP --> RESULT
```

### 8.2 `emit-bir-code` 的局部逻辑

```text
emit-bir-code(machine-code)
  ├─ prologue
  │    ├─ value 区：全部填 UNDEFINED（M5）
  │    └─ 参数槽：若入口处该槽有 register home，则从帧槽装入
  ├─ 每条 BIR 指令
  │    ├─ i-asm：emit-asm-lines
  │    │    ├─ in/inout bind：slot-load 到 preg
  │    │    ├─ raw native 指令（fixed-reg 本身不发射）
  │    │    └─ out/inout bind：preg store 回 slot
  │    ├─ 其他：emit-bir → native 指令
  │    └─ 每条指令记录 mark：
  │         (code, instr, ordinal, code-relative-offset, src, native-lines)
  ├─ segments->blocks：跳转目标必须切块
  └─ 返回 (native instrs, marks)
```

关键编码规则：

- slot home 永远保存规范化后的 64 位值；窄整数靠 `i-norm` / load-store 宽度。
- 地址常量使用固定宽度（`li` 补 `nop` 到 40B），保证 measure 与 encode 一致。
- `layout` 常量在 emit 时才解析为地址，且尺寸与地址值无关。
- 调用点建帧、参数复制、返回序列见 §4.5。

### 8.3 布局与链接

```text
layout-form
  ├─ region：base / after / size / align / flags
  ├─ symbol：at / region + offset / region + size
  ├─ place：module + kind → region
  └─ entry

elaborate-layout
  1. 先处理 region，只允许引用更早的 region
  2. 注册 region 自动符号：name / name-align / name-end / name-size
  3. pre-place（driver 传入的 boot 等）
  4. 源码声明顺序：symbol / place
  5. 用 sizes 把 section 放进 region
  6. 产出 layout { region-order, regions, sections, symbols, … }

resolve-layout-bindings
  ├─ 符号必须存在且不是自动符号
  ├─ 同一个 layout symbol 不能绑定两个变量
  ├─ v1 不允许 layout-bind procedure
  ├─ 目标 kind 必须是 data / bss / mmio，且可写
  ├─ mmio 目标必须是 raw rt 类型，不能是 val
  ├─ capacity / align 必须覆盖类型
  └─ 产出 layout + pinned { key → (addr, size, align) }
```

`layout` 只产纯数据；不生成运行期 code/data，也不进入 BIR。

### 8.4 boot 数据与 `rt-entry`

```text
runtime/rt/boot.asm（固定 runtime 文件）
  └─ 依赖 program-wide rt-entry alias

analyze-program
  └─ bind-rt-entry name → rt-entry-chain

collect-sections
  └─ make-boot-data
       ├─ 64B 段头
       ├─ first frame：
       │    SFP[0] = (rt underflow)
       │    SFP[1] = rt-entry 的 layout 指针
       │    SFP[2] = 0
       ├─ arena
       └─ heap
```

`bind-rt-entry` 是编译期协议标记，不是运行期代码：它只提供全程序唯一的
`rt-entry` 别名；boot asm module 本身始终在 runtime 文件列表里。

---

## 9. 边界与错误门

### 9.1 阶段门

| 门 | 代码 | 失败例子 |
|---|---|---|
| 模块图 | `expand-program` | 重复 module、未知 require、宏依赖环 |
| 名字/接口 | `declare` / `resolve-rt-provides` | 重复定义、未知导入、provide 不匹配 |
| 类型 | `typecheck-module` | 类型不等、place 错误、literal 越界 |
| 定值/返回 | `core-check!` | 读未定值、非全路径返回、tail 形状错误 |
| BIR | `verify-module` | 槽类型不一致、聚合当标量、调用签名不匹配 |
| asm region | `validate-region` | 非直线指令、物理寄存器裸露、effect 未声明 |
| layout | `elaborate-layout` / `resolve-layout-bindings` | region 越界、place 重复、bind 符号不存在 |
| link | `ordered-sections` / `compile` | layout 与 collected section 不一致 |
| 编码 | `emit-image` / `build->flat-image` | entry 不存在、段无字节 |

### 9.2 四条硬规则

```text
1. rt / scheme 只在 BIR 前分叉；BIR 后只有一份 verify/liveness/regalloc/backend。
2. slot-allocation / asm-allocation 是独立数据，不写回 BIR。
3. section 只有大小；地址由 layout link 决定；layout-spec 只是投影。
4. 层外只 require 目标层的 api.rkt；driver 只固定顺序、传数据、报错。
```

---

## 10. 代码路径速查

| 阶段 | 主入口 | 关键文件 |
|---|---|---|
| 读取 | `read-syntax-file` / `read-syntax-string` | `frontend/reader.rkt` |
| 展开 | `expand-rt-program` → `expand-program` | `frontend/expand-program.rkt`、`frontend/expand.rkt` |
| 模块协议 | `resolve-require-*` / `link-protocol` | `frontend/modules/*` |
| rt 声明 | `declare-rt-module` | `lang/rt/declare.rkt` |
| rt 绑定 | `annotate-rt-body` | `lang/rt/binders.rkt` |
| rt 解析 | `parse-rt-module` | `lang/rt/parse.rkt` |
| rt 类型检查 | `typecheck-module` | `lang/rt/typecheck.rkt` |
| rt 常量折叠 | `optimize-module` | `lang/rt/optimize.rkt` |
| rt CFG | `flow-function` / `core-check!` | `lang/rt/flow-core.rkt`、`lang/rt/flow-cfg.rkt` |
| rt lowering | `lower-program` / `lower-code` | `lang/rt/lower.rkt` |
| BIR | `bir-module` / `bir-code` | `core/bir.rkt` |
| 帧/槽 | `layout-add-*` / `layout-finish!` | `core/frame.rkt` |
| BIR 校验 | `verify-module` | `core/verify.rkt` |
| BIR CFG | `bir-successors` / `bir-check!` | `core/bir-cfg.rkt` |
| machine view | `linearize-code` | `liveness/linearize.rkt` |
| 活跃性 | `machine-liveness` / `live-intervals` | `liveness/cfg.rkt` |
| 分配节点 | `collect-slot-nodes` / `node-interference` | `regalloc/node.rkt`、`regalloc/slot.rkt` |
| 着色 | `greedy-color` | `regalloc/color.rkt` |
| asm 校验 | `prepare-asm-regions` / `validate-region` | `asm-region/prepare.rkt`、`validate.rkt` |
| asm 事件 | `asm-extra-events` | `asm-region/events.rkt` |
| 统一分配 | `allocate-registers` | `asm-region/allocate.rkt` |
| asm native 化 | `lower-asm-regions` | `asm-region/lower.rkt` |
| section | `collect-sections` / `measure-sections` | `backend/sections.rkt` |
| 发射 | `emit-bir-code` / `emit-image` | `backend/emit.rkt`、`backend/image.rkt` |
| 布局 | `elaborate-layout` / `resolve-layout-bindings` | `layout/elaborate.rkt`、`layout/link.rkt` |
| 来源映射 | `code-offset-map` / `asm-listing` | `backend/source-map.rkt` |
| 驱动 | `compile-program` / `analyze-program` / `compile-image` | `driver/*.rkt` |
| runtime 文件列表 | `runtime-source-files` | `driver/runtime-files.rkt` |

---

## 11. 当前未落地分支

```text
scheme source
  → 共享 reader
  → 共享 expander（scheme prelude 作为数据）
  → lang/scheme/binders
  → lang/scheme/parse
  → lang/scheme/static
  → lang/scheme/free-vars
  → lang/scheme/classify
  → lang/scheme/lower
  → 共享 BIR → verify → liveness → regalloc → backend
```

当前工作树没有 `lang/scheme/` consumer；`scheme` 不改变 BIR 之后的任何阶段。
