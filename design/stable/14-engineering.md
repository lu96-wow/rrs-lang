# 14 · 工程结构

> `01`–`13` 定义语言、内存模型与管道。本文定义**这些层在代码里怎么摆**：目录边界、层间契约、依赖方向、测试组织、迁移顺序。
> 它是工程约束，不是语言语义；改动它不需要改 `01`–`13`，但必须保持本文的硬边界。

---

## 1. 原则

**P1 · 目录边界 = 表示消失的边界。**
`01`/`08` 定了两条硬边界（scope 在 parse 后消失、语法在 lower 后消失）。再加上镜像与机器码，整个系统有 5 种表示，每种一个目录组：

```
text ──reader──> syntax ──expand──> syntax ──parse──> core-expr ──lower──> BIR ──select──> native ──encode──> image
        frontend/          frontend/       lang/rt         core/          backend/        backend/
```

跨过一条边界后，前一种表示**不得**再出现在后续层的 API 里。任何"回头查 syntax / 回头展开宏"的需求都是设计错误。

**P2 · profile 只在分叉处分目录。**
`scheme` 与 `rt` 只在"类型系统 + 可用形式"处分叉（`08 §6.1`），收敛点是 BIR（**R13**）。
因此 `lang/scheme/` 与 `lang/rt/` 是两个消费者目录，BIR 之后只有一份代码。

**P3 · 每层一个门面，层外只认 `api.rkt`。**
与 `riscv-compiler` 同构：层内可以随便拆文件，层外只 `require` 该层的 `api.rkt`。这让"重构层内"与"改层间"分开。

**P4 · 依赖单向。**
边界与允许依赖以 `changes/0028` 为准：

| 边界 | 允许依赖 |
|---|---|
| `common` | 无 |
| `frontend` | `common`；`types/api` 仅用于 module-symbol/macro 值 |
| `types` | `common` |
| `typecheck` | `common`、`types` |
| `core` | `common`、`types` |
| `liveness` | `common`、`core` |
| `regalloc` | `common`、`types`、`core`、`liveness` |
| `backend` | `common`、`types`、`core`、`layout` |
| `asm-region` | `common`、`types`、`core`、`liveness`、`regalloc` |
| `lang/rt` | `common`、`frontend`、`types`、`typecheck`、`core` |
| `lang/asm` | `common`、`frontend`、`types` |
| `layout` | `common`、`types` |
| `driver` | 所有边界与消费者层 |


`frontend` 不依赖任何语言；`backend` 不依赖 frontend/lang/typecheck/liveness/regalloc；
`common` 不依赖其他边界。跨边界只 require 目标边界的 `api.rkt`，反向禁止。
`asm-region` 位于 `regalloc` 与 `backend` 之间；`vasm/` 不再是独立边界。

**P5 · 中间产物是规范数据。**
BIR、`layout`、`layout-spec` 都要有纯数据形式（`11 §4.4`、`12 §3.3` 已要求）。层间只传纯数据或"记录 + 序列化函数"，不传闭包/AST/编译器内部对象。这样 golden 测试、`--dump` 与跨进程分段编译都成立。

**P6 · 横切关注点不是目录。**
README §3 的"内存轴 / 控制轴"是透镜，不是目录。`M*`/`C*`/`R*`/`E*` 不变量落在各阶段的 pass 与测试里（见 §6），不设 `memory/`、`control/` 目录；也不按 profile 复制后端（`E1`）。

---

## 2. 目标树

| 目录 | 归属文档 | 内容 |
|---|---|---|
| `compiler/common/` | `02`/`12` | syntax、scope、key、source、module-form、hash、图容器、寄存器分区 |
| `compiler/frontend/` | `01`/`12` | reader、phase-0/1 展开、模块 interface/require/provide/protocol、expand-program |
| `compiler/types/` | `07 §2`、`12 §3` | 前端 `type`、`check-core`、label-chain、module-symbol、IntVar |
| `compiler/typecheck/` | `08 §3`、`0022` | unify/join/ivar/literal 引擎 |
| `compiler/core/` | `08 §5` | BIR、frame/slot、BIR CFG、verify |
| `compiler/liveness/` | `08 §5`、`0023` | machine view、CFG liveness、live interval、region liveness |
| `compiler/regalloc/` | `08 §5`、`0027`/`0029` | 图着色、slot home、local/clobber spill、region 分配 |
| `compiler/backend/` | `13` | effects、section/measure、emit、image、source-map |
| `compiler/lang/rt/` | `07`/`08` | declare/binders/parse/typecheck/optimize/flow/lower |
| `compiler/lang/asm/` | `07` | asm module consumer |
| `compiler/layout/` | `11` | region/section/symbol、mexpr、link、layout datum |
| `compiler/asm-region/` | `0021`/`0026` | asm region 校验、分配编排、lower（原 vasm） |
| `compiler/driver/` | `08 §1`、`12 §7` | 组合根：analyze/compile-image/compile-program/CLI |
| `compiler/tests/` | — | 单元 + 集成 + QEMU e2e（runner：`compiler/tests/run.rkt`） |
| `runtime/` | `06`/`07`、`T2`/`T3` | 用 `rt` 写的运行时库（`rt`/`rt.mem`/`alloc`；init/GC/syscall 待建） |
| `lib/` | `01 §7` | boot-0 / boot-1 / scheme prelude（待建） |
| `tests/` | — | 跨层 conformance / golden / e2e（待建） |
| `examples/` | — | 可运行样例（`examples/rt`） |
| `design/` | — | 文档 |
| `refs/` | — | 本机资料，不入库 |

依赖外的第三方：`riscv-compiler`（含 `riscv-asm`、`riscv-help`、`tools/instruction-effects`）只被 `compiler/backend/` 直接依赖，其他层不得 require。

---

## 3. 层间契约

| 边界 API | 输入 | 输出 | 硬边界 |
|---|---|---|---|
| `common/api` | 无阶段纯数据 | syntax/scope/key/source/graph/registers | 不依赖其他边界 |
| `frontend/api` | 文本/路径/forms + language-preludes | `program-expansion` / `module-interface` | 语法树可 `stx->datum`；不 import 语言 |
| `types/api` | 前端 type | type/check-core/module-symbol | 不做 unify/join |
| `typecheck/api` | type/check-core + ivar | unify/join/ivar 收口 | 不含语言 AST |
| `core/api` | flow-core | BIR / frame / CFG / verify | **语法消失**（R13） |
| `liveness/api` | BIR / region | live 集 / interval / 干涉关系 | 不选颜色、不 spill |
| `regalloc/api` | interval/range + candidates + 分区 | `regs + instr-homes` / `ar-allocation` | 不计算 liveness |
| `backend/api` | BIR（regs+homes）+ layout + asm | 段字节 / 镜像 / source map | 只读注解；无重定位 |
| `layout/api` | layout-form + sizes | `layout` / bind | 纯数据（L12） |
| `asm-region/api` | BIR `i-asm` | 已 native 的 BIR（instr-homes 已同步） | 不做 region 内 CFG；spill 走统一 frame home |

时间顺序（`13 §7`）：**度量 -> link -> bind-labels -> encode**。`driver/` 固定这个顺序。

## 4. 命名与文件约定

- 每个目录：`api.rkt`（唯一门面）+ `README.md`（该层职责、文档引用、当前状态）+ 若干实现文件 + `tests/`（可选，就近）。
- 阶段函数一律 `xxx->yyy` 命名：`parse-module`、`typecheck-module`、`lower-module`、`select-module`、`emit-image`。
- 纯数据转换：`->datum` / `datum->` / `=?`，与 `12 §3.3`、`11 §4.4` 同名。
- 不变量编号出现在**错误信息、注释、测试文件头**：`;; M7: ...`、`;; E5: ...`。这让 `grep M7` 能找到全部落点。
- 文档引用写作 `design/stable/08-pipeline.md §4` 的短形式 `08 §4`（与现有文档一致）。

---

## 5. 测试组织

当前测试集中在 `compiler/tests/`，由 `manifest.rkt` 按层分类：

| 分类 | 内容 |
|---|---|
| `syntax` | generic-expand / expand-program |
| `rt` | rt-declare / rt-scope / rt-parse / rt-typecheck |
| `ir` | analyze-program / rt-forms / rt-cond / rt-lower |
| `backend` | rt-vasm / liveness / regalloc / local-spill / machine / srcloc / rt-asm-ext / image / asm-region |
| `program` | 端到端编译 + runtime 自动链接 |

统一入口：

```sh
racket compiler/tests/run.rkt -j 4
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c ir,backend -j 4
```

跨层 `tests/conformance`、`tests/golden`、`tests/e2e` 待建；当前不新增 `arch-test.rkt`
（依赖白名单在搬迁期维护成本高于收益，靠 api-only 约定与评审维持）。

## 6. 迁移顺序

已按 `changes/0028 §11` 的阶段 1–5 完成：

1. 纯数据拆分：`common` 只留底座；types/core 独立。
2. 活跃性 + 图着色：`liveness/` 与 `regalloc/` 分离。
3. 前端收口：`frontend/`；`driver` 只调用 api。
4. 类型检查引擎：`typecheck/engine.rkt`。
5. 核心语法、asm、后端边界：`core/`、`asm-region/lower.rkt`、backend 四文件拆分、driver 改名。

阶段 6（清理与收紧）继续做：人工依赖复查、文档同步、scheme consumer。

历史迁移记录见本文 §8/§9。

## 7. 明确不建的东西

| 不建 | 理由 |
|---|---|
| `memory/`、`control/` 目录 | README §3 的两个轴是透镜；按表示分目录，按不变量写测试 |
| `scheme/backend/`、`rt/backend/` | **E1**：两个 profile 共用同一条 BIR→native |
| `frontend/` 与 `compiler/` 并存 | 阶段 1 一次性移走；旧路径只在 `changes/` 历史记录里出现 |
| 每个阶段一个可执行文件 | 一个 `driver/cli.rkt` + stage 选择器；分段编译用 `--emit`/`--from` |
| 运行期模块表 / 动态加载 | **MO8**、**R2** |

---

## 8. 历史目录映射（0019 时期，已失效）

| 现在 | 目标 |
|---|---|
| `frontend/syntax.rkt`、`scope.rkt`、`module-symbol.rkt` | `compiler/common/` |
| `frontend/reader.rkt`、`expand.rkt`、`env.rkt`、`eval.rkt`、`prim.rkt`、`prelude.rkt`、`syntax-*.rkt`、`phase1-env.rkt` | `compiler/syntax/` |
| `frontend/parse.rkt`、`static.rkt` | `compiler/scheme/` |
| `frontend/rt/*` | `compiler/rt/`（`emit.rkt` → `compiler/backend/`，`lower.rkt` → `compiler/bir/lower-rt.rkt`） |
| `frontend/pipeline.rkt`、`main.rkt`、`cli.rkt` | `compiler/driver/` |
| `frontend/tests/*` | `compiler/tests/scheme/` |
| `frontend/rt/tests/*` | `compiler/tests/rt/` |
| `frontend/rt/examples/*` | `examples/rt/` |
| `frontend/README.md` | `compiler/README.md`（补结构说明） |
| `frontend/examples/*` | `compiler/examples/` |

## 9. 历史落地记录（0019 时期）

阶段 1 已完成：

- `frontend/` 已移除；所有文件按 §2/§8 落位，测试全绿（`compiler/tests/{scheme,rt}` + `arch-test`）。
- 每层有 `api.rkt` 门面；`compiler/api.rkt` 是唯一对外入口。
- `modules/`、`layout/`、`bir/`、`runtime/`、`lib/`、`tests/` 已建目录与 README/接口形状，实现待阶段 4/5/7。
- `arch-test.rkt` 已强制 DAG；跨层仍直接 require 内部文件 **57 处**，阶段 2 收紧到只走 `api.rkt`。
阶段 2 已完成：

- `rt/model.rkt` 拆成 `common/{key,type,frame}.rkt`；`model.rkt` 只剩 core-expr。
- `rt/lower.rkt` → `bir/lower-rt.rkt`；`rt/api.rkt` 只到 BIR 之前。
- `backend/` 只依赖 `common/` + `bir/`；跨层 require **全部经 `api.rkt`**，arch-test 无白名单、
  并把"跨层内部 require = 0"作为断言。
- 测试与 QEMU e2e 全绿。

阶段 3 已完成（stage 表 + 前缀运行）：

- `driver/flow.rkt`：每层一个 `stage`（name/requires/provides/run）；`run-flow` 支持
  "跑到某层"与"从某层到某层"；rt 的前端 stage 是 `read → parse → typecheck → lower`，
  完整 emit 由 `program.rkt` 的整程序流程负责；`requires/provides` 在运行时校验。
- `compile-rt-until` 与 `cli-rt --emit <stage>` 可以把编译器停在任意一层并打印产物；
  `compiler/tests/driver/flow-test.rkt` 覆盖前缀与错误。
- 统一的 `compile`（一条入口跑两个 profile）等 `scheme` 有槽分类/lower/后端（阶段 6）。

阶段 4 已完成（多模块 + layout，v1 子集）：

- `modules/`：`require` 依赖图（环/重复/未知 path 报错）、拓扑序、`provide` 导出签名、
  导入是**别名**（指向提供者的 key，不复制 code/槽）；支持 `value` 与 `all-defined-out`。
- `layout/`：`region`（`base`/`after` + `size`/`align`/`flags`）、`symbol`（`at`、`region`+`offset`）、
  `mexpr`（`addr/end/size/align` + 四则/对齐）、`place` 记录与校验。
- `driver/program.rkt`：整程序编译；`cli-rt` 支持多文件。
- 语义变化：`profile` 的 region 基址就是 `backend/` 的段基址（**E7**）；`(layout-addr name)` 在
  elaborate 后变成 `li` 立即数；`--emit` 只在单模块时可用。
- `examples/rt/{app,lib,uart-map}.rt` 走通 `app → lib` 调用 + `(layout-addr uart)`，
  QEMU 串口输出 `HC`；`program-test` 覆盖拓扑序、跨模块调用目标、符号地址与四类错误。

阶段 5 v1 已完成（运行时库）：

- `runtime/rt/rt.rt` 是普通 rt module，由 `compile-program` **自动链接**（用户不能用 path `rt`）。
- `rt.put-char` / `rt.exit` / `rt.trap` / `rt.underflow` 从 `backend/emit.rkt` 移出。
- `_start` 已删除（`0018`）：`layout (entry …)` + `bind-rt-entry` + `runtime/rt/boot.asm`
  接管入口；段头/首帧/arena/heap 是静态 data。
- `program-test` 断言运行时 code 在 BIR 里且拓扑序最先；e2e 不再有 boot banner。

阶段 4b 已完成（布局与模块语义）：

- `layout/layout.rkt`：`region`/`section`/`layout-symbol`/`layout-binding` + `layout`
  规范形式；`layout->datum` / `datum->layout` / `layout=?` 往返（L12）。
- `layout/elaborate.rkt`：`symbol` 可在 region cursor 处分配（`(region r)(size n)`）、
  `place` 消费 cursor（`(size n)` / `(at e)`）、区间与溢出检查、自动符号
  （`r/r-end/r-size/r-align`、`m/s…`、`x/x-end/x-size/x-align`，11 §3.5）。
- `layout/link.rkt`：`layout-bind` 链接侧——目标必须显式符号（不能是自动符号）、
  kind/flags/size/align 检查、一对一（L11）；产出 `bind` 与 `pinned` 表。
- `modules/require-spec.rkt`：`rename-in` / `prefix-in` / `only-in` / `except-in`；
  `modules/layout-bind.rkt`：模块侧只认本模块自己定义的变量（12 §6）。
  `provide` 侧支持 `rename-out` / `prefix-out` / `except-out` / `all-defined-out` / `all-from-out`。
- `driver/program.rkt`：layout-bind 记录 → 链接检查 → `lower-program #:pinned`；
  被钉住的变量不进 `data`/`bss`，读写走绝对地址常量（`(get-addr uart)` 得到指向该布局符号的 `(ptr τ)`）。
- 例子：`examples/rt/uart-bind.rt` + `uart-bind-map.rt`，QEMU 输出 `HA\n`；
  `compiler/tests/{layout,driver}` 覆盖分配/自动符号/往返/别名导入/layout-bind 错误面。

阶段 4c 已完成（度量先于 link，section 真正生效）：

- `backend/` 拆成三段：`collect-sections`（BIR → 按 `(module, kind)` 分组的 section，无地址）、
  `measure-sections`（provisional 布局 → 每个 section 的字节数）、`emit-image`（用最终
  `layout` 出字节）。三者共用同一份 section 内容，尺寸不会漂移。
- `driver/program.rkt` 的顺序固定为：
  `lower → collect → measure → elaborate(sizes) → layout-bind link → emit → flat`，
  即 **度量先于 link、编码晚于 link**（**E8**）。
- `layout/elaborate` 接受 `#:sizes` / `#:module-order` / `#:pre-place`：
  默认 placement（未显式 place 的 section 按 module 顺序进同名 region，11 §3.2）、
  开放 region（`end = cursor`）、容量与越界检查。
- `emit` 的段 = region（`text`/`rodata`/`data`/`bss`），每个 section 一个头 label
  （`(app text)` / `(app rodata)` / …），按 `layout` 的 section 顺序紧排；
  `program-test` 断言 section 头 label 的实际链接地址 == `layout` 的 section base。
- boot data（`(d boot) data`）由 `collect-sections` 生成；`rt.boot` 的 text 由 layout
  `(place rt.boot text text)` 放在 text 基址；arena/heap/首帧都是静态 data。
- 布局符号常量（`(layout-addr …)`、`layout-bind` 变量）用固定 16B 的 `li`+`nop` 序列，
  使 measure 与 encode 的尺寸与地址值无关。
- `layout-bind` 的 pinned 表只带**符号名**，地址在 emit 时由 `layout` 解析，
  消除了 "lower 需要地址、地址需要尺寸、尺寸需要 lower" 的循环。

阶段 4d（仍未做，只在需要时才做）：

- `place` 的 `(size …)` / `(at …)` / `(align …)`：需要"一个 section 一个段"才能让
  汇编器把 section 放到任意地址（现在 section 在 region 内紧排）。
- `(override <binding-form>)`（MO11）与 `label-index`（MO10，等 type/macro 跨模块时再加）。

