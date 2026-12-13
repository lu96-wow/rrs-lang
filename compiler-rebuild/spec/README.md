# spec — 显式数据契约（可执行）

这一目录不是构建的一部分，是**形状规范 + golden**。生产代码在 `../common/`
和 `../macro/`；本目录只放断言、dump 和参考模型。

```text
syntax
  -> module-graph       共享 require/provide 图
  -> macro-graph        宏相关投影
  -> macro-program      展开后的 syntax + 宏 binding + interface + phase1-store
```

## 当前生产契约

| 文件 | 作用 |
|---|---|
| `../common/module-spec.rkt` | require/provide 语法解析 |
| `../common/module-graph.rkt` | 共享 module-graph |
| `../macro/model.rkt` | `macro-program` / `macro-module` / `macro-*` 数据 |
| `../macro/binding.rkt` | `macro-def-req` / `macro-binding` / 宏身份分配 |
| `../macro/interface.rkt` | macro import/export 解析 |
| `../macro/protocol-projection.rkt` | macro require/provide 投影 |
| `../macro/module-graph-view.rkt` | module-graph -> macro-graph 投影 |
| `../macro/expand.rkt` | 宏展开 + module macro env + phase-1 |
| `../macro/expand-program.rkt` | 模块展开、module-graph、macro-program |

对应 golden：

| 文件 | 作用 |
|---|---|
| `macro/golden.rkt` | 宏投影、宏身份、宏 import/export |
| `graph/golden.rkt` | 共享 module-graph 与 macro 投影 |

## Legacy 参考页

旧 `frontend` 的 value/type/label 统一 binding 模型已移出生产路径，保留作形状参考：

| 文件 | 作用 |
|---|---|
| `legacy/spec.rkt` | 旧 require/provide 解析 |
| `legacy/binding.rkt` | 旧 `def-req` / `binding-event` / `assign-identities` |
| `legacy/interface.rkt` | 旧 `require-req` / `provide-req` / `resolve-imports` / `resolve-provides` |
| `binding/` | 3 模块 binding/interface 例子、golden、dump |
| `phase/` | phase 参考模型：transformer 值、`begin-for-syntax`、phase 查找 |
| `head/` | head 分类与展开策略参考 |
| `reader/` | core datum + reader-spec + normalizer 参考 |

Legacy 页不再是生产 API；新代码不要 require `spec/legacy/`。

## 当前关键形状

```scheme
(module-graph
  (source-order (app lib util))
  (nodes
    ((app (module-node app rt <require-forms> <provide-forms>))
     ...))
  (require-edges
    ((require-edge app lib <require-form> <require-spec>
                   0 source #f <form-index>)
     ...)))

(macro-program
  (source-order (app lib util))
  (modules ((app . <macro-module>) ...))
  (module-graph <module-graph>)
  (macro-graph <macro-graph>)
  (phase1-store <phase1-store>))
```

`provide` 是 node 数据；依赖边只来自 `require`。宏子图是只读投影，不删除整图。

## 跑

```sh
racket compiler-rebuild/spec/macro/golden.rkt
racket compiler-rebuild/spec/graph/golden.rkt

# legacy reference pages
racket compiler-rebuild/spec/binding/golden.rkt
racket compiler-rebuild/spec/phase/golden.rkt
racket compiler-rebuild/spec/head/golden.rkt
racket compiler-rebuild/spec/head/policy-golden.rkt
racket compiler-rebuild/spec/reader/golden.rkt
```

`tests/run.rkt` 是统一入口。
