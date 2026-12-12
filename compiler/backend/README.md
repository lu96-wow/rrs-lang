# backend/ — section / native / 镜像

唯一允许直接 require `riscv-compiler` 的层。

| 文件 | 内容 |
|---|---|
| `effects.rkt` | asm 表面指令 -> native + reads/writes/effects |
| `sections.rkt` | b-section / measure-sections / image-params |
| `native.rkt` | native-line、segments->blocks |
| `image.rkt` | build-program / emit-image / flat image / ordered sections |
| `source-map.rkt` | code-offset-map / code-positions / asm-listing |

顺序固定为 **measure -> link -> encode**（E8）。MIR emit 在 `mir/emit.rkt`；
backend 只消费 MIR section 结果，不计算 liveness/着色。
source-map 的 `code-offset-map` 通过 MIR `origin` 回填 BIR 指令 key。
