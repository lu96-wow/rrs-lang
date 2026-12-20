# 阅读笔记

`01`–`04` 解释 `compiler/` 的**宏前端**（reader + 宏展开 + 模块协议 + program-expansion）；
`05` 是 `compiler/`（rt 前端 + core 后端 + inline asm）的当前 s-exp 数据形状参考；
`06` 是 `refs/racket` 中 `racket/match` 的源码设计笔记。
宏前端部分的重点是三件事：

1. 整个前端的数据流和阶段边界；
2. 模块依赖图是怎么在展开过程中长出来的，用了什么图算法；
3. scope / binding 的数据结构、解析算法、卫生宏机制。

> 规范文档仍然是 `design/stable/01-syntax.md`、`12-modules.md`、`14-engineering.md`、`15-architecture-map.md`。
> 这里不是规范，而是“按当前代码把架构讲清楚”的阅读笔记；遇到设计文档和实现不一致时，以代码和
> 文档中标注的“当前实现”说明为准。

## 一句话架构

```text
reader
  把文本变成统一的 syntax 对象（每个节点都带 scope 集和 srcloc）
        │
        ▼
frontend/expand-program
  一个“懂 scope、但不懂语言”的宏重写器
  + 一个按 require 边按需展开的模块 DFS
        │
        ▼
program-expansion
  { order, interfaces, expansions, modules, protocol }
        │
        ▼
lang/rt（或其他语言消费者）
  declare → binders → parse → typecheck ...
  scope 在 parse 之后消失
```

宏前端不认识的词：`define-fun`、`let`、`define-var`、`region`、`label` 等语言形式。
它只认识模块协议、宏定义形式、phase-1 的 Scheme 类 core form。语言形式对它是**不透明语法**，
只递归展开子节点，不解释头部。

## 三条主线

| 主线 | 核心问题 | 主要文件 |
|---|---|---|
| 数据主线 | syntax / scope-set / binding / hname 怎么表示 | `common/syntax.rkt`、`common/scope.rkt`、`common/hname.rkt`、`common/key.rkt` |
| 控制主线 | 什么时候调用宏，展开结果怎么保持卫生 | `frontend/expand.rkt`、`frontend/syntax-rules.rkt`、`frontend/syntax-case.rkt` |
| 模块主线 | require/provide 怎么建图，宏导出怎么解析 | `frontend/expand-program.rkt`、`frontend/modules/*` |

## 阅读顺序

1. [`01-macro-frontend-overview.md`](01-macro-frontend-overview.md)
   —— 先建立整体流水线、数据结构和 phase 模型。
2. [`02-module-graph-and-algorithms.md`](02-module-graph-and-algorithms.md)
   —— 模块图、按需 DFS、环检测、拓扑序、require/provide 解析。
3. [`03-scope-and-binding.md`](03-scope-and-binding.md)
   —— scope set、binding table、最大子集解析、卫生宏双重 flip。
4. [`04-walkthrough-and-invariants.md`](04-walkthrough-and-invariants.md)
   —— 用例子走一遍，列不变量、当前实现缺口和调试入口。
5. [`05-compiler-rebuild-sexp.md`](05-compiler-rebuild-sexp.md)
   —— 当前 `compiler` s-exp 数据形状参考：typed AST / storage-plan /
   core IR / 后端中间数据 / inline asm / asm / image，含全链路实例。
6. [`06-racket-match-design.md`](06-racket-match-design.md)
   —— Racket `match` 源码设计：surface syntax → `Pat` IR → `Row` 矩阵 →
   continuation 链编译成核心代码，覆盖 parse / compiler / split-rows / runtime /
   match-expander。

## 代码地图

> `01`–`04` 解释宏前端机制时使用旧目录名 `compiler/frontend/`；当前宏前端文件在
> `compiler/macro/`，rt 前端在 `compiler/lang/rt/`，公共底座在 `compiler/common/`。

| 位置 | 内容 |
|---|---|
| `compiler/common/sexp.rkt` | tagged-list / alist 访问小工具 |
| `compiler/common/syntax.rkt` | `stx`、srcloc、属性、语法树遍历、syntax 构造辅助 |
| `compiler/common/scope.rkt` | scope set、binding table、`resolve`、`datum->syntax`、hname/key |
| `compiler/common/phase.rkt` | 命名 phase 常量与判定 |
| `compiler/common/module-path.rkt` | core 模块路径 s-exp 与 entry-module |
| `compiler/common/protocol-path.rkt` | reader / 宏展开边界的路径规范化 |
| `compiler/common/module-spec.rkt` | require/provide 语法解析与投影 |
| `compiler/common/module-graph.rkt` | 共享 syntax-level require/provide 图 |
| `compiler/common/topo.rkt` | 稳定 provider-first 拓扑排序 |
| `compiler/macro/model.rkt` | `macro-program` / `macro-module` 等数据形状 |
| `compiler/macro/context.rkt` | expansion context、introduction scope、语法构造器 |
| `compiler/macro/expand-basic.rkt` | 通用宏展开、head 分派、transformer 应用 |
| `compiler/macro/module-expand.rkt` | 模块宏环境编排：letrec / require / provide |
| `compiler/macro/expand-program.rkt` | 按需模块 DFS 展开与 `macro-program` 装配 |
| `compiler/macro/phase-*.rkt` | phase 词法环境、求值、展开、prelude、primitives、store |
| `compiler/macro/syntax-pattern.rkt` / `syntax-rules.rkt` / `syntax-case.rkt` / `quasiquote.rkt` | 宏语言 transformer 实现 |
| `compiler/macro/interface.rkt` / `protocol-projection.rkt` | 宏 require/provide 解析与投影 |
| `compiler/lang/rt/reader.rkt` | rt reader 门面（实现在 `reader/`） |
| `compiler/lang/rt/frontend-flow.rkt` | rt 前端 flow：declare/parse/check/optimize/storage/lower |
| `compiler/lang/rt/datum.rkt` | typed AST / place / storage-plan / declarations 门面 |
| `compiler/lang/rt/lower.rkt` | typed AST + storage-plan -> core IR 门面（实现在 `lower/`） |

## 跑测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c macro,graph,rt -j 4

# 单独看前端测试
racket compiler/tests/macro/expansion-test.rkt
racket compiler/tests/macro/projection-test.rkt
racket compiler/tests/graph/module-graph-test.rkt
racket compiler/tests/rt/frontend-test.rkt
```

## 当前后端数据形状

`compiler/` 是重建后的实现，数据契约与旧 `compiler/` 不同。
[`05-compiler-rebuild-sexp.md`](05-compiler-rebuild-sexp.md) 按当前代码列出：

- `macro-program` 顶层形状；
- rt typed AST / place / storage-plan / declarations；
- core IR（指令、操作数、terminator）；
- inline asm 的 typed / pre-RA / final 三种形状；
- cfg / live-info / ra-problem / allocation / spill-map / frame-layout；
- asm item / raw / image / diagnostic。

---

前端相关测试分别覆盖：

- `macro/expansion-test.rkt`：宏在任意语言形式中展开、phase-language 求值、卫生性、协议形式不泄漏；
- `macro/projection-test.rkt`：provider 先展开、宏生成的 require、only-in/rename/prefix、宏环；
- `graph/module-graph-test.rkt`：共享 module graph、拓扑顺序、宏图投影；
- `rt/frontend-test.rkt`：rt declare/parse/check/storage/lower 与类型、place、asm、聚合。
