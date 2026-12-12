# T5 · 待定：后端与发射

> **待定，先记录。** `stable/13` 已经定下 BIR→native、固定寄存器、帧寻址、度量→link→编码顺序与地址形态。
> 本文只保留仍未被设计定死的后端问题。

---

## 1. 跳转形式与松弛

**要定**：近/远形式的选取策略、link 定点迭代、压缩指令的启用。

已知约束：

- `riscv-compiler` 只度量、只校验，**不做松弛**；形式由前端选。
- 当前 BIR 内跳转用 `jal`/`beq`/`bne`，call/tailcall 用 `jump-auipc-jalr`（`13 §8`）。
- 可用形式与上界：`jump-auipc-jalr`(8)、`branch-auipc-jalr`(12)、`reserve`(hole 段占位)、`fits-*` 判定。
- `11 §4.5` 要求 link 可重入：长跳转改变 code 大小后重跑，直到地址稳定。
- 确定性（**E2**、**S10/L3**）要求迭代结果与初始形式选择都可复现。

**待定**：从远形式收敛到近形式的判据；迭代上限；压缩指令是否进入 v1 之外。

---

## 2. 镜像产物

**要定**：ELF 还是 flat；入口地址怎么交给加载器；调试 listing 之外的信息。

已知约束：

- `riscv-compiler` 的 `build` 给的是 `(segment (name …) (kind …) (start …) (size …) (bytes #vu8…))` 与 `(link (base B) (symbol 链 地址) …)`，不含 ELF 头。
- `11 L1`：所有实例共享同一 VA 模板；`text`/`rodata` 可共享物理页，`data`/`bss` 每实例私有但 VA 相同。ELF 的 program header/权限要能表达这一点。
- 当前产物是 flat image：段字节 + link 表 + 入口地址（`E9`）。

---

## 3. 描述符编码的正式化

**要定**：把当前 `code-desc` / `layout` / `type-desc` 的字节编码冻结为稳定契约，并决定是否保留 `align`、`flags` 的其余位。

已知约束：GC（**M3/M17**）、建帧（`04 §3`）、capture（`04 §7.2`）三方都只读这些描述符，编码一旦冻结，改动即破坏已冻结段的兼容性（冻结段里保存的是 `layout` 指针）。

**这条比其它待定项更硬**：`layout` 指针会进入冻结的段与延续，编码一旦上线就只能增字段、不能挪字段。

---

## 4. `gp` / `sp` / FFI 预留

**要定**：是否引入 `gp` 相对寻址（`riscv-help` 有 `la-gp`）；`sp` 在 v1 只作为保留寄存器（**C1**），FFI/中断真正启用时栈如何切。

已知约束：`R2` 要求镜像 ≤ ±2 GiB，`la-pcrel` 已足够；`gp` 只在追求更短代码时才有收益，且与多实例共享 `data` 的 VA 约定（`11 L1`）耦合。

---

## 5. 多实例共享 `text`

**要定**：同一 `text` 物理页被多实例共享时，`code-desc` 里的绝对地址（`entry`、`layout-ptr`、`name`）是否仍然同值；`data`/`bss` 同 VA 私有页的落地方式。

已知约束：镜像里所有地址都是链接期常量（**E5**）；`N1`–`N3` 要求实例之间没有 GC 可达性。

---

## 6. 非阻塞优化项

| ID | 内容 | 与已定约束的关系 |
|---|---|---|
| O1 | 常量复用 / `li` 结果复用 | 与 **E2** 冲突的风险：复用改变顺序，需要确定性规则 |
| O2 | `addi` 融合、`mv` 消除 | 实现自由度 |
| O3 | 尾调用与返回点的共享 label | 与 `SFP[0]` 绝对返回地址耦合 |
| O4 | 直接调用 vs 经 `code-desc` 的间接调用 | `rt` 直接调用已由类型确定目标；间接调用仅 scheme 闭包使用 |

---

## 7. asm 标准扩展：向量 V

**状态**：A 扩展与 Zicsr 已接入 GPR/vasm 路径。向量 V 仍需设计，不能沿用当前的单寄存器类透传。

**要定**：

- 支持的 V 子集：SEW/LMUL 范围、mask、tail/mask agnostic、是否含向量浮点；
- 表面语法：继续 native 顺序，还是引入 GAS-like 顺序；
- `vtype` 写法：原始 `zimm11` 整数，还是 `(vtype e64 m1 ta ma)` 之类可读形式；
- vector 寄存器类：`v0..v31`、LMUL > 1 的寄存器组、`v0` mask 隐式读；
- 状态：`vl` / `vtype` / `mstatus.VS` 的进入、跨 asm 块和跨调用约定；
- ABI：向量寄存器 caller-saved；向量值是否允许进入 `rt` 槽；不能进入时如何跨 asm 块携带；
- 内存：向量 load/store 的对齐、越界和 trap 语义；
- 测试：QEMU 的 V-capable CPU，以及 `mstatus.VS` 初始化。

**当前不可用的原因**：

- `riscv-compiler` 编码层没有 vector operand，`(vadd.vv 1 v2 v1 v3)` 会报 `not a register or integer`；
- vasm 的 `vreg` 只有一套 GPR 分配，没有 vector 类、组和 `vl/vtype` 状态；
- `mstatus.VS` 未使能时向量指令直接 illegal instruction。

**退出条件**：上述各项定稿并写入 `07` / `13` 后，才新增 vector 的 vasm 模型与测试。
