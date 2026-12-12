# types/ — 核心类型

`types` 只做表示、投影与相等；不做 unify/join。

| 文件 | 内容 |
|---|---|
| `ivar.rkt` | IntVar（字面量整数类型变量） |
| `label-chain.rkt` | 绑定/类型身份 label chain |
| `type.rkt` | `type` struct、内置整数族、addr/typed pointer、struct/array/lambda-ptr、datum 往返、类型环境 |
| `check-core.rkt` | `type->check-core`、check core 谓词与相等 |
| `module-symbol.rkt` | module-symbol |

关键不变量：`type-equal? addr b64` 为假；`check-core-equal?` 的投影相同。
