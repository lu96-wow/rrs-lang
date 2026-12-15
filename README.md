# lang — RISC-V 编译器与运行时

RISC-V 编译器项目。当前实现位于 `compiler/`，按 `design/stable/00-overview.md` 的架构主干与
`design/stable/14-engineering.md` 的边界规则组织为八个边界 + 消费者/组合层。
功能域划分与 `scheme` 接入设计见 `design/stable/15-architecture-map.md`。
旧设计文档已归档到 `history-log/`，不再作为规范。

```text
compiler/
  common/      无阶段语义的底座（syntax/scope/key/source/graph/registers）
  frontend/    reader + 宏展开 + 模块协议 + program-expansion
  types/       前端 type / check core / module-symbol / IntVar
  typecheck/   与语言无关的检查引擎（unify/join/ivar/literal）
  core/        BIR、frame/slot、BIR CFG、verify
  regalloc/    通用 alloc-node、干涉图、图着色
  mir/         BIR 之后的 MIR：select/liveness/barrier/RA/spill/ABI/emit/sections
  backend/     section/measure、emit、image、source-map、effects
  lang/
    rt/        rt consumer：declare / binders / parse / typecheck / flow / lower
    asm/       asm module consumer
  layout/      region/symbol/place/link/layout datum
  asm-region/  asm region 校验、统一分配编排、spill plan、lower（vasm 已并入）
  driver/      compile-program / analyze-program / compile-image / CLI
  tests/       测试入口
```

共享资源：

```text
design/       当前设计文档（stable / todo / notes）
history-log/  旧设计文档归档（只读；changes / notes / stable）
runtime/      用 rt 写的运行时库（固定源文件列表，随每次编译走完整前端）
examples/     可运行样例
lang-lib/     语言默认语法模块（真实 rt module，如 rt-default-syntax.rt）
lib/          boot-0 / boot-1 / prelude（待建）
tests/        跨层 conformance / golden（待建）
refs/         本机资料（不入库）
```

## compiler 当前状态

- ✔ 所有 module profile 共用宏展开器；无 profile 回调。
- ✔ syntax / interface / protocol 三路数据。
- ✔ `require` / `provide` 可由宏生成；展开驱动建图与 macro 环检测。
- ✔ rt declaration / provide / binder scope / parse / typecheck / flow / core CFG。
- ✔ 前端类型与检查 core 分离：`addr`/`b64` 前端身份不同，检查 core 相同；struct 保留 nominal core；`(ptr S)` 保留 pointee。
- ✔ `struct` / `layout-struct` / `array` 是值聚合：`make` / `make-zero` / `array-of`、字段级定值、整体赋值、按值传参、hidden sret 返回；聚合槽不参与 RA；聚合赋值/传参/返回只允许完全相同的聚合类型。旧 3 参 field-ref/index-ref、field-addr/index-addr、裸 ptr 别名已删除。
- ✔ rt 默认语法模块（`lang-lib/rt-default-syntax.rt`）：`cond`/`when`/`unless` 展开为 `if`/`begin`/typed `let`；reader 按路径读取并解析 module path 注入普通模块；常量 test 的分支在 BIR 前消除。
- ✔ BIR / 统一分配（asm-region allocate + regalloc 通用原语）/ asm-region lower（原 vasm 已并入）。
- ✔ layout / link / asm section / flat image。
- ✔ runtime 固定源文件列表：`rt.mem`、`rt`、`alloc`、`rt.boot` 作为普通模块随每次编译走完整前端。
- ✔ `layout-bind` pinned globals。
- ✔ asm：A 扩展（AMO/LR/SC）、Zicsr、`fence`/`ecall`、effects 校验；指令只认 vreg，物理寄存器只经 `fixed-reg` 进入分配。
- ✔ asm 分配为 region 局部：asm 块之间不共享 vreg，跨块值走 rt 槽。
- ✔ MIR 后端：BIR→MIR→barrier→ABI→RA/spill→emit→image；旧 slot-allocation 路径已删除。
- ✔ machine 视图：扁平 SlotIndex、CFG liveness、live interval；BIR 指令到镜像地址的 `code-map`。
- ✔ source provenance 主链路：core-expr / flow / BIR / machine / `code-position` / native asm listing；当前缺口见 `design/notes/srcloc-mapping.md`。
- ✘ asm 向量 V（需要 vector 寄存器类与 `vl`/`vtype` 状态，见 `T5 §7`）。
- ✔ `examples/rt/*.rt` 单模块样例均编译并在 QEMU 上输出历史结果；`value-struct.rt` 覆盖值聚合。
- ✔ 多模块 `app.rt`、`uart-bind.rt` 可运行。
- ✘ scheme consumer（parse/static）尚未迁移；当前先忽略 scheme。

## 跑

编译报错默认显示错误类型和用户源码位置；加 `--debug-errors` 附加编译器自身
源码位置（`compiler/...:line:col`）用于调试，规范见 `design/diagnostics.md`。

```sh
# compiler 测试：按 manifest 分类、raco make 预编译、多进程并行
# 每个测试独立进程，30s 超时；--list 查看分类，-c/-j/-t 调整
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c ir,backend -j 4

# 编译 + QEMU（MIR backend）
racket compiler/driver/cli.rkt -o /tmp/app.bin \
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
