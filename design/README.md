# design

`compiler/` 的设计记录。旧实现文档归档在 `history-log/`；这里只保留当前设计、
未来方案和明确标注的历史草案。

本目录同时包含**已落地方案的契约**、**已实现方案及其后续演进说明**和**历史草案**。
阅读和修改时先看下表的状态列；历史文件只作背景记录，不作为实现依据。

## 文档地图

### 规范与当前实现

| 文件 | 状态 | 内容 |
|---|---|---|
| `rt-syntax.md` | v1 已实现 | **rt 表面语法唯一真源**：reader/literal、类型、模块协议、声明、表达式、place、顺序 `let`、asm、`cond`、类型检查/语义摘要 |
| `rt-reader.md` | 已实现（两个独立后端 reader + 前端选择器） | **reader 设计整理稿**：独立 rt/scheme reader 实现（各自词法/datum/模块/loader，无共享核心/策略参数）、前端 reader 选择器、模块路径、默认语法模块注入、依赖加载 |
| `frontend-program.md` | 统一前端图 + scheme/rt 双入口已实现 | **统一前端构造**：前端 reader 选择器选择独立 rt/scheme reader → 程序图（boundary 边）→ entry(scheme/rt) → world-artifact/linker → 统一后端；scheme require rt 文件、rt world 合并、rt/scheme 入口镜像接线 |
| `rt-frontend.md` | v1 已实现 | rt 前端每步数据契约与算法：`declare` / `parse` / `check` / `storage` / `lower` + 多模块 value/type 投影与 core 合并 |
| `rt-lower.md` | v1 已实现（含聚合/sret/vector literal） | typed AST + storage-plan → core IR 的边界、状态、控制流、place、call、asm 与当前切面 |
| `rt-overall.md` | 总入口（与实现同步） | 宏前端 → rt 前端 → core IR → 后端的总流水线、数据契约和设计原则 |
| `rt-core-forms.md` | 主体已实现（v1） | rt 结构化核心 AST 节点字段、`block`/`let`/`if`/`when`/`while`/`return`/`set!`/place 的区域 lowering 协议、lower 状态与上下文 |
| `rt-liveness-regalloc.md` | 已实现 | 后端细化：dense id + bitset、块级 liveness、`ra-problem`/`allocation`/`spill-map`、materialize、frame/emit |
| `rt-spill-plan.md` | 已实现 | barrier 活跃性、权重、dead-pure DCE、spill 槽复用、spill-plan 寄存器段、栈检查/overflow/tailcall |
| `rt-asm.md` | A1–A6 已实现 | inline asm：分析边界、in/out/inout 复用变量 vreg、temp 新 vreg、fixed 只钉 temp、asm clique |
| `s-exp-shapes.md` | 设计约定 | 全流 s-exp 编码规则、各层形状、拆分/组合边界 |
| `compile-flow.md` | 已实现 | 编译流管理层：stage 依赖/产出声明、数据切片、诊断短路、rt 前端与 core 后端 flow |
| `diagnostics.md` | 已实现 | **统一诊断规范**：kind/who/srcloc 数据、default/location 两种输出、异常边界与溯源不变量 |
| `rt-abi.md` | 设计稿（RA1–RA5/栈、tailcall、聚合/sret 与 scheme 边界已落地） | rt ABI：rt 无 GC；共享帧/分段栈骨架，统一 raw 槽区、no-scan 标记、hidden sret；聚合/sret 与 compiler-managed scheme 边界已实现 |
| `rt-syntax-and-literals.md` | 细节说明 | reader、`#%...` 求值形式、char/string/bytes、`cond` 宏与常量分支后续设计 |
| `macro-frontend.md` | M1–M6 已实现 | 宏前端职责边界、`macro-program` 数据形状、混合 require/provide 的宏投影机制 |
| `module-names.md` | 设计约束（已落地到宏前端 + rt declare） | 模块名字：space 内部化、用户只写裸名字、冲突即错误、显式 `replace` |
| `module-letrec.md` | 设计约束（已落地） | 模块局部名字 letrec：宏前端只负责宏/phase；rt declare 负责 value/type/label |

### scheme consumer（当前实现 + 后续演进）

| 文件 | 状态 | 内容 |
|---|---|---|
| `scheme-v1.md` | **第一版设计冻结** + 独立 section/linker、`__init`/`init-desc`、托管边界、固定单栈与有界 continuation 已实现 | **v1 机器/边界/栈/控制冻结**：独立编译再组合、rt `__init`、独立 section、compiler-managed direct boundary（`world-context` 仅状态/GC 上下文，`boundary-args` 已不参与编译器）、固定单栈、有界帧切片 snapshot、严格精确 GC、record/常量决定 |
| `scheme-overall.md` | 设计稿 + v1/已声明扩展已实现（对象/record/hash、continuation、边界、双世界 linker） | **scheme consumer 总入口**：基于 rt 的复用边界、两个世界/GC 边界、v1 语言范围、前端与 core IR 规划、实施阶段与冻结决议 |
| `scheme-core-ir.md` | v1 垂直片契约已实现 | **scheme core IR**：scheme fun 元数据、槽类别、safepoint、frame-layout/live-map/code-desc/code-map 的 s-exp 与 rodata 编码、槽级 live-map 算法 |
| `scheme-syntax.md` | 设计稿 + 当前 v1 子集已实现（多值/关键字/optional/REPL 等后续） | **语言核心（参考 `refs/racket`）**：reader/宏前端、13 core forms、prelude 宏、模块/letrec、值域与 Racket 偏离 |
| `scheme-modules.md` | 多 runtime module + value/type require/provide + 模块初始化/`__scheme-start` 已实现 | **scheme 多模块前端**：value/type require/provide 投影（selector/re-export/冲突/replace）、provider-first 拓扑分析、core 合并、模块 init/`__scheme-start`、entry、跨世界边界与 record/rt-struct 隔离 |
| `scheme-control.md` | 设计稿 + v1 有界 continuation 实现完成 + v1 冻结 | **控制模型（参考 `refs/racket`）**：prompt tag、call-with-continuation-prompt/abort、composable/non-composable/escape、marks/winders；v1 用固定栈有界帧切片 snapshot 实现 |
| `scheme-runtime.md` | 设计稿 + v1 运行时实现完成 + v1 冻结 | **scheme 运行时**：2 字帧头、代码侧 return-point live-map、v1 固定单栈+溢出停机、有界帧切片 continuation 捕获/恢复/abort、winders 转移、活动栈/snapshot 精确 GC 扫描、独立段 world context；Chez 多段栈 split 作后续演进 |
| `scheme-abi.md` | 设计稿 + v1 垂直片与有界 continuation 已实现 | 纯 Scheme ABI：非 C/FFI 调用约定、固定寄存器、2 字帧头、代码侧 frame-layout/live-map、固定单栈、safepoint、有界帧切片 snapshot continuation/prompt、TCO |
| `scheme-gc.md` | v1 精确 GC 已实现 + v1 冻结（固定单栈 A/B 栈块 + 有界快照精确扫描） | Chez GC 参考、严格 tag/区间指针判定、精确 STW semispace copying GC、活动栈/有界 snapshot 扫描设计、record/常量决定 |
| `scheme-rt-boundary.md` | 已实现契约（direct boundary + per-call state + x22 ctx）+ v1 冻结 | **scheme 侧架构与 scheme ↔ rt 交互**：文件/流水线职责、`world-context`/`boundary-state`/`runtime-state`、compiler-managed direct boundary、rt-abi-export、GC/alloc 契约、rt runtime sources 与后续演进 |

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
- 统一前端：两个独立后端 reader `lang/rt/reader/` 与 `lang/scheme/reader/`
  （无共享核心/策略参数）+ `frontend/reader.rkt` 前端选择器；
  `compiler/frontend/program.rkt` 产出可打印 frontend-program 图（模块语言/
  角色、依赖边 `same-world`/`boundary`、按语言前端 core、entry
  language=scheme|rt 与 entry label）；支持 scheme require rt 文件/模块并把
  rt 模块并入 rt world，rt→scheme require 拒绝；scheme driver 与 rt driver
  均已接入统一图、独立 world-artifact 与 section linker（rt 入口走
  `init-desc.entry-world = rt` 分发）。
- scheme 垂直片：`compiler/lang/scheme/`（独立 reader + 默认宏模块 +
  forms/imports/provides/declare/parse/closure/lower；lower 拆为
  state/boundary/prim/control/object/number/hash/symbol/constant/function、
  对象布局常量集中在 objects.rkt）；多 runtime module value/type
  require/provide 投影、冲突/replace、provider-first 拓扑分析、core 合并、
  模块 init/`__scheme-start` 与入口选择已接入（`scheme-modules.md`）；
  `compiler/core/scheme-live-map.rkt` / `scheme-boot.rkt` 与 core/scheme 切面；
  module/define/lambda/if/begin/let/set!/常量/直接/动态调用、closure/box、
  精确整数/bignum、对象/record/hash、一等函数/primitive、`case-lambda`/
  rest/variadic、`apply`/TCO、16B 帧头、溢出/underflow、
  精确槽级 live-map/frame-layout/code-desc/code-map rodata、scheme driver/CLI
  已接入；固定单栈（A/B 可搬移栈块，帧随块搬移）、有界 continuation/prompt/
  marks/winders 与精确 STW semispace copying GC（对象/活动栈 live-map 扫描、
  全局根、有界 snapshot 扫描、forwarding/Cheney）已接通。
- compiler-managed scheme→rt 边界：`core/boundary.rkt` +
  `emit/boundary.rkt`，core `boundary-call` 指令贯穿
  schema/verify/liveness/live-map/materialize/emit；scheme 编译器按 rt
  frame-layout 直接建 rt 帧、写参数槽，经 per-call `boundary-state` 与
  `x22 ctx` 切换/恢复两世界状态，rt 返回到 scheme 调用点 label 恢复世界；
  `boundary-entry` manifest
  （fixnum/boolean/raw/addr/void 转换，leaf/may-gc flags）、`rt-abi-exports`
  生成与校验、rt 源码 `boundary-export` 与 `compile-scheme-source/file
  #:runtime-sources` 接入多世界 core 合并；`boundary-qemu-test.rkt`
  覆盖多参数、fixnum/boolean 转换、递归/闭包/box live 值、重复调用与错误
  manifest 诊断；同时验证 leaf 跳过 live-map 发布、may-gc 写入 live-map、
  scheme 后端在目标不在 code-info 时直接消费外部 `rt-abi-export` 生成边界调用；
  每个调用点在 scheme frame 内分配 raw `boundary-state` 槽并经隐藏尾参数传给 rt；
  rt runtime sources 支持多模块 require，编译器生成 `__init` 由
  `runtime/scheme/world_init.rt` 初始化 `scheme-runtime-state` 与 ctx GC 元数据；
  测试通过 `runtime/scheme/gc.rt` 的 `gc-collect-stack` 连续翻转
  semispace 两次，验证 live closure/box 搬迁后继续可用；alloc slow path 已迁移
  到 `scheme.gc/gc-collect-boundary`（`alloc` 携带函数级 raw
  `alloc-boundary-state` 槽），删除生成 asm 的 `emit/scheme-gc.rkt` 和旧
  `scheme-heap-from/to`/`scheme-current-live-map` boot 变量；默认 scheme 编译带
  rt runtime world，driver 缓存 rt world 产物，rt/scheme 各自产出
  `world-artifact` 后由 `linker.rkt` 按命名 section 组合（artifact 可写文件并由
  `compiler/link.rkt` 离线链接，relaxation 计入 section align）；`init-desc` 以相对偏移
  字表发射，boot 跳 `__init` 调双世界 rt init 后 dispatch entry；
  固定寄存器新增 `x22 ctx`（per-process context 指针），boot 初始化，
  boundary-state+8 经 x22 保存/恢复，边界代码不再直接引用静态 `world-context`
  label。
- 测试：`compiler/tests/` 下 macro / graph / rt / core / legacy / scheme。

尚未接入/未实现：

- `layout-bind` / `bind-rt-entry` 的 driver/link 消费；
- label space 的 module-graph 投影与完整 runtime graph 接入（当前 value/type
  require 投影、拓扑排序与合并 core module 已接入）；
- hole/bss 正式段、完整运行时栈段服务（scheme code-map 已实现精确线性查找，
  二分优化后续）；
- scheme 后续阶段：整栈（非有界）snapshot continuation（当前为有界帧切片）、snapshot
  池化/压缩（不可达回收/free-list 已实现）、多逻辑进程调度、prelude/标准库扩展、error/异常协议、打印/IO/REPL、
  多值/关键字/optional、flonum/ratio/complex、堆扩容/分代/弱引用、
  submodule/动态 require、模块路径 alias 归一、运行时 type-desc/record raw 字段、
  asm module。

## 文档约定

- **唯一真源**：语法看 `rt-syntax.md`；前端数据看 `rt-frontend.md`；后端数据看
  `rt-liveness-regalloc.md` + `rt-spill-plan.md`；ABI 看 `rt-abi.md`；
  inline asm 看 `rt-asm.md`。
- **状态标注**：`已实现` 表示当前 `compiler/` 有对应代码和测试；
  `设计稿` 表示尚未实现；`历史` 表示只作背景参考。
- **待办不混入规范**：尚未实现的行为在"尚未完成/后续"中列出，不在规范描述里
  写成既成事实。
