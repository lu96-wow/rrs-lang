# design

`compiler/` 的设计记录。旧实现文档归档在 `history-log/`；这里只保留当前设计、
未来方案和明确标注的历史草案。

本目录同时包含**已落地方案的契约**、**部分落地/尚未实现的 scheme 设计稿**和**历史草案**。
阅读和修改时先看下表的状态列；历史文件只作背景记录，不作为实现依据。

## 文档地图

### 规范与当前实现

| 文件 | 状态 | 内容 |
|---|---|---|
| `rt-syntax.md` | v1 已实现 | **rt 表面语法唯一真源**：reader/literal、类型、模块协议、声明、表达式、place、顺序 `let`、asm、`cond`、类型检查/语义摘要 |
| `rt-reader.md` | 已实现 | **rt reader 设计整理稿**：分层与边界、词法/datum 规范化、syntax/srcloc、模块路径、默认语法模块注入、依赖加载、评估与改进点 |
| `rt-frontend.md` | v1 已实现 | rt 前端每步数据契约与算法：`declare` / `parse` / `check` / `storage` / `lower` + 多模块 value/type 投影与 core 合并 |
| `rt-lower.md` | v1 已实现（聚合待补） | typed AST + storage-plan → core IR 的边界、状态、控制流、place、call、asm 与当前切面 |
| `rt-overall.md` | 总入口（与实现同步） | 宏前端 → rt 前端 → core IR → 后端的总流水线、数据契约和设计原则 |
| `rt-core-forms.md` | 主体已实现（v1） | rt 结构化核心 AST 节点字段、`block`/`let`/`if`/`when`/`while`/`return`/`set!`/place 的区域 lowering 协议、lower 状态与上下文 |
| `rt-liveness-regalloc.md` | 已实现 | 后端细化：dense id + bitset、块级 liveness、`ra-problem`/`allocation`/`spill-map`、materialize、frame/emit |
| `rt-spill-plan.md` | 已实现 | barrier 活跃性、权重、dead-pure DCE、spill 槽复用、spill-plan 寄存器段、栈检查/overflow/tailcall |
| `rt-asm.md` | A1–A6 已实现 | inline asm：分析边界、in/out/inout 复用变量 vreg、temp 新 vreg、fixed 只钉 temp、asm clique |
| `s-exp-shapes.md` | 设计约定 | 全流 s-exp 编码规则、各层形状、拆分/组合边界 |
| `compile-flow.md` | 已实现 | 编译流管理层：stage 依赖/产出声明、数据切片、诊断短路、rt 前端与 core 后端 flow |
| `diagnostics.md` | 已实现 | **统一诊断规范**：kind/who/srcloc 数据、default/location 两种输出、异常边界与溯源不变量 |
| `rt-abi.md` | 设计稿（RA1–RA2/栈与 tailcall 已落地） | rt ABI：rt 无 GC；共享帧/分段栈骨架，统一 raw 槽区、no-scan 标记、hidden sret；聚合/sret 与 scheme 边界待实现 |
| `rt-syntax-and-literals.md` | 细节说明 | reader、`#%...` 求值形式、char/string/bytes、`cond` 宏与常量分支后续设计 |
| `macro-frontend.md` | M1–M6 已实现 | 宏前端职责边界、`macro-program` 数据形状、混合 require/provide 的宏投影机制 |
| `module-names.md` | 设计约束（已落地到宏前端 + rt declare） | 模块名字：space 内部化、用户只写裸名字、冲突即错误、显式 `replace` |
| `module-letrec.md` | 设计约束（已落地） | 模块局部名字 letrec：宏前端只负责宏/phase；rt declare 负责 value/type/label |

### scheme consumer（设计稿 + 部分已实现）

| 文件 | 状态 | 内容 |
|---|---|---|
| `scheme-overall.md` | 设计稿 + v1 垂直片已实现（含精确 GC v1） | **scheme consumer 总入口**：基于 rt 的复用边界、两个世界/GC 边界、v1 语言范围、前端与 core IR 规划、实施阶段与待决议 |
| `scheme-core-ir.md` | v1 垂直片契约已实现 | **scheme core IR**：scheme fun 元数据、槽类别、safepoint、frame-layout/live-map/code-desc/code-map 的 s-exp 与 rodata 编码、槽级 live-map 算法 |
| `scheme-syntax.md` | 设计稿 + v1 子集已实现 | **语言核心（参考 `refs/racket`）**：reader/宏前端、13 core forms、prelude 宏、模块/letrec、值域与 Racket 偏离 |
| `scheme-control.md` | 设计稿 + v1 控制对象/正常路径已实现 | **控制模型（参考 `refs/racket`）**：prompt tag、call-with-continuation-prompt/abort、composable/non-composable/escape、marks/winders；运行时机借 Chez、chibi 作辅助参考 |
| `scheme-runtime.md` | 设计稿 + 栈/元数据/GC v1 部分已实现 | **scheme 运行时**：主要借鉴 `refs/chez` 的堆分配分段栈、2 字帧头、代码侧 return-point live-map、overflow/underflow、continuation 复制恢复、栈段精确 GC 扫描与 world context；`refs/chibi-scheme` 作简单栈复制/dynamic-wind/GC 接缝参考 |
| `scheme-abi.md` | 设计稿 + v1 垂直片已实现（含精确 GC v1） | 纯 Scheme ABI：非 C/FFI 调用约定、固定寄存器、2 字帧头、代码侧 frame-layout/live-map、分段栈、safepoint、有界 continuation/prompt |
| `scheme-gc.md` | v1 精确 GC 已实现（closure/box；元数据/栈扫描/全局根/半空间复制） | Chez GC 参考、tag/type-desc 指针判定、本项目精确 STW semispace copying GC、栈扫描 |
| `scheme-rt-boundary.md` | 设计稿 + RB1 首片已实现 | **scheme ↔ rt 跨世界调用**：对照 Chez C kernel 的职责划分、world-context、trampoline、runtime-entry 描述符、raw 类型/对象契约、boot/链接与 GC/segment 迁移顺序 |

### 历史归档

| 文件 | 说明 |
|---|---|
| `rt-core-rebuild.md` | 上一版 rt core/后端草案。已被 `rt-overall.md`、`rt-abi.md`、`rt-asm.md`、`rt-liveness-regalloc.md`、`rt-spill-plan.md` 取代；其中旧的寄存器角色、`a0` 返回、无 asm、无 tailcall 等结论已过期，只保留作背景记录 |

## 当前状态速览

已落地（`compiler/`）：

- 宏前端：reader / syntax / scope / hygiene、宏展开、命名 phase、`macro-program` +
  共享 `module-graph`，只产出宏投影。
- rt 前端：`declare` / `parse` / `check` / `optimize` / `storage` / `lower` 纯 s-exp pass；
  `optimize` 折叠纯常量原语并传播不可变 let 常量，lower 将常量 `if` 变成 jump 并裁剪死块；
  `char` / `string` / `bytes`、顺序 `let`、block `define-var`、place、inline asm、
  tailcall lowering、单模块到 core IR；多模块 value/type require 投影、
  模块拓扑顺序与 core module 合并已接入 driver。
- rt 后端：`verify` → dead-pure DCE → cfg → liveness（bitset、barrier sites、
  call-live、dead-pure）→ weights → interference → allocate（call-live forced
  spill、加权 move hint）→ spill-slots（槽复用/parameter home/remat）→
  spill-plan（跨线性 block 的寄存器段）→ materialize → frame → emit →
  relax（长跳转/分支松弛）→ image。
- ABI/后端切面：3 字帧头、`ptr/raw/value` 分区、call 展开、固定返回序列、
  分段栈 stack check / overflow / underflow、tailcall 原地重建与重叠 fallback、
  inline asm（fixed precolor/clique/spill scratch/raw item）。
- scheme 垂直片：`compiler/lang/scheme/`（reader policy + 默认宏模块 +
  declare/parse/lower）、`compiler/core/scheme-live-map.rkt` /
  `scheme-boot.rkt` 与 core/scheme 切面；module/define/lambda/if/begin/let/
  set!/常量/直接/动态调用、closure/box/fixnum 原语、16B 帧头、溢出/underflow、
  精确槽级 live-map/frame-layout/code-desc/code-map rodata、scheme driver/CLI
  已接入；独立不移动栈段 arena + 精确 STW semispace copying GC（closure/box、
  栈段 live-map 扫描、全局根、forwarding/Cheney）已接通。
- 测试：`compiler/tests/` 下 macro / graph / rt / core / legacy / scheme。

尚未接入/未实现：

- `layout-bind` / `bind-rt-entry` 的 driver/link 消费；
- label space 的 module-graph 投影与完整 runtime graph 接入（当前 value/type
  require 投影、拓扑排序与合并 core module 已接入）；
- 聚合参数/sret 的 lower/emit、完整运行时栈段服务；
- hole/bss 正式段、code-map、正式 boot；
- scheme 后续阶段：堆对象扩展（pair/vector/string/record）与相应精确对象扫描/
  type-desc、world context trampoline、prompt/abort/composable/call/cc/marks/
  winders、prelude 扩展与 REPL；asm module。

## 文档约定

- **唯一真源**：语法看 `rt-syntax.md`；前端数据看 `rt-frontend.md`；后端数据看
  `rt-liveness-regalloc.md` + `rt-spill-plan.md`；ABI 看 `rt-abi.md`；
  inline asm 看 `rt-asm.md`。
- **状态标注**：`已实现` 表示当前 `compiler/` 有对应代码和测试；
  `设计稿` 表示尚未实现；`历史` 表示只作背景参考。
- **待办不混入规范**：尚未实现的行为在"尚未完成/后续"中列出，不在规范描述里
  写成既成事实。
