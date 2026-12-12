# common/ — 无阶段语义的底座

`common` 不 require 任何其他边界。

| 文件 | 内容 |
|---|---|
| `syntax.rkt` | stx / srcloc / props |
| `scope.rkt` | scope set、binding table、binding identity、resolve |
| `hname.rkt` | 通用卫生名身份（local key / module / type label-chain） |
| `key.rkt` | 局部绑定 key（IntVar 在 `types/ivar.rkt`） |
| `source.rkt` | source / derived-source |
| `module-form.rkt` | `(module path lang body …)` 的 datum 访问 |
| `hash.rkt` | hash/set 小工具 |
| `graph.rkt` | 无向图容器与可达性；不含着色 |
| `registers.rkt` | 物理寄存器分区常量 |

`api.rkt` 只 re-export 本目录文件。
