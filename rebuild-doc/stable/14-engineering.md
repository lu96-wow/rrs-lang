# 14 · 工程结构

> `01`–`13` 定义语言、内存模型与管道。本文定义**这些层在代码里怎么摆**：目录边界、层间契约、依赖方向、测试组织。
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
边界与允许依赖以本节为准：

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
README §3 的"内存轴 / 控制轴"是透镜，不是目录。`M*`/`C*`/`R*`/`E*` 不变量落在各阶段的 pass 与测试里（见 §5），不设 `memory/`、`control/` 目录；也不按 profile 复制后端（`E1`）。

---

## 2. 目标树

| 目录 | 归属文档 | 内容 |
|---|---|---|
| `compiler/common/` | `02`/`12` | syntax、scope、key、source、module-form、hash、图容器、寄存器分区 |
| `compiler/frontend/` | `01`/`12` | reader、phase-0/1 展开、模块 interface/require/provide/protocol、expand-program |
| `compiler/types/` | `07 §2`、`12 §3` | 前端 `type`、`check-core`、label-chain、module-symbol、IntVar |
| `compiler/typecheck/` | `08 §3` | unify/join/ivar/literal 引擎 |
| `compiler/core/` | `08 §5` | BIR、machine IR（`slot-allocation`/`machine-code`）、frame/slot、BIR CFG、verify |
| `compiler/liveness/` | `08 §5` | machine view、CFG liveness、live interval、region liveness |
| `compiler/regalloc/` | `08 §5` | 通用 `alloc-node`、图着色、slot home、local/clobber spill |
| `compiler/backend/` | `13` | effects、section/measure、emit、image、source-map |
| `compiler/lang/rt/` | `07`/`08` | declare/binders/parse/typecheck/optimize/flow/lower |
| `compiler/lang/asm/` | `07 §5`、`12 §2.3` | asm module consumer |
| `compiler/layout/` | `11` | region/section/symbol、mexpr、link、layout datum |
| `compiler/asm-region/` | `07 §5`、`13` | asm region 校验、统一分配编排、spill plan、lower（原 vasm） |
| `compiler/driver/` | `08 §1`、`12 §7` | 组合根：runtime 文件列表、analyze/compile-image/compile-program/CLI |
| `compiler/tests/` | — | 单元 + 集成（runner：`compiler/tests/run.rkt`） |
| `runtime/` | `06`/`07`、`T2`/`T3` | 用 `rt` 写的运行时库（`rt`/`rt.mem`/`alloc`/`boot.asm` 固定源文件列表；init/GC/syscall 待建） |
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
| `core/api` | flow-core | BIR / machine IR / frame / CFG / verify | **语法消失**（R13） |
| `liveness/api` | BIR / region | live 集 / interval / 干涉关系 | 不选颜色、不 spill |
| `regalloc/api` | 通用 alloc-node + candidates + 分区 | `slot-allocation`；BIR-only 便捷入口产出 `machine-module` | 不认识 asm；不计算 liveness |
| `backend/api` | `machine-module`（BIR + slot-allocation）+ layout | 段字节 / 镜像 / source map | 只读分配结果；无重定位 |
| `layout/api` | layout-form + sizes | `layout` / bind | 纯数据（L12） |
| `asm-region/api` | BIR + `asm-preparation` | `allocated-module` / `machine-module` | 负责统一分配编排与 lower；不做 region 内 CFG |

时间顺序（`13 §7`）：**度量 -> link -> bind-labels -> encode**。`driver/` 固定这个顺序。

## 4. 命名与文件约定

- 每个目录：`api.rkt`（唯一门面）+ `README.md`（该层职责、文档引用、当前状态）+ 若干实现文件 + `tests/`（可选，就近）。
- 阶段函数一律 `xxx->yyy` 命名：`parse-module`、`typecheck-module`、`lower-module`、`select-module`、`emit-image`。
- 纯数据转换：`->datum` / `datum->` / `=?`，与 `12 §3.3`、`11 §4.4` 同名。
- 不变量编号出现在**错误信息、注释、测试文件头**：`;; M7: ...`、`;; E5: ...`。这让 `grep M7` 能找到全部落点。
- 文档引用写作 `08 §4` 的短形式（与现有文档一致）。

---

## 5. 测试组织

当前测试集中在 `compiler/tests/`，由 `manifest.rkt` 按层分类：

| 分类 | 内容 |
|---|---|
| `syntax` | generic-expand / expand-program / hygiene |
| `rt` | rt-declare / rt-scope / rt-parse / rt-typecheck / rt-aggregate-syntax |
| `ir` | analyze-program / rt-forms / rt-cond / rt-lower / rt-aggregate-lower |
| `backend` | rt-vasm / liveness / regalloc / local-spill / machine / srcloc / rt-asm-ext / asm-region / asm-unified / image |
| `program` | 端到端编译 + runtime 固定源文件 |

统一入口：

```sh
racket compiler/tests/run.rkt -j 4
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c ir,backend -j 4
```

跨层 `tests/conformance`、`tests/golden`、`tests/e2e` 待建；当前不新增 `arch-test.rkt`
（依赖白名单在搬迁期维护成本高于收益，靠 api-only 约定与评审维持）。

## 6. 明确不建的东西

| 不建 | 理由 |
|---|---|
| `memory/`、`control/` 目录 | README §3 的两个轴是透镜；按表示分目录，按不变量写测试 |
| `scheme/backend/`、`rt/backend/` | **E1**：两个 profile 共用同一条 BIR→native |
| 每个阶段一个可执行文件 | 一个 `driver/cli.rkt` + stage 选择器；分段编译用 `--emit`/`--from`（目标能力；当前 CLI 只有 `-o`/`--qemu`） |
| 运行期模块表 / 动态加载 | **MO8**、**R2** |

---
