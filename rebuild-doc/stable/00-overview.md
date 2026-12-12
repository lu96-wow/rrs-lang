# 00 · 总览：架构、profile 与共用 ABI

> 入口文档：先读本文建立主干，再按 `01`–`14` 查细节。
> 本文描述**当前实现架构**与稳定设计；规范仍以各专文和 `README §5` 的不变量为准。
> 本次重建的对比与检查记录在 `notes/rebuild-review.md`。

---

## 1. 架构主干

### 1.1 五种表示

整个编译器只有五种表示；每跨过一条边界，前一种表示不再出现在后续 API 里。

| 表示 | 产生者 | 消费者 | 边界 |
|---|---|---|---|
| text | — | `frontend/reader` | 读入后不再直接读文本 |
| syntax | reader / expander | expander / `lang/rt/parse` | **scope 在 parse 后消失** |
| core-expr | `lang/rt/parse` | typecheck / optimize / flow | **语法在 lower 后消失** |
| BIR | `lang/rt/lower` | verify / liveness / regalloc / backend | 分配状态独立于 BIR |
| native | `backend/emit` | `riscv-compiler` link/encode | 地址在 layout link 后确定 |
| image | `backend/image` | 宿主 / QEMU | 无运行期重定位 |

配套的纯数据：`program-expansion`（frontend）、`layout`（layout 层）、`slot-allocation` /
`machine-module`（分配后）。层间只传纯数据或可序列化记录，不传闭包/AST/分配中间态。

### 1.2 主流程

```text
compile-program
  runtime 固定源文件 + 用户文件
    │
    ▼
frontend/expand-program
  reader → phase-0/1 expander → 模块图
  → program-expansion { order, interfaces, expansions, link-protocol }
    │
    ▼
driver/analyze-program
  asm module → lang/asm/parse
  rt  module → declare → binders → parse → typecheck → optimize
             → flow-core → flow-cfg（结构/定值/全路径返回/tail）
  → program-analysis { runtime-order, checked rt modules, asm modules }
    │
    ▼
driver/compile-image
  layout module + entry + bind-rt-entry + layout-bind requests
    → lang/rt/lower（BIR）
    → core/verify
    → asm-region/prepare → asm-region/allocate → asm-region/lower
    → backend/sections（collect + measure）
    → layout/elaborate → layout/link
    → backend/image（build → flat image）
    → backend/source-map（code-map / positions / asm listing）
```

| 阶段 | 主要代码 | 输入 → 输出 |
|---|---|---|
| 入口 | `driver/compile-program` | 文件列表 → `program-compilation` |
| 展开 | `frontend/expand-program` | module forms → `program-expansion` |
| 分析 | `driver/analyze-program` | expansion → `program-analysis` |
| rt 前端 | `lang/rt/{declare,binders,parse,typecheck,optimize,flow-*}` | syntax-stream → checked rt module |
| lower | `lang/rt/lower` | checked rt module + pinned → `bir-module` |
| 验证 | `core/verify` | BIR → 校验后的 BIR |
| asm 准备 | `asm-region/prepare` + `validate` | BIR 中的 `i-asm` → checked region |
| 分配 | `asm-region/allocate` + `liveness` + `regalloc` | BIR + asm → `allocated-module` |
| asm lower | `asm-region/lower` + `spill-plan` | allocated → `machine-module` |
| 成段/度量 | `backend/sections` + `backend/emit` | machine-module → `b-section` + sizes |
| 布局 | `layout/elaborate` + `layout/link` | layout-form + sizes → `layout` + pinned |
| 编码/产物 | `backend/image` + `riscv-compiler` | build → 段字节 / flat image |
| 来源映射 | `backend/source-map` | build + sections → code-map / listing |

### 1.3 边界与局部架构

| 边界 | 拥有 | 输入 → 输出 | 不知道 |
|---|---|---|---|
| `common` | syntax/scope/hname/key/source/module-form、hash、图容器、寄存器分区 | 纯数据 → 纯数据 | 类型、IR、宏、分配、后端 |
| `frontend` | reader、phase-0/1 展开、模块 interface/require/provide/protocol | 文本 → `program-expansion` | 语言 core form、类型、BIR |
| `types` | 前端 `type`、`check-core`、`label-chain`、`module-symbol`、IntVar | 类型表示/投影/相等 | 检查算法、IR、分配 |
| `typecheck` | unify/join/ivar 收口/literal 范围 | check core + ivar → 收口 | 语言 AST、BIR |
| `core` | BIR、machine IR、frame/slot、BIR CFG、verify | flow-core → BIR → 校验 | reader/宏/类型检查规则/着色 |
| `liveness` | machine view、use/def/clobber、CFG liveness、live interval | BIR/region → live 集/interval | 颜色、spill、发射 |
| `regalloc` | `alloc-node`、干涉图、贪心着色、slot home、local/clobber spill | 节点 + 候选 + 分区 → `slot-allocation` | asm 语法、section、编码 |
| `backend` | effects、section/measure、emit、image、source-map | `machine-module` + layout → 字节/镜像 | 前端、宏、类型检查、着色算法 |
| `asm-region` | region 模型、校验、machine events、统一分配编排、spill plan、native 化 | BIR + `i-asm` → `machine-module` | region 内 CFG、地址布局 |
| `lang/rt` | declare/binders/parse/typecheck/optimize/flow/lower | syntax-stream → BIR | liveness/regalloc/backend |
| `lang/asm` | asm module 数据与 parse | 展开后的 asm form → `asm-module` | rt 类型系统、分配 |
| `layout` | region/section/symbol、mexpr、link、layout datum | layout-form + sizes → `layout` | 运行期 code/data、BIR |
| `driver` | 阶段顺序、runtime 文件列表、错误与产物组合 | 文件 → image/analysis | 各层算法 |

四条硬规则：

1. **BIR 是唯一收敛点**（**R13**）：`rt` 与未来 `scheme` 只在 BIR 之前分叉；BIR 之后不按 profile 复制后端（**E1**）。
2. **分配状态不写回 BIR**：BIR 只描述代码形状；`slot-allocation` / `asm-allocation` 是独立数据，backend 只消费 `machine-module`。
3. **layout 是地址唯一真值**（**E7**）：section 只有大小；地址由 layout link 决定，`layout-spec` 只是投影。
4. **每层一个门面**：层外只 require `api.rkt`；`frontend` 不 import 任何语言，语言 prelude 是数据。

### 1.4 固定顺序

```text
expand → analyze（rt 前端 + flow 检查）
       → lower → verify
       → asm prepare → unified allocate → asm lower
       → collect → measure → layout link → encode
       → image + source map
```

其中 **measure → link → encode** 是后端的硬顺序（**E8**）：尺寸在 link 前冻结，编码在 link 后。
`flow` 目前在 `analyze` 做一次检查、`lower` 再做一次以生成 BIR；这是实现现状，不改变阶段契约。

---

## 2. 两个运行期 profile

编译器有四个 module profile：`rt`、`scheme`、`asm`、`layout`。其中只有 `rt` 与 `scheme`
产生运行期代码；`asm` 是扁平 `text` profile，`layout` 是编译期 profile（`11`、`12 §2.3`）。

| 维度 | `rt` | `scheme` |
|---|---|---|
| 定位 | **强类型底层语言**，用于写 Scheme 运行时本身：分配器、GC、段/栈管理、syscall stub、精确控制寄存器的 `asm` 块 | 完整语言：闭包、box、有界延续与 prompt、fixnum、GC |
| 类型 | 静态强类型 `τ`；`typecheck` 填满每个节点；无动态分派、无 `any` | 动态类型；每个值都是 tagged word；静态 pass 只做折叠与槽分类 |
| 值 | `val` 是 tagged word，但编译器不解释其 GC 语义；标量/`addr`/`(ptr τ)` 是 raw | 所有值都是 tagged word；`value`/`ptr`/`raw` 三分类（`02`） |
| 高阶 | 无语言级闭包、无捕获；`lambda` 只能作 `define-fun` 的 RHS；`lambda-ptr` 是带目标类型的 raw 8B 代码地址 | 闭包、自由变量、`case-lambda`、`apply`（后两者在 `T1`） |
| 控制 | `if`/`when`/`while`/`return`；`never` 表示不返回；**无** `trap` 特殊形式 | `if`/`let`/`lambda` 等；`capture`/`resume`/prompt/`trap` 是一等控制 |
| GC | **编译器不参与**：不生成 `alloc`、safepoint、root map，也不扫描帧；GC 由运行时库自己用 `rt` 实现 | 编译器在 `#%app`、分配点、`resume` 插入 safepoint，并按 `layout` 描述符生成可扫描帧（`03 §2`、`05`） |
| 数值 | 按 RV64 机器语义，不插入除零/溢出检查（**R16**） | 只有 fixnum；溢出与除零一律 `trap`（**R16**） |
| `asm` | 有表达式级 vasm 与独立 `asm` module | 不直接写 `asm`；机器操作经原语/运行时库落地 |
| 模块 | `provide`/`require`/`layout-bind`/`bind-rt-entry` | `provide`/`require`；跨 profile `require` 在 v1 只允许同 profile（**MO9**） |
| 当前实现 | parse → typecheck → flow → BIR → RA → backend 已打通 | parse/static 历史实现未迁入当前工作树；**槽分类与 lower 仍是设计目标** |

**关键定位**：`rt` **不是** `scheme` 的简化前端，而是 `scheme` 运行时赖以存在的那层强类型
底座。两者共享内存模型与调用 ABI，但不共享 core-expr，也不共享语言级能力（闭包、延续、
GC 协议）。用 `scheme` 写策略/服务，用 `rt` 写运行时；两者的边界是原语与运行时库。

---

## 3. 共用 ABI

"`rt` 与 `scheme` 共用 ABI"的准确含义：**同一套帧、同一套返回、同一套建帧协议**；
差别只在调用点如何得到目标，以及是否存在 GC/延续协议。

### 3.1 固定寄存器

| 寄存器 | 名 | 含义 |
|---|---|---|
| `s11` | `sfp` | 当前帧基址（绝对地址） |
| `s10` | `ap` | GC 分配指针 |
| `s9` | `lim` | 分配上限 |
| `s8` | `slim` | 段上限 |
| `s7` | `seg` | 当前段基址 |

其余 `t0`–`t6`、`a0`–`a7`、`s0`–`s6` 全部是 scratch，**没有 callee-saved 的 scratch**；
机器栈 `sp` 与 `ra` 在 v1 不使用，只预留给将来的 FFI/中断（**C1**、**C2**）。
这五个寄存器由 `rt` 与 `scheme` 共同维护（**R1**）。

### 3.2 帧与描述符

帧头三字固定（**M6**）：

```
SFP[0]  返回地址（raw code）
SFP[1]  layout 指针（raw, rodata）
SFP[2]  父帧段内偏移（0 = 段内最老帧）
```

`layout` 是帧级、静态、与指令点无关的描述符：`size`、`ptr/raw/val` 区、`n-param`、
`param-slot[]`、`flags`（**M3**）。`code-desc` 是函数级描述符：`entry`、`frame-size`、
`layout-ptr`、`n-param`、`flags`、`name`（`04 §2.2`）。

**R12**：`scheme` 的 `code` 与 `rt` 的 `code` 同构 —— 同一 `code-desc` 布局、同一 `layout`、
同一帧约定。这是"同一地址空间、同一套 ABI"的落地形式。

### 3.3 调用与返回

两者都用 **caller 建帧、栈上传参、`SFP[0]` 返回、跳转代替 `call`/`ret`**（`04 §3`–§5）：

```
1. 实参求值到调用者自己的 temp 槽
2. 取目标与目标帧大小
3. arity 检查（scheme 动态调用；rt 无此步）
4. 栈检查：sfp + mysize + rsize <= slim
5. new = sfp + mysize
   new[0] = 返回地址，new[1] = rlay，new[2] = sfp - seg
   参数槽 ← 从 temp 槽按 param-slot 复制
6. sfp = new; jmp rentry
```

返回固定为四条指令：读 `SFP[0]`、读 `SFP[2]`、`sfp = seg + p`、`jr`；调用者不做任何恢复
（**C4**）。尾调用在 `sfp` 就地处重建目标帧（`04 §5`）。溢出/下溢走段头与 underflow
记录，跨段仍用同一返回协议（`04 §6`）。

### 3.4 两种调用点

| 调用点 | 目标如何得到 | 是否读 `code-desc` | 是否 arity 检查 |
|---|---|---|---|
| `scheme` 动态调用 | `rator` 是 closure；`rdesc = mem[rator+8]`，再取 `rentry/rlay/rsize/rn` | 是 | 是（`N == rn`） |
| `rt` `define-fun` 直接调用 | 编译期已知目标 label | 否 | 否 |
| `rt` `lambda-ptr` 调用 | 类型 `(lambda-ptr f)` 在编译期确定 `f` | 否 | 否 |

`rt` 的直接调用跳过第 2–3 步，但**建帧、参数槽、返回序列、聚合 sret 规则完全相同**
（`04 §3`）。这不是两套 ABI，只是同一 ABI 的两种"取目标"方式。

`scheme` 的 closure 是 `{header, desc-ptr, free...}`（`05 §1.4`）；`rt` 没有语言级闭包，
但函数是 `code` 块，运行时库可以通过 `code-desc` 把它们包装成 `scheme` 可见的 closure。
`lambda-ptr` 只携带代码入口地址，**不携带环境指针**，因此不能当作 closure 使用
（`rejected`）。

### 3.5 聚合

`struct` / `array` 是**值聚合**（**R18**、**R19**）：

- 实参 materialize 到调用者临时聚合槽，再按字节复制到被调参数槽；被调拿到独立副本
  （**C13**）。
- 返回聚合使用 **hidden sret 指针**：追加在源级 formals 之后，由调用者提供返回槽；
  被调把结果复制过去，不经过 `a0`（**C9**、**C13**）。
- 尾调用转发当前函数的 sret 指针，参数副本先 stage 再写入目标参数槽（**C14**）。
- 聚合槽不参与寄存器分配；整体复制/清零走 `i-copy-at` / `i-zero`。

直接调用与 `lambda-ptr` 调用都使用同一约定；目标签名中的返回类型决定是否插入 hidden
参数（`07 §4`、`08 §5`）。

### 3.6 GC 接缝

`layout` 是帧级静态描述符，没有 per-safepoint 栈映射（**M3**）。这带来一个刻意的结果：
**`rt` 帧也能被运行时库自己实现的 GC 按与 `scheme` 帧相同的规则扫描**（**R8**）：
`val` 槽按 tag 检查，`ptr` 区（若有）无条件扫描，`raw` 区跳过（`03 §1.3`）。`rt` 编译器本身**不**读取 `SFP[1]`
去扫描任何东西，也不生成 safepoint（**R14**、**R17**）。

因此两边的分工是：

- `scheme` 编译器：生成分配、safepoint、可扫描帧；
- `rt` 编译器：只生成帧与机器码，不生成 GC 协议；
- 运行时库（用 `rt` 写）：实现分配器与 GC，消费两者的 `layout`。

---

## 4. 设计原因

### 4.1 为什么只有一套 ABI

如果 `rt` 采用标准 RISC-V ABI，而 `scheme` 用自己的帧/调用约定，那么每次跨界调用都要：

- 把参数 marshal 到 `a0`–`a7`、管理溢出区；
- 为每个原语生成 stub；
- 处理高阶控制时丢弃/切换机器栈，`trap` 还要截断机器栈。

统一 ABI 之后，`scheme → rt` 与 `scheme → scheme` 是同一条调用序列（`06 §2.1`）：
**零 marshaling、零 stub**。原语就是 `code` 块 + `closure`，不存在 stub 层（**R5**）；
`scheme` 的 `trap` 只截断分段栈，不重置 `sp`（**C11**）。代价只有一个：`rt` 必须由本项目自己的
后端编译，不能直接复用 C 编译器（`rejected`）。

这也解释了为什么否决了"`scheme` 指针不给 `rt`、`rt` 指针可给 `scheme`"的方向不对称
规则：那条规则的前提是"`rt` 无法登记 GC 根"；统一 ABI 后 `rt` 帧由 `layout` 描述符
描述，前提消失。现在改为"静态类型决定槽类别"（**R3**、`rejected`）。

### 4.2 为什么共用分段栈

`scheme` 的延续要冻结/复制整个剩余控制栈；C 风格机器栈"每个函数自管 `sp`"与整段冻结/
复制不兼容（`rejected`）。因此两个 profile 都把帧放在堆分配的分段栈上，`sp` 只预留给
FFI/中断（**C1**）。帧间引用一律段内偏移（**C6**），延续恢复才能纯字节拷贝、零重定位
（**C10**）；返回的 `sfp = seg + SFP[2]` 让同段与跨段共用一个协议。

### 4.3 为什么 caller 建帧、栈上传参

- 调用者同时掌握自己的帧大小与被调帧大小（`scheme` 动态调用从 `code-desc` 读，`rt` 直接调用
  是编译期常量），可以在**跳转前**完成栈检查与建帧；被调不需要保存/恢复寄存器的
  prologue（`value` 区初始化除外），也不需要保存/恢复任何 scratch 寄存器（**C2**、**C3**）。
- 实参只经被调帧的参数槽传递，因此**没有参数个数上限**（**C8**），也不需要参数寄存器
  与溢出区。
- 实参在帧里，capture/resume 复制帧时就自然带走了它们；若实参在寄存器里，延续还必须
  额外保存寄存器活值。
- 返回地址写在 `SFP[0]`，返回只依赖帧链；`ra` 不参与，因此 `rt`/`scheme` 的返回协议
  与标准 C ABI 解耦。

### 4.4 为什么聚合走栈槽 + hidden sret

聚合不做寄存器分类（不像 RISC-V psABI 的 eightbyte/寄存器对规则），而是统一按值放在
raw 存储里复制。好处是：

- 布局由 `struct`/`array` 的 `size`/`align` 直接决定，不需要 ABI 分类器；
- 聚合槽不参与 RA，寄存器分配只需处理标量；
- 直接调用、`lambda-ptr` 调用、尾调用共用同一套复制规则。

代价是聚合传参/返回有复制成本；这是值语义（**R18**）的直接结果，不是实现缺陷。

### 4.5 为什么 `rt` 没有语言级 trap / GC / safepoint

`rt` 的职责是**实现**运行时，而不是**使用**运行时。如果编译器替 `rt` 插入 `trap`、
分配或 safepoint，就会出现"运行时库的分配器自己需要分配"的循环依赖，也会把 `scheme`
的 GC 协议反向渗进 `rt` lower（**R14**、**R17**）。因此：

- `rt` 没有 `trap` 特殊形式；需要时调用运行时库函数或写 `asm`；
- `rt` 不生成 `alloc`；分配器是运行时库的 `asm`/`rt` 代码；
- `rt` 的 `/`/`rem` 不做运行时检查（**R16**），策略交给使用者。

`scheme` 侧相反：`trap`、safepoint、GC root map 是语言语义的一部分。两者在 BIR 处分叉
出不同的指令集合（`08 §5`），但共享 BIR 结构、RA 与后端（**R13**、**E1**）。

### 4.6 为什么 `lambda-ptr` 在编译期确定目标

`rt` 没有一等函数与动态分派，`lambda-ptr` 的值虽然可以传递/存储，但它的**类型**携带
目标函数身份。调用点因此可以直接发普通 `call`/`tailcall`，不读 `code-desc`、不做 arity
检查，也不需要为多 arity 扩展 `code-desc` / frame ABI（`rejected` 的 `case-lambda` 条）。
需要运行时 dispatch 时，用 `scheme` closure 或 raw `addr`/`asm`，而不是把 `lambda-ptr`
做成通用函数指针。

### 4.7 与 RISC-V psABI 的关系

项目**不复用**标准 RISC-V 调用约定作为语言 ABI：`sp`/`ra` 不参与帧，帧指针是 `s11`
（`sfp`），返回地址在 `SFP[0]`。这是分段栈与延续语义的直接要求。`sp` 仍保持有效并
预留，将来 FFI/中断可以走标准 ABI 的 C 调用边界（`T2` O17、**C1**）；这属于新增
通道，不会改变 `rt`/`scheme` 之间的现有 ABI。

---

## 5. 收敛点与边界

```
scheme:  text → expand → parse → static ─┐
                                          ├→ 槽分类 → lower → BIR → RA → backend → image
rt:      text → expand → parse → typecheck┘
```

- **R13**：BIR 是两个 profile 的唯一共同目标；两者都不能绕过 BIR 直接发机器码。
- **E1**：两个 profile 共用同一条 BIR→native 与 code 发射路径，不按 profile 分叉；
  差异只在上游的类型系统与可用形式。
- `scheme` 独有的 BIR 指令（`alloc`、`box-*`、`closure`、`capture`/`resume`/prompt、
  `trap`）**不得**由 `rt` lower 生成；`rt` 亦不生成语言级 safepoint（`08 §5.1`）。
- 跨 profile 的源码级 `require` 在 v1 不允许（**MO9**）；`scheme → rt` 的调用经原语/
  运行时库包装，落成普通调用（`06 §2`），不产生 marshaling 或 stub。
- 完整的不变量见 `README §5`：**R1**、**R5**、**R8**、**R12**–**R17**、**C1**–**C14**、
  **M2**–**M7**、**MO9**。

---

## 6. 实现状态

- `rt`：已打通 parse → typecheck → flow → core CFG → BIR → RA → backend → flat image，
  并在 QEMU 上运行单模块/多模块样例。
- `scheme`：前端（reader/expander）与历史 parse/static 存在，但当前工作树未迁移
  `scheme` consumer；槽分类、lower、GC 与延续路径仍按 `02`/`04`/`05`/`08` 的设计目标
  保留，不计入当前 `rt` 实现状态。
- `asm` / `layout`：编译期 profile，见 `11`/`12`。

实现未完成不改变本文的规范地位：`scheme` 路径仍是设计的一部分，只是尚未落地。
