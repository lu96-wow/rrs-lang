# compiler/tests — 按类型组织的测试

统一入口是 `run.rkt`。它先 `raco make -j` 预编译，再用 `raco test --process -j`
把每个 `*-test.rkt` 放到独立进程里并行跑。

```sh
# 全部类型
racket compiler/tests/run.rkt

# 快速迭代：跳过 QEMU
racket compiler/tests/run.rkt --fast

# 指定类型 / 进程数
racket compiler/tests/run.rkt unit integration arch
racket compiler/tests/run.rkt -j 8 e2e
```

| 类型 | 目录/文件 | 内容 |
|---|---|---|
| `unit` | `scheme/` `rt/` `asm/` `modules/` `layout/` | 按层拆开的单元测试 |
| `integration` | `driver/` | 多模块编排、导入导出、stage 流程 |
| `arch` | `arch-test.rkt` | `require` 依赖 DAG/`api.rkt` 边界 |
| `e2e` | `e2e/` | QEMU 串口端到端；每个用例一个文件，彼此独立 |

约定：

- 测试文件名必须是 `*-test.rkt`，否则只参与预编译、不会被 `raco test` 选中。
- 公共辅助代码放非 `*-test.rkt` 文件（如 `e2e/util.rkt`）。
- 慢用例（QEMU）归到 `e2e/`，一个进程只跑一个，避免串行累加。
