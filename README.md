# lang — RISC-V 编译器与运行时

RISC-V 编译器项目。当前实现位于 `compiler/`，旧实现归档在 git tag。

```text
compiler/   当前实现（0019 三流前端）

旧 compiler/ 实现 -> git tag archive/pre-three-stream
```

共享的资源：

```text
design/    设计文档（stable / todo / changes）
runtime/   用 rt 写的运行时库（core + mem 自动链接；alloc 按需）
examples/  可运行样例
lib/       boot-0 / boot-1 / prelude（待建）
tests/     跨层 conformance / golden（待建）
refs/      本机资料（不入库）
```

## 目录

```text
compiler/
  common/    通用纯数据（syntax、scope、type、key、module-symbol、BIR）
  syntax/    语言无关 reader + 宏展开器 + phase-1
  modules/   interface / require-spec / protocol
  driver/    expand-program / analyze-program / image / CLI
  lang/
    rt/      rt consumer：declare / scope / parse / typecheck / flow / core-cfg
    asm/     asm module consumer
    layout/  layout consumer
    scheme/  scheme consumer（待迁移）
  bir/       BIR lower/verify/CFG/slot-regs
  vasm/      vasm 校验 / liveness / 图着色 / native 化
  asm-region/ 内嵌 asm region 局部作用域/分配
  machine/   BIR -> 扁平位置 / CFG liveness / live interval
  layout/    region/symbol/place/link/layout datum
  backend/   section / measure / emit
  tests/     compiler 测试入口
```

## compiler 当前状态

- ✔ 所有 module profile 共用宏展开器；无 profile 回调。
- ✔ syntax / interface / protocol 三路数据。
- ✔ `require` / `provide` 可由宏生成；展开驱动建图与 macro 环检测。
- ✔ rt declaration / provide / binder scope / parse / typecheck / flow / core CFG。
- ✔ 前端类型与检查 core 分离：`addr`/`b64` 前端身份不同，检查 core 相同；struct 保留 nominal core。
- ✔ rt 语言 prelude（按 `lang` 安装宏）：`cond` 展开为 `if`/`begin`/typed `let`；常量 test 的分支在 BIR 前消除。
- ✔ BIR / slot RA / vasm。
- ✔ layout / link / asm section / flat image。
- ✔ runtime 自动链接：`rt.mem`、`rt`、按需 `alloc`、`rt.boot`。
- ✔ `layout-bind` pinned globals。
- ✔ asm：A 扩展（AMO/LR/SC）、Zicsr、`fence`/`ecall`、effects 校验；指令只认 vreg，物理寄存器只经 `fixed-reg` 进入分配。
- ✔ asm 分配改为 region 局部：asm 块之间不共享 vreg，跨块值走 rt 槽。
- ✔ machine 视图：扁平 SlotIndex、CFG liveness、live interval；BIR 指令到镜像地址的 `code-map`。
- ✔ source provenance 全链路：core-expr / flow / BIR / machine / `code-position` / native asm listing。
- ✘ asm 块内部逐条 raw 指令的 srcloc（见 `design/notes/srcloc-mapping.md` 阶段 7）。
- ✘ asm 向量 V（需要 vector 寄存器类与 `vl`/`vtype` 状态，见 `T5 §10`）。
- ✔ `examples/rt/*.rt` 单模块样例均编译并在 QEMU 上输出历史结果。
- ✔ 多模块 `app.rt`、`uart-bind.rt` 可运行。
- ✘ scheme consumer（parse/static）尚未迁移；当前先忽略 scheme。

## 跑

```sh
# compiler 测试：按 manifest 分类、raco make 预编译、多进程并行
# 每个测试独立进程，30s 超时；--list 查看分类，-c/-j/-t 调整
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c ir,backend -j 4

# 编译 + QEMU
racket compiler/driver/cli-rt.rkt -o /tmp/app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel /tmp/app.bin
```

历史实现已从工作区移除，归档在 git tag：

```sh
git show archive/pre-three-stream:compiler/api.rkt
git worktree add ../lang-old archive/pre-three-stream
```

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、`riscv-help`、
`tools/instruction-effects`）。只有 `compiler/backend/` 直接依赖它。
