# asm-region/ — 内嵌 asm 的局部作用域

这是 `asm` 的 region 局部分配实现。已通过 `compiler/vasm/elaborate.rkt` 接入当前 pipeline。

## 目标

- 一个 `(asm ...)` = 一个 region；
- region 内的 vreg 只在本 region 内存在；
- 不同 region 不共享 vreg、不共享 fixed 约束、不共享颜色保留；
- 跨 region 的值必须走 rt 槽 / `let` 变量；
- `fixed-reg` 是 region 级声明，不是指令流里的伪指令；
- 物理寄存器只在 `fixed` 声明里出现，指令操作数只允许 vreg；
- **固定寄存器默认 live 到 region 结束**：不分析 fixed vreg 的最后使用点，简单且足够，因为 asm region 通常很小。

## 文件

| 文件 | 内容 |
|---|---|
| `model.rkt` | `ar-bind` / `ar-fixed` / `ar-region` / `ar-instr` / `ar-checked-region` |
| `validate.rkt` | bind、fixed、effects、物理寄存器边界、直线控制流 |
| `analysis.rkt` | region 内直线 liveness、干涉图、clobber forbidden |
| `regalloc.rkt` | 每个 region 独立图着色；fixed 只在本 region 预着色 |
| `elaborate.rkt` | validate -> liveness -> allocate |
| `api.rkt` | 层门面 |
| `tests.rkt` | 独立测试入口 |

## 与旧 vasm 的差别

| 旧 vasm | asm-region |
|---|---|
| vreg 函数级身份 | vreg region 级身份 |
| fixed 合并到函数级 | fixed 只在 region 内 |
| fixed 颜色函数级 reserved | 只在 region 内生效；fixed vreg live 到 region 末尾 |
| temp 可跨同 BIR 块的 asm | 不支持跨 region temp |
| fixed-reg 在指令流里 | fixed 是 region 头声明 |
| 一个函数一次着色 | 一个 region 一次着色 |
| 需要 fixed vreg liveness | fixed 默认 live 到 region 末尾 |

## 接入状态

已完成：

1. `vasm/elaborate` 对每个 `i-asm` 调 `elaborate-region`；
2. `i-asm->region` 把 `(fixed-reg ...)` 从指令流提升为 region 的 `fixed` 列表；
3. 旧 `cross-asm temp` / `s2-s6` 路径和函数级 vasm 模块已删除；
4. BIR 槽分配把 asm 的 fixed/clobber 当点事件：live 槽命中 clobber 时在 asm 前后 spill/reload，不再整函数禁用 home；
5. asm 块内逐条 raw 指令的 `src` 已进入 `ar-instr`，并在 native listing 中逐行保留（`0026`）。

仍待做：

- asm region 内部的 machine SlotIndex / 跨 region live interval；当前 machine 层把 `i-asm` 当一个位置。
- 寄存器不足时的 spill；当前直接报错。

## 测试

```sh
racket compiler/asm-region/tests.rkt
```
