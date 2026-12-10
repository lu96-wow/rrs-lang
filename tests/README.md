# tests/ — 跨层测试

| 目录 | 内容 |
|---|---|
| `conformance/` | `design/README.md §5` 不变量表的可执行版本，按 ID 组织（`M`/`C`/`R`/`E`/`L`/`MO`） |
| `golden/` | 固定输入的 BIR / `image-layout` / 字节摘要（**S10**/**L3**/**E2**） |
| `e2e/` | QEMU 程序与期望串口输出 |

单元测试与架构测试在 `compiler/tests/`（跑得快、跟着层走）。
