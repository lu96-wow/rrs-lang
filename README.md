# lang — RISC-V 编译器与运行时

RISC-V 编译器项目。当前实现位于 `compiler/`，设计文档在 `design/`；旧设计/实现
资料归档在 `history-log/`，只作背景参考。

## 编译流水线

```text
源码 .rt
  -> lang/{rt,scheme}/reader/  两个独立后端 reader（词法/datum/module/loader）
     frontend/reader.rkt       前端 reader 选择器：按 header 选择 rt/scheme reader
  -> macro/                   reader syntax -> macro-program
  -> lang/rt/frontend-flow    declare -> parse -> check -> optimize -> storage -> lower
  -> core/                    verify/dce/cfg/liveness/weights/interference/allocate
                              -> spill -> spill-plan -> materialize -> frame -> emit
  -> core/{relax,asm-upstream,image} -> flat image
  -> QEMU / 硬件
```

所有阶段之间只交换可打印 s-exp 数据；pass 是纯函数，诊断是数据，只有 driver/CLI
边界把诊断转成异常。

## 目录

```text
compiler/
  common/      无阶段语义的底座：sexp/syntax/scope/phase/module-path/protocol-path/
               module-spec/module-graph/topo/diagnostic/compiler-site/error
  macro/       宏前端：model/binding/interface/graph/expand/expand-program/
               module-expand/phase-*/
  lang/rt/     rt 语言前端
    reader/    lexer / read-datum / module 规范化 / 文件依赖加载
    declare/   form 分类、类型语法与 struct layout、provide 解析
    parse/     context / module / expr / asm
    check/     state / unify / expr / finalize
    optimize/  constant fold / let 常量传播 / module pass
    lower/     state / expr / asm / module
    datum/     typed AST / place / storage-plan / declarations
  core/        rt 后端：IR/schema/cfg/liveness/interference/allocate/spill/
               spill-plan/materialize/frame/emit/{memory,ops,call}/verify/
               asm/asm-analysis/relax/asm-upstream/image/boot
  flow/        编译流管理层：stage 依赖/产出、数据切片、诊断短路
  driver.rkt / main.rkt   顶层 driver 与 CLI
  spec/        旧参考数据页/legacy golden
  tests/       编译器开发测试（自动发现、并行 runner）

design/        当前设计文档（入口见 design/README.md）
human-read/    架构与代码阅读笔记
history-log/   旧设计归档
runtime/       用 rt 写的运行时库（随每次编译走完整前端）
examples/      可运行样例
lang-lib/      语言默认语法模块（如 rt-default-syntax.rt）
tests/         完整 rt 语法 conformance / 负例（tests/syntax/）
refs/          本机参考资料（不入库）
```

## 当前状态

- ✔ 宏前端：reader/syntax/scope/hygiene、宏展开、命名 phase、`macro-program` +
  共享 `module-graph`/`macro-graph` 投影。
- ✔ rt 前端：`declare` / `parse` / `check` / `optimize` / `storage` / `lower`
  纯 s-exp pass；多模块 value/type require 投影、拓扑顺序与 core module 合并。
- ✔ 标量/控制流/调用/global/place/顺序 `let`/block `define-var`/char/string/bytes/
  inline asm/tailcall lowering。
- ✔ 值聚合：`struct`/`layout-struct`/`array`/`vector` 的构造、读写、整体赋值、
  按值传参、hidden sret 返回、聚合 global init（`#%image-init`）。
- ✔ 后端：verify/dce/cfg/liveness/weights/interference/allocate/spill/spill-plan/
  materialize/frame/emit/relax/image；3 字帧头、分段栈栈检查/overflow/underflow、
  tailcall、inline asm（fixed-reg/clique/spill scratch/raw item）。
- ✔ 默认语法模块 `lang-lib/rt-default-syntax.rt`：`cond`/`when`/`unless`；
  reader 自动注入并解析依赖文件。
- ✔ `racket compiler/tests/run.rkt` 并行测试与 QEMU smoke 测试。
- ✔ 统一前端首片：两个独立后端 reader（`lang/rt/reader/` 与
  `lang/scheme/reader/`，各自完整实现词法/datum/syntax/module/loader，无共享
  reader 核心或语言策略参数）＋前端 reader 选择器 `frontend/reader.rkt`
  （按 module header 的 `rt`/`scheme` 简写或 `(module ... <lang> ...)` 选择
  reader，文件扩展名不决定语言）；共享宏展开后由
  `compiler/frontend/program.rkt` 产出可打印 `frontend-program` 图（模块
  语言/角色/依赖、各语言 core、entry 路径/语言/label），入口可在图中选择
  `scheme` 或 `rt`；支持 scheme 通过 require 依赖 rt 文件/模块（boundary 边，
  rt 类型不进入 scheme 作用域，rt 模块并入 rt world），拒绝 rt→scheme
  require；scheme driver 已接入统一图分析；scheme 多 runtime module value
  require/provide 投影、provider-first 拓扑分析、冲突/replace、core 合并、
  模块 init/`__scheme-start` 与 entry 选择已实现（见
  `design/scheme-modules.md`）；rt 入口镜像 driver 接线后续补齐。
- ✔ scheme v1 垂直片（`compiler/lang/scheme/` + core scheme 切面）：reader
  quote policy、默认宏模块、declare/parse/closure/lower（拆分为 state/
  boundary/prim/control 子模块）单模块子集、16B 帧头 call/return/overflow/
  underflow、closure/box/动态 `#%app`、精确槽级 live-map/frame-layout/
  code-desc/code-map rodata、独立不移动栈段 arena + 双 semispace 精确 copying
  GC（closure/box/prompt/winder/mark 对象扫描、栈/全局根/冻结快照扫描）、
  prompt/winder/mark 正常路径与 control globals、`compiler/scheme-main.rkt`
  CLI 与 QEMU smoke；每模块 `(<path> #%module-init)` 按源码顺序初始化任意
  非字面量 globals（global 槽初值为 `undefined` immediate，初始化期 GC-safe），
  `__scheme-start` 按 provider-first 调用模块 init 后尾调用用户 entry，作为
  `init-desc.scheme-entry`。
- ✔ scheme v1 compiler-managed scheme→rt 边界：core 新增 `boundary-call`
  （schema/verify/liveness/live-map/emit），scheme 编译器按 rt
  frame-layout 直接建 rt 帧并写参数槽，每次调用在 caller frame 的 64B
  `boundary-state` 中保存 live-map/ctx/saved scheme 状态并通过隐藏尾参数传 rt，
  经 `x22 ctx` 切换/恢复两世界 `x23..x27`，rt 返回到 scheme 调用点 label 恢复
  世界；不再使用
  `boundary-args`/运行期 entry-desc trampoline；`boundary-entry` manifest
  （`fixnum`/`boolean`/`raw`/`addr`/`void` 转换 + leaf/may-gc flags）、
  `rt-abi-export` 可打印元数据生成与 manifest 校验、leaf/may-gc? flag
  代码生成特化、**per-call-site `boundary-state` raw frame slot**（隐藏尾参数
  传 rt 入口；无全局 live-map 写入）、scheme 后端直接消费外部
  `rt-abi-export`（不再要求目标在 scheme module code-info 中）、`%rt-call` 与
  `compile-scheme-source/file` 的 `#:runtime-sources`/`#:boundaries` 已接入；
  rt runtime sources 支持多模块 require 编译（`analyze-rt-runtime-program`），
  boot 初始化 `scheme-runtime-state`/ctx GC 元数据；QEMU 测试通过
  `runtime/scheme/gc.rt` 的真实 `gc-collect-stack` 完成两次 semispace GC，验证
  live closure/box 经 hidden `boundary-state` 往返搬迁后仍可用；
- ✔ alloc slow path 已迁到 rt GC：`alloc` IR 携带函数级 raw
  `alloc-boundary-state` 槽，slow path 通过 `boundary-call` 调用
  `scheme.gc/gc-collect-boundary`；删除生成 asm 的 `emit/scheme-gc.rkt` 及旧
  `scheme-heap-from/to`/`scheme-current-live-map` boot 变量；scheme 编译默认带
  rt runtime world，driver 缓存 rt world 产物并分开 emit rt/scheme 后合并
  asm/data items；引入固定角色 `x22 ctx`（per-process context 指针），boot
  初始化，boundary-state+8 保存/恢复 x22，boundary 代码不再引用静态
  `world-context` label。
- ✔ 独立 world-artifact / section 表 linker / 双世界 `__init`：rt 与 scheme
  分别产出 printable `world-artifact`（共 14 个命名 section：boot / rt-text /
  scheme-text / scheme-data / scheme-rodata / boundary-rodata / stack / heap /
  world-context / rt-stack / rt-arena 等）；`linker.rkt` 校验 section 表、
  连续放置 code sections、独立放置 data sections 并生成命名段 image；`init-desc`
  以标签相对偏移放在 `boundary-rodata`，boot 只读 `init-desc` 并对齐最小 rt
  固定寄存器后跳编译器生成的 `__init`；`__init` 走普通 rt ABI 调用
  `runtime/scheme/world_init.rt` 的 `rt-world-init`/`scheme-world-init`，再由
  `init-desc` dispatch 到 scheme/rt entry（QEMU 测试覆盖）；world-artifact
  支持文件序列化/读回校验，`compiler/link.rkt` 可读取独立 `.world` 文件并
  组合 image；relaxation 已按 section align/start 计算跨 section 距离。
- ✘ `layout-bind`/`bind-rt-entry` 的 driver/link 消费、label space module-graph 投影。
- ✘ code-map、hole/bss 正式段、完整运行时栈段服务。
- ✘ scheme 后续：固定单栈与整栈 snapshot continuation、完整
  capture/resume/abort 语义、多逻辑进程调度、更多堆对象类型/prelude/REPL
  （当前 scheme 世界仍用分段栈 arena；边界/init/段契约见
  `design/scheme-rt-boundary.md` / `scheme-v1.md`）。

## 跑

编译报错默认显示错误类型和用户源码位置；加 `--debug-errors` 附加编译器自身
源码位置用于调试，规范见 `design/diagnostics.md`。

```sh
# 全量测试：自动发现、raco make 预编译、多进程并行、每测试 60s 超时
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c core,rt -j 4

# 单入口编译：.rt -> flat image（依赖由 require 自动加载）
racket compiler/main.rkt examples/rt/app.rt -o /tmp/app.bin
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel /tmp/app.bin

# 查看 core IR / asm
racket compiler/main.rkt path.rt --core
racket compiler/main.rkt path.rt --asm

# scheme v1 单模块垂直片：.scm -> flat image
racket compiler/scheme-main.rkt path.scm -o /tmp/app.bin
racket compiler/scheme-main.rkt path.scm --core
racket compiler/scheme-main.rkt path.scm --asm

# 独立 world artifact 落盘 + standalone linker -> flat image
racket compiler/scheme-main.rkt path.scm --emit-worlds /tmp/worlds
racket compiler/link.rkt /tmp/worlds/scheme.world /tmp/worlds/rt.world -o /tmp/app.bin
```

`tests/syntax/` 是按 `design/rt-syntax.md` 组织的完整语法与负例，运行约定见
`tests/syntax/README.md`。

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、
`riscv-help`、`tools/instruction-effects`）。只有 `compiler/core/riscv-api.rkt`
直接依赖它。
