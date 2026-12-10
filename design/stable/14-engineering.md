# 14 · 工程结构

> `01`–`13` 定义语言、内存模型与管道。本文定义**这些层在代码里怎么摆**：目录边界、层间契约、依赖方向、测试组织、迁移顺序。
> 它是工程约束，不是语言语义；改动它不需要改 `01`–`13`，但必须保持本文的硬边界。

---

## 1. 原则

**P1 · 目录边界 = 表示消失的边界。**
`01`/`08` 定了两条硬边界（scope 在 parse 后消失、语法在 lower 后消失）。再加上镜像与机器码，整个系统有 5 种表示，每种一个目录组：

```
text ──syntax──> syntax ──parse──> core-expr ──lower──> BIR ──select──> native ──encode──> image
        syntax/          scheme/ rt/          bir/        backend/        backend/
```

跨过一条边界后，前一种表示**不得**再出现在后续层的 API 里。任何"回头查 syntax / 回头展开宏"的需求都是设计错误。

**P2 · profile 只在分叉处分目录。**
`scheme` 与 `rt` 只在"类型系统 + 可用形式"处分叉（`08 §6.1`），收敛点是 BIR（**R13**）。因此 `scheme/` 与 `rt/` 是两个叶子目录，BIR 之后只有一份代码。

**P3 · 每层一个门面，层外只认 `api.rkt`。**
与 `riscv-compiler` 同构：层内可以随便拆文件，层外只 `require` 该层的 `api.rkt`。这让"重构层内"与"改层间"分开。

**P4 · 依赖单向。**
允许的依赖方向（左依赖右）：

```
common ← syntax ← scheme
                 ← rt
                 ← modules ← driver
                 ← imagemap ← driver
common ← bir ← vasm ← backend ← driver
```

`bir/` 只依赖 `common/`；`vasm/` 依赖 `common/` + `bir/`；`backend/` 依赖 `common/` + `bir/` + `imagemap/`（并通过 `vasm/api` 消费已分配 asm）；`driver/` 可以依赖所有层，反向禁止。`scheme/` 与 `rt/` 互不依赖。用 `compiler/tests/arch-test.rkt` 机械检查（扫 `require` 的相对路径）。

**P5 · 中间产物是规范数据。**
BIR、`image-layout`、`layout-spec` 都要有纯数据形式（`11 §4.4`、`12 §3.3` 已要求）。层间只传纯数据或"记录 + 序列化函数"，不传闭包/AST/编译器内部对象。这样 golden 测试、`--dump` 与跨进程分段编译都成立。

**P6 · 横切关注点不是目录。**
README §3 的"内存轴 / 控制轴"是透镜，不是目录。`M*`/`C*`/`R*`/`E*` 不变量落在各阶段的 pass 与测试里（见 §6），不设 `memory/`、`control/` 目录；也不按 profile 复制后端（`E1`）。

---

## 2. 目标树

| 目录 | 归属文档 | 内容 | 现在 |
|---|---|---|---|
| `compiler/common/` | `02`/`12` | syntax、scope、label chain/index、type、key、module-symbol、frame/slot、BIR 结构体、纯数据往返、通用 hash/图算法 | ✔ |
| `compiler/syntax/` | `01` | reader、scope 表、expander、13 core form、phase-1 解释器、boot 宿主层 | ✔（移动即可） |
| `compiler/scheme/` | `01 §9`、`02 §2.2` | parse、static、槽分类、lower（scheme 列） | parse/static ✔；槽分类/lower 待建 |
| `compiler/rt/` | `07`/`08` | scope、parse、typecheck、flow/core CFG | ✔ |
| `compiler/modules/` | `12` | module graph、provide/require、导出签名、`layout-bind`、协议扫描 | ✔ v1；`override`/`label-index` 待建 |
| `compiler/imagemap/` | `11` | `mexpr`、elaborate、link、`layout-datum` | ✔ v1；`place` 的 at/size/align 待建 |
| `compiler/bir/` | `08 §5` | BIR、lower-rt、BIR CFG、全函数槽寄存器分配 | ✔ rt；lower-scheme 待建 |
| `compiler/backend/` | `13` | 指令选择、块切分、数据项、`layout-spec`、调用 `riscv-compiler`、镜像落盘、fixup | ✔；ELF/map/压缩/松弛待建 |
| `compiler/driver/` | `08 §1`、`12 §7` | stage 表、flow 选择器、一次编译的编排、CLI、诊断 | ✔ rt 全流程；scheme 到 static |
| `compiler/tests/` | — | 单元 + 集成 + 架构 + QEMU e2e | ✔（runner：`compiler/tests/run.rkt`） |
| `runtime/` | `06`/`07`、`T2`/`T3` | 用 `rt` 写的运行时库（init、段、alloc、GC、mem、trap、syscall），永远链接 | 部分：`rt`/`rt.mem`/`alloc`；init/GC/syscall 待建 |
| `lib/` | `01 §7` | boot-0 / boot-1 / scheme prelude（in-language，替换宿主实现） | 待建 |
| `tests/` | — | `conformance/`（按不变量编号）、`e2e/`（QEMU）、`golden/`（确定性） | 待建；现有测试在 `compiler/tests/` |
| `examples/` | — | 可运行样例（`scheme` 与 `rt` 各一组） | `examples/rt` ✔；scheme 仅前端口径 |
| `design/` | — | 文档 | ✔ |
| `refs/` | — | 本机资料，不入库 | ✔ |

依赖外的第三方：`riscv-compiler`（含 `riscv-asm`、`riscv-help`、`tools/instruction-effects`）只被 `compiler/backend/` 直接依赖，其他层不得 require。

---

## 3. 层间契约

| 边界 | 产出 | 消费者 | 规范形式 | 硬边界 |
|---|---|---|---|---|
| `syntax/api` | `syntax`（含 scope） | `scheme/`、`modules/`、`imagemap/` | 记录树，可 `stx->datum` | — |
| `scheme/api` | `core-expr`（含 `key`、`layout` 占位） | `bir/` | 记录树 | **scope 消失**（S7） |
| `rt/api` | `rt-module`（含 `type`、`key`、`layout`） | `bir/` | 记录树 | 同上 |
| `modules/api` | 依赖图、导出签名、`layout-binding` | `driver/`、`imagemap/` | 纯数据（`12 §3.3`） | 运行期擦除（MO8） |
| `imagemap/api` | `image-layout` | `backend/`、`scheme/static` | 纯数据（`11 §4.4`） | 无运行期表示（L2） |
| `bir/api` | `bir-module` | `backend/` | 记录树 + 可序列化 | **语法消失**（S6/R13） |
| `backend/api` | 段字节 + `link` 表 + 入口 | `driver/` | 字节 + 纯数据 | 无重定位（E5） |

时间顺序（`13 §7`）：**度量 → link → bind-labels → encode**。`driver/` 负责把这个顺序固定下来，任何层不得自行提前取值。

---

## 4. 命名与文件约定

- 每个目录：`api.rkt`（唯一门面）+ `README.md`（该层职责、文档引用、当前状态）+ 若干实现文件 + `tests/`（可选，就近）。
- 阶段函数一律 `xxx->yyy` 命名：`parse-module`、`typecheck-module`、`lower-module`、`select-module`、`emit-image`。
- 纯数据转换：`->datum` / `datum->` / `=?`，与 `12 §3.3`、`11 §4.4` 同名。
- 不变量编号出现在**错误信息、注释、测试文件头**：`;; M7: ...`、`;; E5: ...`。这让 `grep M7` 能找到全部落点。
- 文档引用写作 `design/stable/08-pipeline.md §4` 的短形式 `08 §4`（与现有文档一致）。

---

## 5. 测试组织

| 目录 | 内容 | 何时跑 |
|---|---|---|
| `compiler/tests/scheme/` | reader / scope / expander / parse / static | 每次改动 |
| `compiler/tests/rt/` | parse / typecheck / slot / lower（含切片 e2e） | 每次改动 |
| `compiler/tests/backend/` | 指令选择、数据项、确定性（E2） | 每次改动 |
| `compiler/tests/arch-test.rkt` | `require` 依赖 DAG、层外只 require `api.rkt` | 每次改动 |
| `compiler/tests/e2e/` | QEMU 程序 + 期望串口输出（一个用例一个文件） | CI（有 qemu 时） |
| `tests/conformance/` | 按不变量编号：`M.md`+`M-test.rkt`、`C`、`R`、`E`、`L`、`MO` | CI |
| `tests/golden/` | 固定输入的 `bir` / `image-layout` / 字节摘要（S10/L3/E2） | CI |
| `tests/e2e/` | QEMU 程序 + 期望串口输出 | CI（有 qemu 时） |

`conformance` 是文档 §5 不变量表的**可执行版本**：每个 ID 至少一个断言，测试文件顶部写它覆盖的 ID。

测试统一入口 `compiler/tests/run.rkt`：按 `unit` / `integration` / `arch` / `e2e` 分组，
先 `raco make -j` 预编译，再 `raco test --process -j` 多进程并行；`--fast` 跳过 QEMU。

---

## 6. 迁移顺序

每一步结束都要 `raco test compiler` 全绿；路径改动与行为改动分开提交。

| 阶段 | 动作 | 验收 |
|---|---|---|
| 1 | 建目录、`git mv` 现有文件到 §2 的位置；`require` 只改路径 | 全部现有测试通过 |
| 2 | 拆 `rt/model.rkt` → `common/{type,key,frame}.rkt` + `rt/model.rkt`（只留 core-expr）；`bir/bir.rkt` 移入 `common/` | `backend/` 不再 require `rt/` |
| 3 | 抽 `driver/{flow,compile,diagnostics}.rkt`；stage 表可前缀运行（`--emit bir`、`--emit image-layout`） | 任何 stage 可单独跑 |
| 4 | 建 `modules/`、`imagemap/`；单 module → 多 module；`image-ref`/`layout-bind` 打通 | 两个 rt 模块互相 `require` 并跑通 |
| 5 | 建 `runtime/`：`rt` 写的 init/段/alloc/trap/syscall；`_start` 从 `backend/` 移出 | 用户程序不含 UART 也能打印 |
| 6 | 补 `scheme/` 的槽分类与 lower（与 `rt/` 共用 `bir/` 与 `backend/`） | 一个 scheme 程序跑到 QEMU |
| 7 | `runtime/` 的 GC 与段生命周期（`T2`）；`lib/boot-0`/`boot-1` 替换宿主 prelude（`T1 C1`） | `T2`/`T1` 条目关闭 |

---

## 7. 明确不建的东西

| 不建 | 理由 |
|---|---|
| `memory/`、`control/` 目录 | README §3 的两个轴是透镜；按表示分目录，按不变量写测试 |
| `scheme/backend/`、`rt/backend/` | **E1**：两个 profile 共用同一条 BIR→native |
| `frontend/` 与 `compiler/` 并存 | 阶段 1 一次性移走；旧路径只在 `changes/` 历史记录里出现 |
| 每个阶段一个可执行文件 | 一个 `driver/cli.rkt` + stage 选择器；分段编译用 `--emit`/`--from` |
| 运行期模块表 / 动态加载 | **MO8**、**R2** |

---

## 8. 现有目录映射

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

## 9. 落地状态

阶段 1 已完成：

- `frontend/` 已移除；所有文件按 §2/§8 落位，测试全绿（`compiler/tests/{scheme,rt}` + `arch-test`）。
- 每层有 `api.rkt` 门面；`compiler/api.rkt` 是唯一对外入口。
- `modules/`、`imagemap/`、`bir/`、`runtime/`、`lib/`、`tests/` 已建目录与 README/接口形状，实现待阶段 4/5/7。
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

阶段 4 已完成（多模块 + image-map，v1 子集）：

- `modules/`：`require` 依赖图（环/重复/未知 path 报错）、拓扑序、`provide` 导出签名、
  导入是**别名**（指向提供者的 key，不复制 code/槽）；支持 `value` 与 `all-defined-out`。
- `imagemap/`：`region`（`base`/`after` + `size`/`align`/`flags`）、`symbol`（`at`、`region`+`offset`）、
  `mexpr`（`addr/end/size/align` + 四则/对齐）、`place` 记录与校验。
- `driver/program.rkt`：整程序编译；`cli-rt` 支持多文件。
- 语义变化：`profile` 的 region 基址就是 `backend/` 的段基址（**E7**）；`(image-addr name)` 在
  elaborate 后变成 `li` 立即数；`--emit` 只在单模块时可用。
- `examples/rt/{app,lib,uart-map}.rt` 走通 `app → lib` 调用 + `(image-addr uart)`，
  QEMU 串口输出 `HC`；`program-test` 覆盖拓扑序、跨模块调用目标、符号地址与四类错误。

阶段 5 v1 已完成（运行时库）：

- `runtime/rt/rt.rt` 是普通 rt module，由 `compile-program` **自动链接**（用户不能用 path `rt`）。
- `rt.put-char` / `rt.exit` / `rt.trap` / `rt.underflow` 从 `backend/emit.rkt` 移出：
  `_start` 现在只为 `put-char` / entry / `exit` 建帧并跳转，横幅与退出都在运行时里。
- `_start`、`d.arena`/`d.heap`、首次建帧仍是 `backend/emit.rkt` 生成的"boot glue"：
  完全交给运行时需要 vasm 的 `fixed-reg`（`07 §5`）与 `layout-bind`（`11 §3.7`、阶段 4b）。
- `program-test` 断言运行时 code 在 BIR 里且拓扑序最先；e2e 输出不变（`H\n` / `Habc\n` / `HC\n`）。

阶段 4b 已完成（布局与模块语义）：

- `imagemap/layout.rkt`：`region`/`section`/`layout-symbol`/`layout-binding` + `image-layout`
  规范形式；`image-layout->datum` / `datum->image-layout` / `image-layout=?` 往返（L12）。
- `imagemap/elaborate.rkt`：`symbol` 可在 region cursor 处分配（`(region r)(size n)`）、
  `place` 消费 cursor（`(size n)` / `(at e)`）、区间与溢出检查、自动符号
  （`r/r-end/r-size/r-align`、`m/s…`、`x/x-end/x-size/x-align`，11 §3.5）。
- `imagemap/link.rkt`：`layout-bind` 链接侧——目标必须显式符号（不能是自动符号）、
  kind/flags/size/align 检查、一对一（L11）；产出 `bind` 与 `pinned` 表。
- `modules/require-spec.rkt`：`rename-in` / `prefix-in` / `only-in` / `except-in`；
  `modules/layout-bind.rkt`：模块侧只认本模块自己定义的变量（12 §6）。
  `provide` 侧支持 `rename-out` / `prefix-out` / `except-out` / `all-defined-out` / `all-from-out`。
- `driver/program.rkt`：layout-bind 记录 → 链接检查 → `lower-program #:pinned`；
  被钉住的变量不进 `data`/`bss`，读写走绝对地址常量（`(& uart)` 就是符号地址）。
- 例子：`examples/rt/uart-bind.rt` + `uart-bind-map.rt`，QEMU 输出 `HA\n`；
  `compiler/tests/{imagemap,driver}` 覆盖分配/自动符号/往返/别名导入/layout-bind 错误面。

阶段 4c 已完成（度量先于 link，section 真正生效）：

- `backend/` 拆成三段：`collect-sections`（BIR → 按 `(module, kind)` 分组的 section，无地址）、
  `measure-sections`（provisional 布局 → 每个 section 的字节数）、`emit-image`（用最终
  `image-layout` 出字节）。三者共用同一份 section 内容，尺寸不会漂移。
- `driver/program.rkt` 的顺序固定为：
  `lower → collect → measure → elaborate(sizes) → layout-bind link → emit → flat`，
  即 **度量先于 link、编码晚于 link**（**E8**）。
- `imagemap/elaborate` 接受 `#:sizes` / `#:module-order` / `#:pre-place`：
  默认 placement（未显式 place 的 section 按 module 顺序进同名 region，11 §3.2）、
  开放 region（`end = cursor`）、容量与越界检查。
- `emit` 的段 = region（`text`/`rodata`/`data`/`bss`），每个 section 一个头 label
  （`(app text)` / `(app rodata)` / …），按 `image-layout` 的 section 顺序紧排；
  `program-test` 断言 section 头 label 的实际链接地址 == `image-layout` 的 section base。
- boot 段（`(d boot)` 的 text/bss）由 driver 以 `#:pre-place` 先分配，
  `_start` 落在 text 基址；arena/heap 在 boot bss 里。
- 布局符号常量（`(image-addr …)`、`layout-bind` 变量）用固定 16B 的 `li`+`nop` 序列，
  使 measure 与 encode 的尺寸与地址值无关。
- `layout-bind` 的 pinned 表只带**符号名**，地址在 emit 时由 `image-layout` 解析，
  消除了 "lower 需要地址、地址需要尺寸、尺寸需要 lower" 的循环。

阶段 4d（仍未做，只在需要时才做）：

- `place` 的 `(size …)` / `(at …)` / `(align …)`：需要"一个 section 一个段"才能让
  汇编器把 section 放到任意地址（现在 section 在 region 内紧排）。
- `(override <binding-form>)`（MO11）与 `label-index`（MO10，等 type/macro 跨模块时再加）。

