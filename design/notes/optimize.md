# 优化层：常量折叠与立即数落地

> 实现记录。代码：`compiler/opt/`（`api.rkt`、`mir-fold.rkt`）。
> 相关：`08 §6`（lower）、`13 §8`（发射）、`notes/mir.md`、`notes/regalloc-redesign.md`。

## 0. 定位：折叠不是后端的事

`riscv-compiler` 已经有 `li` 伪指令（大立即数 → `lui/addi` 序列）与各条 `addi/
andi/ori/xori/slli/srli/srai` 的编码。所以 IR 侧要做的**不是**自己拼 `li`，而是：

1. **别让常量变成一条单独的 `li` 指令**——把它留在操作数位置上（`m-imm`）；
2. 让 emit 在有立即数形式时直接发立即数形式（`add x, a, 1` → `addi x, a, 1`），
   形式不合法（超出 12 位、`sub` 没有立即数形式）时才退回 `li` + 寄存器形式，
   由 `riscv-compiler` 展开 `li`。

所以优化层有两个责任：**常量折叠**（把能算的算成常量）和**立即数落地**
（把常量作为操作数传给指令，而不是先物化到 vreg 再算）。后者是收益的大头：
`(+ a 1)` 从 `li t,1; add x,a,t`（2 条）变成 `addi x,a,1`（1 条）。

## 1. 分层：三层折叠，各管一段

| 层 | 位置 | 内容 | 状态 |
|---|---|---|---|
| L1 源码级 | `lang/rt/optimize.rkt`（typecheck 之后、flow 之前） | 纯字面量 prim 折叠、`cond` 常量分支消除 | 已有 |
| **L2 MIR 级** | `opt/`（select 之后、barrier 之前） | 折叠 + 立即数落地、**拷贝传播**、**DCE/不可达块** | 本文 |
| L3 发射级 | `mir/emit.rkt` | 立即数形式选择（`addi/andi/…`）、`li` 展开交给 `riscv-compiler` | 本文（配合 L2） |

**为什么放在 MIR 而不是 BIR**：

- BIR 是槽模型，`(+ a 1)` 在 BIR 里是 `i-const t 1; i-binop add x a t`，
  把常量折成“操作数”需要 BIR 允许 `i-binop` 的 `b` 是整数——BIR 确实允许
  （`b : slot | integer`），但 `lower` 从不产生它，且 BIR 没有“单 def 常量”的
  概念可复用；
- MIR 的每条指令已经是一对一的可执行形状，`m-imm` 本来就是合法操作数，
  emit 也已经支持一部分；折叠只要改写操作数，不必重跑类型检查/作用域；
- MIR 上做，能同时覆盖 select 产生的 `li`（字面量 temp）和 ABI/asm 边界 move。

**为什么在 barrier 之前**：barrier 依赖 liveness 并插入 `save/restore`；先折叠可以
减少要保存的值，也避免折叠与 barrier 伪指令交互。ABI 展开在 barrier 之后，它
自己的序列用符号/临时值，不在本层范围内（见 §6）。

流水线（`driver/compile-image.rkt`）：

```text
BIR → select → opt（L2）→ verify → barrier → expand-abi → allocate → materialize → emit
```

## 2. 折叠形式（常见清单）

### 2.1 立即数落地（收益最大）

把“单 def 且唯一 def 是 `li v, imm`”的 vreg 换成 `m-imm`：

| 位置 | 例子 | 之后 emit |
|---|---|---|
| `binop` 的 a / b | `binop add x, a, v1` (`v1 = li 1`) | `addi x, a, 1` |
| `cmp` 的 a / b | `cmp lt x, a, v1` | `slti` 不存在 → 仍是 `li`+`slt`（见 §6） |
| `load` / `store` 的 off | `load t, base, vOff` | `ld d, 0(base)` / `add` 形式 |
| `lea` 的 off | `lea d, base, vOff` | `addi d, base, n` |

白名单必须和 emit 的能力一致；不一致的写法会让 emit 报错，所以 `verify` 之后
跑一次就够。`mov`/`norm`/`brz`/`ret` 的源**不能**是立即数（emit 要求 preg），
这些位置不落地——`mov` 的情况改用 `li`。

折叠之后，原来的 `li` 若没人用了就删掉（§2.5）。

### 2.2 常量×常量

两个操作数都是常量时直接算：`binop` 全部 op、`norm`。

**不折叠**的边界（保持运行期语义）：

- `div`/`rem` 的除数为 0（RISC-V 返回 -1 / 被除数，语义由机器定，不要提前“算”）；
- `div` 的 `INT64_MIN / -1`（RISC-V 回绕，Racket 会返回大整数）；
- 移位量：按 RISC-V 语义取 `n & 63`（与寄存器路径一致），不是数学移位；
- `shr`（逻辑右移）与 `sar`（算术右移）分开：`shr` 先掩到 64 位再回读为 s64。

### 2.3 恒等式

| 形式 | 结果 |
|---|---|
| `add x, 0` / `add 0, x` / `sub x, 0` / `or x, 0` / `xor x, 0` / `shl x, 0` / `shr x, 0` / `sar x, 0` | `mov d, x` |
| `mul x, 1` / `mul 1, x` / `and x, -1` / `and -1, x` / `or x, x` / `and x, x` | `mov d, x` |
| `mul x, 0` / `mul 0, x` / `and x, 0` / `and 0, x` / `sub x, x` / `xor x, x` | `li d, 0` |
| `or x, -1` / `or -1, x` | `li d, -1` |
| `norm d, x, t`（`t` 宽度 64 且无符号性变化） | `mov d, x` |

`sub x, x` / `xor x, x` 只在**两个操作数是同一个 vreg** 时成立；`mov d, d` 直接删除。

### 2.4 常量分支

| 形式 | 结果 |
|---|---|
| `brz (imm 0)` / `brnz (imm k≠0)` | 无条件 `jump` |
| `bnz (imm 0)` / `brz (imm k≠0)` | term 删除（fallthrough），块尾 |

只处理 term，不合并/删除块（那是后续 pass，见 §6）。

### 2.5 死 def

单 def、改写后 **0 个 use** 的 `li`（以及 `lea-frame` 等纯计算 def）删除。
“0 use”在整函数范围内统计，不能只看当前块。

## 3. srcloc 契约（折叠后位置怎么算）

`source` 已经是 `direct | derived | synthetic` 三态（`notes/srcloc-mapping.md`）。
折叠引入三种情形，各有固定规则：

| 情形 | `src` | `origin` | 理由 |
|---|---|---|---|
| **操作数落地**（把 `li` 的常量搬进消费者） | 消费者**原样不变** | 消费者原样不变 | 指令还是那条指令，只是操作数换了写法；被删掉的 `li` 本来就不是可观察节点 |
| **单指令改写**（恒等式、常量×常量、`norm` 常量） | `(derived-source (mir-instr-src i))` | 保留原 `origin` | 指令的“身份”没变，但机器行为已经是编译器算出来的；`derived` 表示“由这条表达式派生”，不伪造 srcloc |
| **删除**（`mov d,d`、死 `li`、常量为假的分支） | — | — | 被删节点不产生 `code-map` 条目 |

三条配套规则：

- **OPT-S1**：折叠**永不**把两条各自有独立 `src` 的可见指令合成一条；只删除
  “不产生机器语义”的定义、或改写**同一条**指令。因此 source map 只会“少几
  条”，不会“指错地方”。
- **OPT-S2**：新生成的指令必须带 `origin`（= 被改写指令的 BIR 指令），供
  `code-map` 回填；`src` 用 `derived`，父指针指向被改写指令的 `src`。
- **OPT-S3**：`src` 为 `#f` 时，`derived-test` 直接给 `#f` 语义的 `derived`
  （`(derived-source #f)` 合法），不 panic。

调试视角：断点/单步停在“消费者”的 PC 上是正确的；被折叠掉的常量定义与恒等
运算没有独立的机器行为，本来就不该有独立 PC。

## 4. 不变量

| ID | 不变量 |
|---|---|
| OPT1 | 折叠是**语义保持**的：只做整数恒等式与常量求值；除零/溢出/移位越界不折叠 |
| OPT2 | 折叠**不改变控制流**（除了把常量分支改成无条件）；不删除块、不移动指令 |
| OPT3 | 折叠是**幂等**的：`opt(opt(c)) = opt(c)` |
| OPT4 | 折叠是**确定**的：不引入新 vreg、不依赖哈希顺序；新指令的 op/args 由原指令唯一决定 |
| OPT5 | 立即数只落在 emit 支持的槽位（白名单），且 `m-imm` 的宽度语义与 `li` 相同（64 位规范值） |
| OPT6 | 任何被删除的指令都没有 use（死 def）或不产生机器行为（`mov d,d`、`li` 物化） |
| OPT7 | `src`/`origin` 满足 §3 的三条规则；`code-map` 条目只减不增 |

## 5. 测试

`compiler/tests/opt-test.rkt`（`-c backend`）；pipeline 顺序见 `opt/mir-opt.rkt`
（fold → copy-prop → fold → dce）：

1. 立即数落地：`(+ a 1)` 在 MIR 里是 `binop add, a, (imm 1)`，且没有 `li`；
2. 常量×常量：`(+ 1 2)` → `li 3`；
3. 恒等式：`(* x 0)` → `li 0`；`(+ x 0)` → `mov`；`sub x,x` → `li 0`；
4. 不折叠边界：`(/ x 0)`、`(shl x 70)` 保持原样（不产生常量）；
5. 常量分支：`brz (imm 0)` → `jump`；`bnz (imm 0)` → term 变 fallthrough；
6. 死 def：只有被折叠掉的常量定义消失，其它 `li` 保留；
7. srcloc：改写后的指令 `src` 是 `derived` 且父指向原 `src`；操作数落地时 `src` 不变；
8. 幂等：`opt(opt(c))` 与 `opt(c)` 相等；
9. 拷贝传播：`mov d,s` 的读者改成 `s`、`mov` 消失；多 def / 跨块 use 不传播；
10. DCE：死的 `binop` 删除，`store`/`load` 保留；不可达块删除；
9. 端到端：`run.rkt` 全绿 + `examples/rt/*` 的 QEMU 输出不变。

## 7. 拷贝传播（`opt/mir-copy.rkt`）

把 `mov d, s` 之后所有对 `d` 的读换成 `s`，这条 `mov` 就成为死代码。

**v1 保守条件**（都满足才传播）：

1. `d` 在函数内只有一个 def —— 就是这条 `mov`（⇒ `d` 不可能在它之前被读）；
2. `d` 的**所有** use 都在同一个块里（跨块需要支配关系，v1 不做）；
3. `s` 要么没有 def（参数），要么唯一 def 也在**同一个块**；
4. 该块里没有 `asm`（asm vreg 的身份只在 region 内，不能改名）。

**不需要 kill 的原因**：vreg 的值由它的 def 唯一决定，单 def 的 vreg 在 def 之后
处处同值；`call`/`asm` 只影响寄存器，不改变 vreg 的“值”。所以传播与否和
屏障无关——这也是为什么它可以在 barrier **之前**跑。

**代价**：会延长 `s` 的活跃区间（可能增加一点压力）。实测 runtime-base 的 MIR
`mov` 86 → 27，收益远大于代价。

## 8. DCE（`opt/mir-dce.rkt`）

1. **不可达块删除**：从 `mir-code-entry` 做 CFG 可达性，删掉不可达块（常量分支
   折叠之后常见）。
2. **死 def 删除**：迭代到不动点，删除“所有 def 都没有任何 use”的**纯**指令。

| 类别 | 指令 | 能删 |
|---|---|---|
| 纯计算 | `li mov lea lea-frame norm binop cmp` | ✔ |
| 内存读 | `load` | ✘（可能是 MMIO/volatile；runtime 里就有 `(deref #x10000000 Uart)`）|
| 内存写 | `store copy-bytes zero-bytes` | ✘ |
| 屏障/不透明 | `call* tailcall safepoint save restore asm` | ✘ |
| 控制 | `jump brz brnz ret label` | ✘ |

注意：DCE 会删掉“算完没用”的 layout 常量，因此任何依赖 code-map 看到
某条 BIR 的测试，都必须让那条表达式**被使用**（`compiler/tests/image-test.rkt`
的 layout 常量用例因此改成把值用起来）。

## 9. 非目标（本层不做）

| 项 | 归谁 |
|---|---|
| 拷贝传播 / 跨指令常量传播（`mov` 链、把常量传进其它块） | 后续 pass（需要数据流） |
| 死代码消除（整块不可达、无副作用指令） | 后续 pass |
| `cmp` 的立即数形式（RISC-V 没有 `slti`） | 不做；需要时用 `li`+`slt` |
| ABI/barrier 序列的折叠 | 它们由编译器生成（`src` 为 synthetic），收益低 |
| 常量池 / `li` 结果复用（T5-O1） | 与确定性耦合，单列 |
| 指令调度、分支松弛（T5 §1） | 后端布局阶段 |
