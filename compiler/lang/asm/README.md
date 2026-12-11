# lang/asm/ — asm module 消费者

| 文件 | 内容 |
|---|---|
| `asm-module.rkt` | asm-block / asm-module 数据 |
| `parse.rkt` | 展开后的 asm 语法 -> asm-module |
| `api.rkt` | 层门面 |

`driver/compile-image` 把 asm-module 转成 `b-section`，与 rt 的 sections
一起进入 measure/link/emit。
