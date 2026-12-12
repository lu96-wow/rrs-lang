# driver/ — 组合根

`driver` 固定阶段顺序、传数据、报错，不实现算法。

| 文件 | 内容 |
|---|---|
| `analyze-program.rkt` | 消费 program-expansion：rt/asm 分析、runtime order、协议检查 |
| `compile-image.rkt` | lower -> verify -> asm prepare -> MIR select/ABI/RA -> MIR sections -> layout -> image |
| `compile-program.rkt` | 读文件 + runtime 自动链接 + expand/analyze/image |
| `cli.rkt` | 命令行入口 |
| `api.rkt` | 组合层门面 |
