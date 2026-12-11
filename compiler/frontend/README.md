# frontend/ — reader + 宏展开 + 模块协议

语言无关。phase 0 只认识：

```text
module begin require provide override
#%define-syntaxes begin-for-syntax
layout-bind bind-rt-entry
quote quote-syntax #%datum
```

| 文件 | 内容 |
|---|---|
| `reader.rkt` | 文本 -> syntax |
| `expand.rkt` | 通用展开器、scope flip、core form、phase-1 入口 |
| `initial-env.rkt` / `phase1-env.rkt` | phase-0/1 初始环境与 phase-1 词法帧 |
| `phase1-eval.rkt` / `phase1-prims.rkt` | phase-1 解释器与原语 |
| `boot-prelude.rkt` | 宿主 bootstrap 宏 |
| `syntax-rules.rkt` / `syntax-case.rkt` / `syntax-pattern.rkt` | 宏系统 |
| `expand-program.rkt` | 模块图 + 三条流（syntax/interface/protocol） |
| `modules/` | interface、require-spec、link-protocol |

语言 prelude 是数据，由语言消费者通过 `expand-program #:language-preludes` 传入；
frontend 不 import 任何语言。

`api.rkt` 只 re-export 本边界文件。
