# compiler-rebuild

Clean rewrite of the compiler.  This tree does not try to be compatible with
`compiler/`; it preserves the design intent while using explicit, printable
data between stages.

设计记录在 `../design-rebuild/`；原 `compiler/` 的文档继续留在 `design/`。

当前工作范围是**宏前端**。rt 语言核心与后端尚未迁移进来。

## Current slice

```text
text
  -> common/reader.rkt          default reader: syntax objects + srcloc
  -> macro/expand-basic.rkt     generic macro expansion
  -> macro/module-expand.rkt    module macro environment
  -> macro/phase-expand.rkt    phase-language expansion / evaluation
  -> macro/expand-program.rkt   on-demand module expansion
  -> macro-program
       syntax                    language-facing expanded syntax
       module-graph              full syntax-level require/provide graph
       macro-graph               macro-relevance projection
       phase-store              opaque transformer / phase-language values
```

模块协议是共享图 + 投影：

```text
require forms
  -> module-graph                完整 require 边，带 form/spec/phase
       -> macro-graph            宏相关投影
       -> (future) value/type/label subgraph

provide forms
  -> module-node 数据，不产生依赖边
```

## 目录

```text
compiler-rebuild/
  common/
    api.rkt              syntax + scope 基础门面
    syntax.rkt           syntax object / srcloc / nil spine
    scope.rkt            scope / hname / key / module-id
    phase.rkt            named phase symbols / phase-name? / phase=?
    reader.rkt           默认 reader（语言 reader 独立）
    diagnostic.rkt       diagnostic 数据
    error.rkt            syntax-exn / raise-diagnostics!
    module-spec.rkt      require/provide 语法解析
    module-graph.rkt     共享 syntax-level require/provide 图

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
    context.rkt              expansion context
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

  lang/rt/
    reader.rkt           rt 独立 reader
    syntax.rkt           rt-syntax host module（cond）

  spec/
    legacy/              旧 binding/interface/spec 参考数据页
    binding/ phase/ head/ reader/   旧参考页

  tests/
    run.rkt              并行 runner（自动发现、最大线程、30s timeout）
    macro/               宏展开 / 宏投影测试
    graph/               module-graph 投影测试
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

宏投影：

```scheme
(macro-graph
  ((macro-edge app lib runtime 3) ...))
```

图不删除、不改写。语言核心以后从同一张 `module-graph` 投影自己的
value/type/label 子图。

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

`module-graph-order` 是通用拓扑排序：provider 在前，`source-order` 用于
稳定 tie-break，`edge-filter` 由 value/type/label consumer 自己提供。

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
racket compiler-rebuild/tests/run.rkt
```

runner 自动发现 `tests/<category>/**/*.rkt`：

- 默认使用全部 CPU 线程
- 每个测试独立 OS 进程
- 每个测试 30 秒超时，超时杀进程组
- 先 `raco make -j N` 预编译
- 不需要命令行参数

## 尚未实现

- rt 语言核心：declare / parse / check / storage / lower
- rt backend：core IR / liveness / regalloc / emit
- value/type/label 的 module-graph 投影与运行时顺序
- scheme consumer、asm module、layout module
