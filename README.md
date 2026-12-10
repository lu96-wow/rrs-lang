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
| 用 `rt` 写的运行时库 | `runtime/rt/`（core + mem 自动链接）、`runtime/alloc/`（按需） |
| 语言库（boot-0/1/prelude） | `lib/`（待建） |
| 跨层测试 | `compiler/tests/`（unit/integration/arch/e2e）；`tests/` 的 conformance/golden 待建 |
| 可运行样例 | `examples/rt/`、`compiler/examples/` |

## 目录

```
design/    设计文档（stable / todo / changes）
compiler/  编译器（Racket 宿主）
  common/  跨阶段纯数据（syntax、scope、label-chain、type、BIR）
  syntax/  文本 → syntax（reader、expander、phase-1、boot 宿主层）
  scheme/  scheme profile 的 core-expr（parse、static）
  rt/      rt profile（scope、parse、typecheck、flow/core CFG）
  asm/     asm module（扁平指令流、label、标签解析）
  bir/     两个 profile 的收敛点 + BIR CFG + 全函数槽寄存器分配
  backend/ BIR → RV64 → 镜像（唯一 require riscv-compiler 的层）
  modules/ 模块系统（graph、provide/require、signature、layout-bind）
  layout/映像布局（region/symbol/place、link、layout datum）
  driver/  编排、stage 表、CLI、整程序链接
runtime/   用 rt 写的运行时库（core + mem 自动链接；alloc 按需）
lib/       boot-0 / boot-1 / prelude（待建）
tests/     跨层 conformance / golden（待建；现有测试在 compiler/tests/）
examples/  可运行样例
refs/      本机资料（不入库）
```

## 当前状态

| 部分 | 状态 |
|---|---|
| `rt` 编译器 | ✔ 文本 → syntax → rt-module → typecheck → flow/core CFG → BIR → 全函数槽寄存器分配 → vasm → RV64 → flat 镜像；✔ `lambda-ptr` 函数指针/间接调用/尾调用 |
| `scheme` 前端 | ✔ reader / expander / phase-1 / parse / static；✘ 槽分类、lower、后端 |
| 模块系统 | ✔ module graph、provide/require、signature、layout-bind；✘ override、label-index |
| layout | ✔ region / symbol / place、默认放置、layout-bind link、`(entry label-chain)`；✘ place 的 at/size/align |
| asm | ✔ vasm 静态直线块、函数级 vreg、图着色；✔ `asm` module（扁平流 + label）；✔ 静态 boot data + asm entry |
| 运行时库 | ✔ `rt` / `rt.mem` / `alloc`；✘ `rt.init` / `__init` / GC / syscall |
| 测试 | ✔ 681 unit/integration/arch + 14 QEMU e2e |

## 跑

```sh
# rt：编译 + 在 QEMU virt 上看串口
racket compiler/driver/cli-rt.rkt -o hello.bin examples/rt/hello.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel hello.bin

# 多模块 + layout（app 调用 lib，UART 地址来自 layout-addr）
racket compiler/driver/cli-rt.rkt -o app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt

# 停在某一层看产物
racket compiler/driver/cli-rt.rkt --emit lower compiler/examples/rt-frontend.rt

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

测试类型：`unit`（scheme/rt/modules/layout）、`integration`（driver）、`arch`（层间依赖）、
`e2e`（QEMU 串口，每个用例独立进程）。`run.rkt` 先 `raco make -j` 预编译，再用
`raco test --process -j` 多进程跑；默认全部类型。

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、`riscv-help`、`tools/instruction-effects`）。
只有 `compiler/backend/` 直接依赖它。
