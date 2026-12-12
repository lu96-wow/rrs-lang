# lang/rt/ — rt 语言消费者

```text
expanded syntax-stream
  -> declare -> binders -> parse -> typecheck -> optimize
  -> flow-core -> flow-cfg
  -> lower -> core BIR
```

| 文件 | 内容 |
|---|---|
| `core-expr.rkt` | rt-module 与 core-expr 节点 |
| `declare.rkt` / `provide.rkt` | 模块声明、类型表达式、value/type 导出 |
| `names.rkt` | rt 的 hname 生成/解析、字段名、asm vreg 名 |
| `binders.rkt` | 局部 binder/scope pass |
| `parse.rkt` | syntax -> core-expr；`make` / `make-zero` / `array-of` / `deref` / place |
| `typecheck.rkt` | rt 规则；typed place、聚合构造/赋值/传参/返回；引擎在 `typecheck/` |
| `optimize.rkt` | 常量折叠 |
| `flow-core.rkt` / `flow-cfg.rkt` | ANF blocks、定值/可达性/尾形状 |
| `lower.rkt` | flow-core -> BIR；聚合复制/清零、hidden sret |
| `prelude.rkt` | rt prelude 宏（`cond`） |
| `prims.rkt` | 原语目录 |
| `api.rkt` | 层门面 + `expand-rt-program` |

rt 依赖 common/frontend/types/typecheck/core；不 require liveness/regalloc/backend。
