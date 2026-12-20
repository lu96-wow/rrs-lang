# lang

RISC-V 上的 rt / Scheme 编译器与运行时实现。

## 架构

- `rebuild/` — 当前实现：
  - **前端层**：独立 rt/scheme reader、mixed-reader 跨语言分派、共享宏前端
    （scope/hygiene/phase、宿主 Racket phase 解释器/transformer）、共享模块图；
  - **rt 层**：低层 rt 语言与 raw runtime、共享编译器实现基础
    （flow/core IR/backend/linker/boot/image plan）、rt 语言前端；
  - **scheme 层**：独立 scheme reader/前端/lowering/backend profile，以及基于 rt
    源文件实现的一般 runtime（对象/数字/hash/符号/GC 基础）；
  - **scheme/state**：复杂语言状态管理（layout/元数据/控制与快照 lowering +
    rt 源实现的状态 helper），独立于表达式 lowering 与一般对象库；
  - **跨世界连接**：L1 raw 符号/ABI、L2 scheme boundary manifest、L3
    boot/init-desc/context 与 image composition。
- `history/` — 冻结的历史归档，仅作资料保留。
- `refs/` — 本机参考资料（不入库；Chez / Racket / chibi 等）。

## 入口

- 架构与设计入口：`rebuild/README.md`、`rebuild/design/README.md`
- 测试入口：`rebuild/tests/run.rkt`（分类见 `rebuild/design/testing.md`）
- 默认语法模块：`rebuild/lang-lib/`

```sh
cd rebuild
racket tests/run.rkt --list
racket tests/run.rkt --for <changed-path>
racket tests/run.rkt syntax
racket tests/run.rkt language-core
racket tests/run.rkt backend
racket tests/run.rkt qemu-syntax
```

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（RISC-V asm/instruction
effects 工具）。
