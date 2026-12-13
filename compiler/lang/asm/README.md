# lang/asm/ — asm module 消费者

| 文件 | 内容 |
|---|---|
| `asm-module.rkt` | asm-block / asm-module 数据 |
| `parse.rkt` | 展开后的 asm 语法 -> asm-module |
| `api.rkt` | 层门面 |

`driver/compile-image` 把 asm-module 转成 `b-section`，与 rt 的 sections
一起进入 measure/link/emit。

## layout-label

asm 引用编译器生成的 boot data 标签时写 `(layout-label <name>)`，不要直接写内部
label chain。允许的名字是 `arena` / `arena-end` / `heap` / `heap-end`；到内部
label chain 的映射集中在 `compiler/mir/boot-labels.rkt`，由 `compile-image` 在
装配 asm section 时解析。
