# lang — RISC-V 编译器与运行时

RISC-V 编译器项目。当前实现位于 `compiler/`，设计文档在 `design/`；旧设计/实现
资料归档在 `history-log/`，只作背景参考。

## 编译流水线

```text
源码 .rt
  -> lang/rt/reader/          lexer / datum / module / loader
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
- ✔ scheme v1 垂直片（`compiler/lang/scheme/` + core scheme 切面）：reader
  quote policy、默认 prelude 宏模块、declare/parse/lower 单模块子集、16B
  帧头 call/return/overflow/underflow、closure/box/动态 `#%app`、精确槽级
  live-map/frame-layout/code-desc/code-map rodata、`compiler/scheme-main.rkt`
  CLI 与 QEMU smoke（bump allocator，GC 尚未实现）。
- ✘ `layout-bind`/`bind-rt-entry` 的 driver/link 消费、label space module-graph 投影。
- ✘ code-map、hole/bss 正式段、完整运行时栈段服务。
- ✘ scheme GC/更多堆对象类型/continuation/marks/winders/REPL（设计稿见
  `design/scheme-*.md`，core IR 契约见 `design/scheme-core-ir.md`）。

## 跑

编译报错默认显示错误类型和用户源码位置；加 `--debug-errors` 附加编译器自身
源码位置用于调试，规范见 `design/diagnostics.md`。

```sh
# 全量测试：自动发现、raco make 预编译、多进程并行、每测试 30s 超时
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
```

`tests/syntax/` 是按 `design/rt-syntax.md` 组织的完整语法与负例，运行约定见
`tests/syntax/README.md`。

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、
`riscv-help`、`tools/instruction-effects`）。只有 `compiler/core/riscv-api.rkt`
直接依赖它。
