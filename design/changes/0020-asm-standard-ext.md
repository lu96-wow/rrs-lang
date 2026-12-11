# 0020 · asm 标准扩展：A 扩展、Zicsr、effects 校验

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：`compiler/backend/effects.rkt`、`compiler/vasm/validate.rkt`、
  `compiler/lang/rt/parse.rkt`、`compiler/tests/rt-asm-ext-test.rkt`
- **关联**：`07 §5`、`13 §3/§5`、`T5 §10`

## 0. 一句话

把 A 扩展（AMO/LR/SC）和 Zicsr 正式接入 `rt` 的 asm 路径；同时补上
`(effects ...)` 与实际指令的比对、`fixed-reg` 的 GPR 约束和直线控制流禁止表。

向量 V 不在本变更内，设计项见 `T5 §10`。

## 1. 决定

1. **A 扩展与 Zicsr 使用 native 操作数顺序**，不引入 GAS 方言。
   - `(amoadd.d.aqrl rd rs1 rs2)`
   - `(csrr rd csr)`、`(csrw rs1 csr)`、`(csrrw rd rs1 csr)`
   - `.aq/.rl/.aqrl` 仍是助记符后缀。
2. **effects 增加 CSR 标签**：
   - `:csr-read`、`:csr-write`、`:csr`（后者覆盖前两者）。
   - `:memory` 继续覆盖 `:memory-read` + `:memory-write`。
   - `:trap` 保持。
3. **effects 校验生效**：`vasm-instr-effects` 除读写集合外返回实际效果标签；
   `validate-asm-block` 要求声明覆盖实际效果。
   - AMO、`fence`/`fence.i` → `:memory`；LR → `:memory-read`；SC → `:memory-write`
   - `ecall`/`ebreak` → `:trap`
   - CSR → `:csr` 或对应方向
4. **fixed-reg 只接受 GPR**；`x0`/`ra`/`sp` 保留。`x3`–`x31` 可钉，
   钉到 `s7–s11` 固定角色时由使用者保证不破坏角色。
5. **控制流禁止表补全**：普通/压缩分支、跳转、调用、返回，以及
   `mret`/`sret`/`uret`/`dret`/`mnret` 都不能进入直线 asm 块。
6. **物理寄存器只经 `fixed-reg` 进入分配状态**：
   - asm 指令操作数只允许 vreg；
   - vreg 名不得与物理寄存器同名；
   - 指令里出现未声明物理寄存器即编译错误；
   - `x0`/`zero` 作为常量零例外。
   这修复了 `t1` 这类 vreg 名被 `instruction-effects` 当成物理 `x6` 的不一致。

## 2. 影响的不变量

- `07 §5.2` 的 effects 集合扩展；原“声明必须覆盖实际效果”从文档承诺变成实现。
- `13 E3` 的 `fixed-reg` 约束具体化为“GPR，且 x0/ra/sp 保留”。
- `13 §5` 的 asm 行明确 effects 比对。
- `T5` 新增 §10，记录向量 V 的待定项。

## 3. 测试

新增 `compiler/tests/rt-asm-ext-test.rkt`：

- `vasm-instr-effects` 对 AMO/CSR/load/store/fence/ecall 的标签；
- 缺失 `:memory`、`:csr`、`:trap` 时的编译错误；
- 压缩控制流拒绝；
- `fixed-reg` 对 `sp`/`ra`/`x0`/`v0` 的拒绝，对 `s10` 的接受；
- vreg 名与物理寄存器同名、指令直接使用物理寄存器时的拒绝；
- vreg + `fixed-reg` 的正常路径；
- 完整 `parse → lower → vasm → encode → emit` 路径编译包含 AMO/CSR 的模块。

另在 QEMU 上手工验证了 AMO 写全局和 `mscratch` 写读。

## 4. 非目标

- 向量 V 的编码、寄存器类、LMUL 分组、`vl`/`vtype`、`mstatus.VS`、ABI；
- 跨实例内存序的形式化；
- CSR 特权级白名单；
- `ecall` 是否成为 safepoint。
