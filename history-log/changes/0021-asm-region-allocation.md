# 0021 · asm region 局部作用域与局部分配

- **状态**：已实现（原型 + 接入 vasm）
- **日期**：2026-12-11
- **修改**：新增 `compiler/asm-region/`；`compiler/vasm/elaborate.rkt` 改为逐 region 接入
- **关联**：`07 §5`、`13 §3/§5`、`T5 §10`

## 0. 一句话

一个 `(asm ...)` 是一个独立的 asm region：vreg、temp、fixed、颜色保留都只在当前 region 内生效；删除跨 asm temp 和函数级 fixed 保留。

## 1. 决定

1. **region 局部**：
   - vreg 只在当前 asm region 内存在；
   - 不同 asm 块不共享 vreg/temp/fixed；
   - 跨块值必须走 rt 槽 / `let` 变量。
2. **fixed 默认 live 到 region 结束**：
   - 不分析 fixed vreg 的最后使用点；
   - fixed 颜色只在当前 region 内形成约束；
   - 不同 region 可以各自 fixed 到同一个物理寄存器。
3. **删除跨 asm temp**：
   - 旧 `s2`–`s6` 保留寄存器路径不再使用；
   - `examples/rt/asm-cross.rt` 删除。
4. **接入方式**：
   - `i-asm` 通过 `i-asm->region` 转成 region；
   - `fixed-reg` 从指令流提升为 region 的 fixed 声明；
   - 每个 `i-asm` 独立 `validate -> liveness -> coloring -> native`。
5. **干涉图修正**：
   - `reads ∪ writes ∪ live-out` 形成团；
   - 写入 vreg 会覆盖同一物理寄存器里仍活着的另一个 vreg。

## 2. 影响的不变量

- `07 §5`：vreg 从函数级改为 region 级；`temp` 不再跨 asm 块；asm clobber 不再整函数禁用 BIR home。
- `13 §3`：fixed 约束只在 region 内；fixed vreg 默认 live 到 region 末尾。
- `0020` 的“指令只认 vreg / fixed 唯一物理入口”保持不变。

## 3. 测试

新增 `compiler/asm-region/tests.rkt`：

- 两个不相交 region 可以各自 fixed 到同一物理寄存器；
- 同一 region 内 fixed 默认 live 到末尾，其它 vreg 不复用该寄存器；
- 物理 clobber 只影响重叠 live vreg；
- 指令原始物理寄存器、同名 vreg、`x0`/`ra`/`sp` fixed、effects 缺失的拒绝；
- BIR 槽命中 asm fixed clobber 时插入 `i-spill`/`i-reload`。

`compiler/tests/run.rkt` 全通过；`asm`、`asm-global`、`asm-coalesce`、`alloc`
在 QEMU 上输出不变。

## 4. 非目标

- 跨 region vreg / live interval；
- machine IR / SlotIndex / 全局 live intervals；
- 向量 V。

BIR 槽分配已从“整函数 asm-blocked”改成 clobber 点 + spill/reload。
