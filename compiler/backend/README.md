# backend/ — BIR -> native -> 镜像

唯一允许直接 require `riscv-compiler` 的层。

| 文件 | 内容 |
|---|---|
| `effects.rkt` | asm 表面指令 -> native + reads/writes/effects |
| `sections.rkt` | collect-sections / measure-sections / image-params |
| `emit.rkt` | machine-code -> native 指令；slot home 解析；asm lines |
| `image.rkt` | build-program / emit-image / flat image / ordered sections |
| `source-map.rkt` | code-offset-map / code-positions / asm-listing |

顺序固定为 **measure -> link -> encode**（E8）。`backend` 只消费
`machine-module`（BIR + `slot-allocation`），不计算 liveness/着色。
`i-spill`/`i-reload` 永远访问帧槽。
