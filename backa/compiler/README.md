# compiler

RISC-V compiler, macro frontend, rt frontend, and core backend.  Every stage
boundary exchanges printable s-exp data.

设计记录在 `../design/`。

当前工作范围是**宏前端 + rt 后端垂直片 + rt 前端 v1 + scheme v1 垂直片**。
rt 前端 `declare / parse / check / storage / lower` 已实现为纯 s-exp pass
（`lang/rt/frontend.rkt`），支持 `char/string/bytes` literal、顺序 `let`、
block `define-var`、struct/place、asm；多模块 value/type require 投影与
模块顺序已接入（`lang/rt/imports.rkt` + `lang/rt/program.rkt`），顶层 driver
把各模块 core IR 合并后接入 flat image：`compiler/driver.rkt` /
`compiler/main.rkt`。

scheme v1 垂直片（`lang/scheme/` + core scheme 切面）已可把多模块 `.scm` /
混合 scheme+rt 程序编译为 flat image：独立 scheme reader（quote + 默认宏模块）、
declare/parse/closure/lower（module/define/lambda/if/begin/let/set!/常量/
直接/动态调用、flat closure/box、精确整数/bignum、对象/record/hash、
`case-lambda`/variadic lambda/define fixed/rest arity dispatch/rest list 构造与
`apply`/`app-list`、一等函数/primitive 与 TCO）、16B scheme 帧头、固定单栈（A/B
可搬移栈块，Chez copy_stack 模型，帧随块移动）/溢出停机、精确槽级
live-map/frame-layout/code-desc/code-map rodata；双 semispace 精确 GC
（closure/box/prompt/winder/mark、对象/record/hash、活动栈搬移与槽更新、全局根、
有界快照扫描、forwarding/Cheney）已接入；CLI 为 `compiler/scheme-main.rkt`。
统一前端首片（独立 rt/scheme 后端 reader + 前端 reader 选择器 +
frontend-program 图 + entry language/label 选择）已接入，scheme/rt driver
均使用统一图分析与独立 world-artifact/linker；
compiler-managed scheme→rt direct boundary（`boundary-call`、per-call
`boundary-state`、`rt-abi-export`、`x22 ctx`、rt GC alloc slow path）已接入；
world-artifact/section-table linker、world artifact 文件序列化/独立
`compiler/link.rkt` CLI、section-aware relaxation、raw `init-desc` 与编译器
生成 `__init` + rt 双世界 init/entry dispatch 已接入；固定单栈（可搬移帧）与
栈溢出诊断已接入；有界帧切片 continuation capture/resume/abort、composable/call-cc/call-ec、winders 转移与 snapshot arena 已实现。

## Current slice

```text
text
  -> lang/rt/reader.rkt         rt reader: surface -> core s-exp syntax + module paths
  -> macro/expand-basic.rkt     generic macro expansion
  -> macro/module-expand.rkt    module macro environment
  -> macro/phase-expand.rkt    phase-language expansion / evaluation
  -> macro/expand-program.rkt   on-demand module expansion
  -> macro-program
       syntax                    language-facing expanded syntax
       module-graph              full syntax-level require/provide graph
       macro-graph               macro expansion-relevance projection
       phase-store              opaque transformer / phase-language values
```

后端垂直片（当前消费手写 core IR）：

```text
core IR
  -> cfg
  -> liveness                 block live-in/out + call-live
  -> interference             ra-problem（显式邻接表 + 代价 + mov hint）
  -> allocate                 colors + spilled（forced call-live 不参与着色）
  -> spill-slots              spill-map（同类型非干涉槽复用 + const remat）
  -> materialize              final core IR（无 vreg）
  -> frame                    frame-layout（统一 raw 槽 / param / spill offsets）
  -> emit                     asm s-exp（call 展开、返回序列、load/store、raw asm）
  -> image                    asm/data -> riscv-api/core-flow -> build -> flat image
  -> QEMU（boot 打印 OK）

inline asm 切面：

```text
(asm bind fixed effects instrs)
  -> lower        in/out/inout 复用变量 vreg；temp 新 vreg；asm-check -> reads/writes
  -> verify       bind/fixed/effects/方向/raw 校验；重算 reads/writes 对比
  -> liveness     instr-reads/writes 直接来自 asm 字段
  -> interference asm all-vregs clique + fixed precoloring
  -> allocate     通用 simplify/select；fixed 不参与 spill
  -> materialize  asm-name -> preg；spilled asm vreg -> scratch load/store
  -> emit         final asm -> raw native item
  -> image        raw 透传 upstream
```
```

模块协议是共享图 + 投影：

```text
require forms
  -> module-graph                完整 require 边，带 form/spec/phase
       -> macro-graph            宏展开相关性投影
       -> (consumer-owned) value/type projection；label 投影后续

provide forms
  -> module-node 数据，不产生依赖边
```

## 目录

```text
compiler/
  flow/
    flow.rkt             编译流引擎：stage 依赖/产出声明、数据 alist、诊断短路、flow-result
    api.rkt              flow 门面

  common/
    api.rkt              公共基础门面
    sexp.rkt             tagged list / alist helper
    syntax.rkt           syntax object / srcloc / nil spine / syntax-head-symbol
    scope.rkt            scope / scope-set / hname / key / module-id / binding table
    phase.rkt            named phase symbols / phase-name? / phase=?
    module-path.rkt      核心模块路径 s-exp 表示与判定
    protocol-path.rkt    reader / 宏展开边界：协议形式路径规范化与文件路径转换
    diagnostic.rkt       diagnostic 数据与输出
    compiler-site.rkt    编译期源码位置记录
    error.rkt            syntax-exn / raise-diagnostics! 边界
    module-spec.rkt      require/provide 语法解析
    module-graph.rkt     共享 syntax-level require/provide 图
    topo.rkt             确定性拓扑排序

  macro/
    api.rkt                  宏前端门面
    model.rkt                macro-program / macro-module / macro-* 数据
    graph.rkt                macro-graph / macro-edge / 依赖顺序
    binding.rkt              macro-def-req / macro-binding / 身份分配
    interface.rkt            macro import/export 解析
    protocol-projection.rkt  macro require/provide 投影
    module-graph-view.rkt    module-graph -> macro-graph 投影
    accessors.rkt            macro-program / macro-module 访问器
    expand.rkt               展开 facade
    expand-basic.rkt         通用宏展开 / head / transformer 应用
    expand-program.rkt       按需展开模块，维护 module-graph，产出 macro-program
    module-expand.rkt        module macro env 编排 / letrec / require / provide
    module-env.rkt           宏环境 pure key/identity helpers
    module-phase.rkt         begin-for-syntax 定义解析
    module-output.rkt        macro-module / protocol / interface 装配
    context.rkt              expansion context / syntax 构造 helper
    head.rkt                 head 分类
    initial-binding.rkt      宏语言初始 binding 数据
    initial-env.rkt          宏语言初始环境
    host-module.rkt          Racket 宿主宏模块
    phase-store.rkt          transformer / phase-language value opaque store
    phase-env.rkt            phase 词法环境
    phase-eval.rkt           phase 求值
    phase-expand.rkt         phase 宏语言展开
    phase-prelude.rkt        phase prelude
    phase-prims.rkt          phase primitives
    syntax-pattern.rkt       pattern helpers
    syntax-rules.rkt         syntax-rules
    syntax-case.rkt          syntax-case / with-syntax
    quasiquote.rkt           quasiquote

  lang/scheme/
    api.rkt                  scheme 语言门面
    reader.rkt               scheme 后端 reader 入口（独立实现）
    reader/
      error.rkt              scheme reader 诊断异常
      syntax.rkt             scheme reader syntax 构造 / `#%...` head
      datum.rkt              独立 scheme datum reader（支持 quote/quasiquote）
      module.rkt             scheme module/shorthand/scheme 默认语法/路径规范化
      loader.rkt             scheme 文件/字符串/程序加载与依赖遍历
    datum.rkt                declarations / raw AST / analysis 数据形状
    names.rkt                绑定 payload / tagged immediate / 原语表与 arity spec
    forms.rkt                顶层 form 规范化（begin/replace/有效定义）
    imports.rkt              value/type require 投影 -> scheme-imports
    provides.rkt             value/type provide 投影 -> scheme-export-decl
    declare.rkt              macro-module -> scheme-declarations（安装 imports/letrec/exports）
    parse.rkt                declarations -> raw scheme-module（名字解析成 key）
    closure.rkt              自由变量 / 捕获+修改 -> boxed? 与 closure 表
    objects.rkt              对象 type code / header / 控制对象尺寸与字段偏移
    lower.rkt                raw AST -> core-module 编排（表达式/函数/模块/
                             每模块 #%module-init/__scheme-start）
    lower/state.rkt           lstate/slot/block/safepoint/alloc/env helper
    lower/boundary.rkt       boundary import 参数/结果转换与 boundary-call lowering
    lower/expr.rkt           expression/let/beta/closures/app/primitive dispatch
    lower/function.rkt       module/closure/case-clause function bodies
    lower/constant.rkt       constant collection + GC-safe materialization
    lower/prim.rkt           eq?/not/box/apply 等核心原语
    lower/symbol.rkt         symbol interning + symbol primitives
    lower/object.rkt         pairs/vectors/strings/bytes/records + runtime call bridge
    lower/number.rkt         fixnum/bignum arithmetic + numeric predicates
    lower/hash.rkt           hash table constructors/operations
    lower/control.rkt        prompt/abort/composable/call-cc/call-ec、marks/winders 与控制转移
    frontend.rkt             analyze/compile-scheme-module
    program.rkt              多 runtime module 拓扑分析/import 投影/core 合并/
                             __scheme-start/entry
  frontend/
    program.rkt              统一 frontend-program 图：模块语言/角色/依赖边界、
                             各语言前端 core、entry(scheme|rt) 选择
    reader.rkt               前端 reader 选择器：按 header 选择 rt/scheme reader
  lang/rt/
    api.rkt                  rt 语言门面
    reader.rkt               rt 后端 reader 入口（独立实现）
    reader/
      error.rkt              rt reader 诊断异常
      syntax.rkt             rt reader syntax 构造 / `#%...` head
      datum.rkt              独立 rt datum reader（拒绝 quote）
      module.rkt             rt module/shorthand/rt 默认语法/路径规范化
      loader.rkt             rt 文件/字符串/程序加载与依赖遍历
    declare.rkt              rt declaration pass 门面
    declare/
      forms.rkt              module form 分类、规范化、类型依赖扫描
      types.rkt              type 表达式与 struct/layout-struct 解析
      provides.rkt           provide 投影与 entry function 发现
    parse.rkt                rt parser 门面
    parse/
      context.rkt            parse context、类型查找、名字解析
      module.rkt             module form 与函数体
      expr.rkt               expression / block / let / place
      asm.rkt                行内 asm
    check.rkt                rt check 门面
    check/
      state.rkt              type variable、checker context、声明索引
      unify.rkt              unify / join / expect / final resolve
      expr.rkt               expression / place / asm 检查
      prim.rkt               primitive 类型规则与转换检查
      finalize.rkt           typed AST finalize 与 literal range 检查
      error.rkt              共享 checker failure macro
    optimize.rkt             rt optimize 门面
    optimize/
      fold.rkt               纯常量原语折叠
      expr.rkt               expression 遍历与不可变 let 常量传播
      pass.rkt               module-level optimize pass
    storage.rkt              typed module -> storage-plan
    lower.rkt                rt lower 门面
    lower/
      state.rkt              lctx/lstate、plan 绑定、指令发射、块/vreg 裁剪
      expr.rkt               expression / place / 控制流 / call
      prim.rkt               primitive lowering
      asm.rkt                行内 asm lowering
      module.rkt             function/module 入口与 global initializer
    datum.rkt                rt 前端数据门面
    datum/
      ast.rkt                typed function / typed AST / binding
      place.rkt              place 数据形状
      storage-plan.rkt       storage-plan 数据形状
      declarations.rkt        declarations / imports / struct decl
    imports.rkt              value/type require 投影
    program.rkt              多模块 runtime 顺序、逐模块分析、core-module 合并
    frontend.rkt             单模块便捷 API facade
    frontend-flow.rkt        rt 前端 flow 编排
    syntax.rkt               legacy rt-syntax host module（兼容测试）
    literal.rkt              `#%...` literal 求值
    prim.rkt                 primitive arity 表
    types.rkt                rt 前端类型 / check core / lower projection / layout
    names.rkt                names / binding payload / field key
    errors.rkt               rt pass 诊断异常边界

  core/
    README.md            后端主干流/数据契约/文件结构
    api.rkt              后端门面
    bitset.rkt           s-exp bitset（活集/邻接）
    types.rkt            rt 类型 s-exp + size/align + raw/val/allocatable 分类
    ir.rkt               core IR / operand 构造器与访问器
    schema.rkt           指令操作数角色表（liveness/verify/materialize 共用）
    cfg.rkt              dense block id / succ / pred / rpo / depth / positions
    liveness.rkt         块 use/def + worklist + barrier-sites/call-live/dead-pure + 反向 fold
    dce.rkt              dead-pure 指令不动点清理
    weights.rkt          ref/save/move 权重（纯 s-exp）
    interference.rkt     defs × (live-after ∪ defs) -> ra-problem
    allocate.rkt         simplify/select + move-hint -> allocation
    spill.rkt            spill-map / 参数槽 home / size-class+move 槽复用 / remat
    spill-plan.rkt       跨 barrier、跨线性 block 的寄存器段计划
    materialize.rkt      按操作数角色重写，按 spill-plan 插 load/store，输出 final IR
    frame.rkt            frame-layout / frame-map（统一 raw 槽，无 GC layout）
    asm.rkt              asm s-exp：label / insn / sym / raw
    asm-analysis.rkt     inline asm：instruction-effects、方向/effects/fixed 校验
    emit.rkt             final IR -> asm 门面；指令 dispatch 与 module 装配
    emit/
      memory.rkt         address / load / store / lea / value operands / byte copy
      ops.rkt            binop / cmp / norm / const / mov / global
      call.rkt           call / tailcall / stack check / overflow / return
      data.rkt           image 数据项（u64 / word / label / base-relative pointer）
      scheme.rkt         scheme alloc（rt GC 慢路径）/ continuation ops / trap helper
      scheme-app.rkt     scheme 动态 app / app-list（apply）发射
      boundary.rkt       compiler-managed scheme→rt boundary 发射
      scheme-data.rkt    scheme frame-layout / live-map / code-desc / case-desc / rodata
    riscv-api.rkt        RISC-V 后端的唯一导入点（refs 路径）
    image.rkt            asm/data -> core-flow -> build -> flat image（旧二段入口）
    world.rkt            printable section / world-artifact 数据形状
    linker.rkt           section 表校验 + 多段 image 组合
    world-init.rkt       编译器生成 `__init` + raw `init-desc`
    boot.rkt             固定 boot：初始化 seg/slim/sfp/seg-arena、假调用帧、UART OK
    boundary.rkt         scheme↔rt boundary manifest / 偏移 / rt-abi-export / init-desc 偏移
    scheme-layout.rkt   scheme code-desc/case-desc/app-args/closure 布局常量
    scheme-live-map.rkt  scheme 槽级 liveness + per-point live-map/code-desc
    scheme-boot.rkt      最小 scheme boot（读 init-desc 跳 __init）+ boot-owned data sections
    backend-flow.rkt     后端 flow：单函数 stages + 模块 stages 的数据依赖编排
    pipeline.rkt         legacy 结果视图 facade：run-backend / run-module-backend
    registers.rkt        ABI 角色名 / 候选寄存器 / spill scratch / emitter scratch
    verify.rkt           core/final IR 校验，返回 diagnostic

  spec/
    legacy/              旧 binding/interface/spec 参考数据页
    binding/ phase/ head/ reader/   旧参考页

  tests/
    run.rkt              并行 runner（自动发现、--list、-c/-j/-t）
    macro/               宏展开 / 宏投影测试
    graph/               module-graph 投影测试
    core/                后端垂直片：bitset/cfg/liveness/RA/spill/materialize/frame/emit/image/asm
    rt/                  rt 前端 / typed AST / storage-plan / lower 测试
    scheme/              scheme 前端 golden + 后端/QEMU 垂直片测试
    driver/              driver 测试
    common/              公共层测试
    flow/                flow 测试
    legacy/              旧参考页 golden
```

## 宏前端边界

宏前端只回答：

```text
哪些名字是宏
宏展开成什么
宏依赖谁、展开顺序是什么
展开后的 syntax 是什么
```

不回答：

```text
value/type/label 的 binding identity
语言 module interface
值类型、函数签名、storage
运行时依赖图
layout-bind / bind-rt-entry
语言属性/attribute
```

`require` / `provide` / `replace` / `layout-bind` / `bind-rt-entry` 原形式保留在
language-facing syntax 中，交给语言核心。纯宏定义（`define-syntax` /
`#%define-syntaxes` / `begin-for-syntax`）只影响宏环境，不进入 language-facing
syntax。

phase 是**命名 symbol**，不是整数，也没有全局顺序。协议里显式写目标 phase：

```scheme
(require (for-phase syntax lib))
(provide (for-phase syntax x))
```

`for-syntax` 只是 `(for-phase syntax ...)` 的糖，不是 `phase+1`。跨模块
phase-language value 导入后进入 importer 的 phase frame，并通过 `phase-store`
以 provider hname 传递。

## 模块协议

共享图：

```scheme
(module-graph
  (source-order (app lib util))
  (nodes
    ((app (module-node app rt <require-forms> <provide-forms>))
     ...))
  (require-edges
    ((require-edge app lib <require-form> <require-spec>
                   runtime source #f <form-index>)
     ...)))
```

宏展开相关性投影：

```scheme
(macro-graph
  ((macro-edge app lib runtime 3) ...))
```

`macro-graph` 只表示“该 require 语法上可能引入宏”，用于决定 provider 是否
需要先展开和生成展开依赖顺序；实际解析出的宏导入/导出在各 `macro-module`
的 protocol/interface 中。`module-graph` 的边两端一定是节点：按需加载的
value-only 依赖和 host module 都会登记 node；host module 不进
`macro-program.source-order`。

`macro-program` 同时记录实际按需 DFS 的 `expansion-order`；`program-expand-order`
返回它就是实际展开完成顺序。`module-graph-order` / `macro-graph-order` 共用
`common/topo.rkt` 的稳定 DFS 后序拓扑排序（provider 在前，环报完整路径）。

共享查询包括：

```scheme
(module-graph-node g path)
(module-graph-has-node? g path)
(module-graph-dependencies g path [phase])
(module-graph-providers g path [phase])
(module-graph-require-edges/from g path)
(module-graph-require-edges/to g path)
(module-graph-require-edges/phase g phase)
(module-graph-order g [source-order] #:edge-filter filter)
```

`module-graph-order` 是通用拓扑排序：provider 在前，`source-order` 决定
遍历起点、edge 插入顺序决定相邻依赖顺序，`edge-filter` 由 value/type/label
consumer 自己提供。

## 设计不变量

1. 宏前端输出不含 value/type/label 的 binding identity。
2. 宏前端输出不含语言 module interface、导出类型、函数签名。
3. `macro-binding` 只有 transformer / phase-value，没有 `space` 字段。
4. `require` / `provide` 是同一 surface form 的独立投影；不重写 surface form。
5. 裸名字不是宏就不进入宏投影；显式 `(macro x)` 缺失才报错。
6. `module-graph` 是完整的、只读的；`macro-graph` 是投影，不是删减后的整图。
7. `phase-store` 是唯一的 opaque 边；transformer / phase-language value 不在可打印数据里。
8. 模块内名字是 letrec；名字冲突默认报错，显式 `replace` 才能替换。
9. `hname` 是唯一绑定身份；spelling 只用于显示、导出名和诊断。
10. phase 是命名 symbol；没有全局 phase 顺序、`phase-max` 或隐式后继。
11. `for-phase` 显式命名目标 phase；`for-syntax` 只是 syntax phase 的糖。
12. 阶段间只传纯数据；诊断是数据，只在边界抛异常。

## 跑

```sh
# 单入口编译：.rt -> flat image（默认输出同名 .bin，可 -o 指定）
racket compiler/main.rkt path.rt -o out.bin

# 也可查看 core IR / asm s-exp
racket compiler/main.rkt path.rt --core
racket compiler/main.rkt path.rt --asm

# 全量测试
racket compiler/tests/run.rkt
```

runner 自动发现 `tests/<category>/**/*.rkt`：

- 默认使用全部 CPU 线程
- 每个测试独立 OS 进程
- 每个测试默认 300 秒超时，超时杀进程组
- 先 `raco make -j N` 预编译
- 不需要命令行参数

## 尚未实现

- `layout-bind` / `bind-rt-entry` 的 driver/link 消费；label space 的
  module-graph 投影
- hole/bss 正式段、完整运行时栈段服务（scheme code-map 精确线性查找已实现，
  二分优化后续）
- scheme 后续：整栈 snapshot continuation（当前为有界帧切片）、snapshot
  池化/压缩（不可达回收/free-list 已实现）、多逻辑进程调度、prelude/标准库扩展、error/异常协议、
  打印/IO/REPL、多值/关键字/optional、flonum/ratio/complex、堆扩容/分代/
  弱引用、submodule/动态 require、模块路径 alias 归一、asm module
