# rebuild/rt/compiler/macro

rt 与 scheme 共用的宏前端。它负责 syntax/scope/hygiene/phase、宏展开、
`require`/`provide` 的 macro/phase 投影，以及共享模块图；不处理语言的
value/type/label 语义。

## 流水线

```text
normalized module syntax
  -> expand-program        注册模块、加载依赖、构建 module-graph、按需展开宏依赖
  -> expand-module         模块 letrec 预绑定、body 宏展开、协议处理
  -> expand-generic        runtime phase：只展开宏头，语言形式保持 opaque
  -> expand-phase          syntax phase：展开 phase code 及其宏
  -> macro-program         source-order/expansion-order/modules/graph/phase-store
```

## 关键模块

- `common/syntax.rkt`、`common/scope.rkt`（由 `common` 提供）：可打印 datum syntax
  对象、scope-set、binding/hname、`scope-world`；
- `model.rkt`：`macro-program` / `macro-module` / `macro-def` / `macro-binding` /
  `macro-interface` 等可打印数据形状；
- `expand-program.rkt`：多模块注册、按需 loader、require 边记录、macro require
  cycle 检测、`macro-program` 合成；
- `module-expand.rkt`：模块 scope/phase frame、module letrec、宏/phase/协议展开；
- `expand-basic.rkt`：runtime phase 宏展开、generic head 展开、引入作用域翻转、
  transformer 调用与 hygiene；
- `phase-expand.rkt` / `phase-eval.rkt` / `phase-prims.rkt` / `phase-env.rkt`：
  syntax phase 展开与宿主 Racket 解释执行；
- `syntax-rules.rkt` / `syntax-case.rkt` / `syntax-pattern.rkt` / `quasiquote.rkt`：
  宿主侧实现的 transformer；
- `initial-env.rkt`、`initial-binding.rkt`、`phase-prelude.rkt`、`host-module.rkt`：
  初始 phase 环境、core/primitive/prelude 绑定与 host module；
- `interface.rkt`、`protocol-projection.rkt`、`binding.rkt`、`phase-store.rkt`：
  macro interface、require/provide 投影、冲突/replace、显式 phase store；
- `graph.rkt`、`module-graph-view.rkt`：`module-graph` 的宏相关投影与
  `macro-graph`；
- `context.rkt`：`ectx`、当前展开上下文、引入作用域辅助。

## phase 解释架构

phase 1 代码不编译到目标代码，而由宿主 Racket 作为解释执行层：

- `phase-expand.rkt` 把 phase 代码展开到小型 core
  （`#%define-values` / `#%letrec-values` / `lambda` / `if` / `begin` /
  `set!` / `quote` / `quote-syntax` / `syntax-rules`）；
- `phase-eval.rkt` 直接解释该 core：`lambda` 生成宿主 Racket 闭包，
  application 用宿主 `apply`，变量保存在 `phase-env.rkt` 的显式 box/frame；
- `phase-prims.rkt` 暴露的 phase 原语是宿主 Racket 过程，操作本项目的可打印
  datum syntax 对象；
- `syntax-rules` / `syntax-case` 生成的 transformer 是宿主 Racket 过程；
- 宏展开期状态只存在于编译进程的 `phase-store`/`scope-world`/`eval-frame`，
  不进入目标镜像。

## 边界

- 不处理 value/type/label 绑定；这些留在 `macro-module-syntax` 中由 rt/scheme
  语言前端各自投影；
- 不实现 reader；输入是独立 language reader 规范化后的模块语法；
- 共享 module graph 是完整图，本层只使用/投影宏相关边；
- phase/宏展开的产物与对外数据保持可打印、确定顺序；异常只在 driver 边界抛出。
