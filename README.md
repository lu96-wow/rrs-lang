# lang — RISC-V 编译器与运行时

一个 RISC-V 编译器，两个 profile：`rt`（无 GC 的系统语言，用来写 Scheme 运行时）与 `scheme`（完整语言），
目标是一个微内核实现。

## 从哪里看

| 想了解 | 去哪 |
|---|---|
| 语言、内存模型、控制、模块、映像布局 | `design/stable/01`–`13` |
| 代码怎么分层、依赖方向、测试怎么组织 | `design/stable/14-engineering.md` |
| 还没定的东西 | `design/todo/`、`design/changes/` |
| 编译器实现 | `compiler/`（门面 `compiler/api.rkt`） |
| 用 `rt` 写的运行时库 | `runtime/rt/rt.rt`（随镜像自动链接） |
| 语言库（boot-0/1/prelude） | `lib/`（待建） |
| 跨层测试（不变量、golden、QEMU） | `tests/`（待建） |
| 可运行样例 | `examples/rt/`、`compiler/examples/` |

## 目录

```
design/    设计文档（stable / todo / changes）
compiler/  编译器（Racket 宿主）
  common/  跨阶段纯数据（syntax、scope、label-chain、type、BIR）
  syntax/  文本 → syntax（reader、expander、phase-1、boot 宿主层）
  scheme/  scheme profile 的 core-expr（parse、static）
  rt/      rt profile（parse、typecheck、lower）
  bir/     两个 profile 的收敛点（08 §5、R13）
  backend/ BIR → RV64 → 镜像（唯一 require riscv-compiler 的层）
  modules/ 模块系统（12，待建）
  imagemap/映像布局（11，待建）
  driver/  编排、stage 表、CLI
runtime/   用 rt 写的运行时库（自动链接）
lib/       boot-0 / boot-1 / prelude（待建）
tests/     不变量测试、golden、QEMU 端到端（待建）
examples/  可运行样例
refs/      本机资料（不入库）
```

## 跑

```sh
# rt：编译 + 在 QEMU virt 上看串口
racket compiler/driver/cli-rt.rkt -o hello.bin examples/rt/hello.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel hello.bin

# 多模块 + image-map（app 调用 lib，UART 地址来自 image-map）
racket compiler/driver/cli-rt.rkt -o app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt

# 停在某一层看产物
racket compiler/driver/cli-rt.rkt --emit lower examples/rt/hello.rt

# scheme 前端：展开 / core-expr
racket compiler/driver/cli.rkt compiler/examples/demo.scm --expand --datum

# 单元 + 架构 + 集成测试（按类型分组，多进程并行）
racket compiler/tests/run.rkt

# 跳过 QEMU e2e，用于快速迭代
racket compiler/tests/run.rkt --fast

# 只跑某一类，或指定进程数
racket compiler/tests/run.rkt unit integration arch
racket compiler/tests/run.rkt -j 8 e2e
```

测试类型：`unit`（scheme/rt/modules/imagemap）、`integration`（driver）、`arch`（层间依赖）、
`e2e`（QEMU 串口，每个用例独立进程）。`run.rkt` 先 `raco make -j` 预编译，再用
`raco test --process -j` 多进程跑；默认全部类型。

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、`riscv-help`、`tools/instruction-effects`）。
只有 `compiler/backend/` 直接依赖它。
