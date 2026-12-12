# 0027 · liveness 修正与寄存器分区

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：`machine/liveness.rkt`、`common/registers.rkt`、`bir/slot-regs.rkt`、
  `asm-region/regalloc.rkt`、`tests/liveness-test.rkt`、`tests/regalloc-test.rkt`
- **关联**：`0023`、`13 §3`、`08 §5`

## 0. 一句话

修正 machine liveness 的两处数据流错误，并把槽 home / asm-region / emitter scratch
的寄存器划分收口到一张表；`t4/t5` 不再作为槽 home。

## 1. liveness

`machine/liveness.rkt`：

1. **block use 改成 upward-exposed use**
   - 只累计“在本块首次 def 之前”的 use；
   - `IN[b] = use[b] ∪ (OUT[b] - def[b])`；
   - 原来把所有 use 都并入 `use[b]`，导致块内先 def 后 use 的临时槽
     看起来从块入口就 live。
2. **逐指令活跃集从 `live-out` 反向计算**
   - `before = use ∪ (after - def)`；
   - 原来从 `live-in` 正向推进，会把块尾的活跃集错误扩展到前面的指令。
3. **interval 合并只跨布局相邻的 CFG 边**
   - 除 successor 关系外，还要求 `start(b) = end(prev-block)`；
   - 避免中间块没有该 slot 的 range 时被错误并入。

这三处都是“偏安全”的过近似，不改变已有 BIR/发射契约，但会显著放大干涉图、
造成不必要的 spill/reload，并让着色质量变差。

## 2. 寄存器分区

新增 `common/registers.rkt`：

```text
slot-home-registers       s0/s1/a1-a7          x8,x9,x11-x17
asm-region-registers      t0-t2/a0/s2-s6/t3    x5-x7,x10,x18-x22,x28
emitter-scratch-registers t0-t6/a0             x5-x7,x10,x28-x31
fixed-role-registers      s7-s11               x23-x27
```

约束：

- 槽 home 与 emitter scratch 不相交；
- 槽 home 与 asm-region 的非 fixed 颜色不相交；
- s7-s11 不参与自动分配。

`bir/slot-regs.rkt` 在加载时检查这些关系；`regalloc-test.rkt` 再独立检查。

## 3. t4/t5 冲突

原实现把 `x29/x30`（`t4/t5`）作为槽 home。backend 的 `emit-call-ptr` /
`emit-tailcall-ptr` 会先用 `t4/t5` 存放 code-desc / layout，再读取
`i-call-ptr-rands`；实参 home 落在 `t4/t5` 时会被覆盖。

修复：`t4/t5` 只属于 emitter scratch，不再进入槽 home。回归测试：

- `regalloc-test` 检查集合不相交和实际分配结果；
- 手工高压力 `lambda-ptr-call` 程序在修复前输出错误字节 `0xe7`，修复后输出 `r`。

## 4. 测试

新增：

- `tests/liveness-test.rkt`：upward-exposed use、use-before-def、interval 边界、
  非相邻 CFG 边不合并；
- `tests/regalloc-test.rkt`：分区表不变量、实际 home 落在允许集合。

`compiler/tests/run.rkt` 18/18 通过；`lambda-ptr`、`tail`、`asm`、`asm-coalesce`、
`width` 的 QEMU 输出不变。

## 5. 非目标

- 不实现局部 interval spill；后续由 `0029` 实现；
- 不改变 `bir-code.regs : slot -> preg` 的表示；
- 不把 asm region 内部拆成 machine SlotIndex。
