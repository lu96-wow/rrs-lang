# rt-only 精简后端设计（参考 Loko / Chez 的低层 IR 思路）

> 状态：rt-only 后端设计基线（已按本实现落地；不含 scheme/GC/continuation）。
> 当前分配策略：ABI 无 callee-saved scratch；跨调用 live 值保持寄存器 home，
> 由 `assign` 在 call 点分配跨调用复用的 caller-save 槽，`emit` 做 save/reload；
> spilled vreg 通过干涉图 slot coloring 复用帧槽。
> 当前代码在 `compiler/backend/rt/`，rv64 基础设施在 `compiler/backend/rv64/`。
> rt raw ABI/布局见 `design/rt-abi.md`，rt 接口见 `design/rt-interface.md`，
> rt 语言/类型/内存语义见 `design/rt-world.md`。
>
> 借鉴 Loko/Chez 的核心经验：不造通用多语言后端框架；让 IR 贴近机器指令，
> 用**一个目标相关指令分析器**统一提供 uses/defs/effects，优化、活跃性、分配、
> 发射都消费同一份分析结果；目标相关 codegen/emit 直接、具体、短。

---

## 0. 原则与明确不做的事

### 原则

1. **rt-only + RV64-only**：不引入 `backend-profile`、多消费者共享 IR、L1/L2/L3 抽象。
2. **一条 LIR 链**：`typed AST -> LIR -> optimize -> liveness/allocate -> assign -> emit`。
   不再拆 `MIR + Core IR + final IR`。
3. **单一指令分析源**：每个 LIR 指令（含 inline asm）都由 `analyzer.rkt` 给出
   `inst-info`（uses/defs/effects/约束）；liveness、DCE、干涉、分配共用，不各写 case。
4. **具体 pass**：低层优化只做高收益几项；不先做 loop analysis/remat/spill-plan。
5. **层间数据是 struct/variant/vector/bitset**；printable 视图只用于 dump/诊断。
6. **确定性**：dense vreg/block id、显式排序、固定寄存器顺序/tie-break。

### 明确不做（第一版）

- 不共享 scheme 后端；不处理 closure/tagged value/GC/safepoint/continuation；
- 不做通用 op-schema DSL、backend-profile、ra-problem/spill-plan/materialize 多层对象；
- 不做 remat、跨基本块寄存器缓存段、复杂循环优化；
- 不做隐式内存精确活跃性/别名分析；call/asm 的 memory effects 只作边界；
- 不做跨函数分配；不做单独 4 层 place/storage-plan 框架。

---

## 1. 总流水线

```text
rt typed AST
  -> lower.rkt         AST -> LIR（block + vregs；四上下文仅作为 lower 内部函数）
  -> optimize.rkt      常量折叠/局部代数简化/常量分支/死块裁剪/死纯 def 删除
  -> liveness.rkt      CFG + 块级 bitset live-in/out + 逐指令 live 边界
  -> regalloc.rkt      干涉图 + fixed + spill cost + 图着色
  -> assign.rkt        vreg -> preg/slot；slot coloring + caller-save；帧布局 -> located LIR
  -> emit.rkt          located LIR -> RV64 asm items（slot/imm/scratch 访问在模板展开）
  -> image.rkt         复用现有外部 riscv-compiler 布局/编码 -> flat image
```

- `optimize` 循环到不动点，只包含少量纯局部规则。
- `assign` 后仍是同一个 LIR 结构，只是 operand 从 vreg 变成 preg/slot/imm；
  寄存器 home 直接作为指令寄存器，slot/imm operand 的 load/store 与 scratch
  序列在 emit 模板中展开；后续不再有第三种 IR。

---

## 2. LIR

```text
lir-program(entry, functions, globals)
lir-function(name, nparams, ret, nvregs, blocks)
lir-block(label, instrs, term)

operand ::= vreg(id) | imm(value) | preg(name) | slot(index) | global(name) | label(sym)
            ; vreg 只出现在 assign 前；preg/slot 只出现在 assign 后
```

指令保持少而清楚：

```text
param(dst, param-index)       ; 入口从 ABI 参数槽读入 dst；entry live-in = ∅
const(dst, imm)
mov(dst, src)
unop(op, type, dst, src)
binop(op, type, dst, a, b)
load(type, dst, addr-operand, offset)
store(type, value, addr-operand, offset)
addr-of(dst, slot/global)     ; 取地址（后续内存扩展）
global-load(dst, name)
global-store(name, src)
call(dst?, callee, args...)    ; 全寄存器 barrier
asm(asm-desc)                  ; 见 §6
```

terminator：

```text
jump(target)
branch(op, a, b, true-label, false-label)
ret(value | #0)
tailcall(callee, args...)
```

规则：
- 每个 block 恰好一个 terminator；
- 所有 vreg 函数内 dense `0..nvregs-1`；block label 唯一；
- aggregate / address-taken / sret 使用 frame slot，不进入 vreg 活跃性；
- `param` 显式定义参数 vreg，因此 `live-in(entry)=∅`；
- `call` dst 可为空（void/丢弃）；参数是 vreg 列表。

---

## 3. 统一指令分析器（analyzer.rkt）

这是精简而强大的核心：定义唯一分析记录，所有 pass 共用。

```text
inst-info(
  uses          ; vreg 集合（在指令 IN 点读取）
  defs          ; vreg 集合（在指令 OUT 点写出）
  all-vregs     ; 指令显式涉及/内部产生的 vreg（asm temp 用）
  clique?       ; 该指令涉及的所有 vreg 是否两两干涉（asm 为 #t）
  fixed-map     ; vreg -> preg 预着色（asm fixed-reg）
  precolored?   ; 物理寄存器占用集合
  effects       ; pure | reads-memory | writes-memory | trap | call | asm-barrier ...
  clobbers      ; 本指令破坏的物理寄存器集合/ALL（call 为 ALL allocatable）
)
```

- `analyze-instr(inst)` 返回 `inst-info`；
- `analyze-term(term)` 返回 uses/defs（term 通常无 defs；也可复用 inst-info）；
- **inline asm 不绕过分析**：`asm-analysis.rkt` 解析 bind/raw instr 后也生成 `inst-info`：
  - uses = 写前读的外部绑定 vreg；
  - defs = 被写的外部绑定 vreg；
  - all-vregs = 绑定 vreg + temp vreg；
  - clique? = #t；
  - fixed-map = fixed-reg 的 temp -> preg；
  - effects = 从 `(effects ...)` 声明与实际指令校验得到；
  - clobbers：v1 只有 fixed 占用的 preg（不隐式破坏未命名寄存器）。
- 未实现/未知指令在 analyzer 直接报内部错误，不在各 pass 各自漏处理。

---

## 4. 活跃性边界

### 4.1 边界定义

- **指令边界**：每条指令/terminator 有 `live-in`（IN 点）与 `live-out`（OUT 点）。
- **块边界**：`live-in(block)`、`live-out(block)`。
- **函数边界**：`live-in(entry)=∅`，`live-out(ret/tailcall)=∅`。

公式：

```text
live-out(i) = ∪ live-in(successors of i)     ; 块内指令后继为下一条，最后为 block 后继
live-in(i)  = uses(i) ∪ (live-out(i) − defs(i))
```

- 同一指令读写同一 vreg（asm `inout`）是“先 use 后 def”；
- `live-out(i)` 包含新 def 在后续仍被使用的 dst；call 的 barrier live 集合需减去 defs：
  `call-live(i) = live-out(i) − defs(i)`；
- 只跟踪 vreg，不跟踪 frame slot/global/内存内容；
- memory/call/asm effects 仅作为优化与调度边界。

### 4.2 块级 bitset 不动点

```text
block-use(b) = block 内使用且使用前未定义的 vreg
block-def(b) = block 内定义的 vreg（顺序无关的 kill）
live-out(b)  = ∪ live-in(succ(b))
live-in(b)   = block-use(b) ∪ (live-out(b) − block-def(b))
```

- 用 dense vreg id + 整数/vector bitset；
- 逆 RPO/不动点求块 live-in/out；
- 逐指令 live-before/after 由块 `live-out` 一次反向 fold 派生，不重复全局迭代。

---

## 5. 分配区间与寄存器分配

### 5.1 基本分配区间

- 一个函数一个分配单位；每个 vreg 唯一 home：`preg` 或 `slot`。
- 按确定的 block 顺序（RPO/布局顺序）线性编号 program points：
  - def 从指令 `OUT` 边界开始；
  - last use 到指令 `IN` 边界结束；
  - vreg 的基本区间是覆盖其所有 live points 的 `[first-def, last-use]`。
- 循环/回边允许区间保守扩大；**正确性以 liveness 干涉图为准**，区间仅用于：
  - 分配顺序/spill 代价/诊断；
  - 线性扫描或着色顺序。
- spill 的 vreg 按干涉图做 slot coloring 复用：两个不干涉的 spilled vreg 共用
  同一个参数槽之后的物理槽（见 §5.2）。

### 5.2 call-live caller-save 与 slot 复用

- 本 ABI 无 callee-saved scratch；`call` 的 `clobbers = ALL allocatable regs`。
- 跨 call 的 vreg 不再永久 forced-slot，而是正常参与寄存器着色；
- `assign` 对每个 call 计算 `call-live = live-out - defs`：
  - home 为 slot 的 vreg 已在帧槽中，无需额外保存；
  - home 为 preg 的 vreg 分配调用点临时 save 槽；不同 call 之间复用同一块
    save 区域，大小取各 call 同时需要保存的寄存器数最大值；
  - `located-function` 输出 `call-save-map`（调用点 -> `(preg . slot)` 列表）
    与 `call-live-map`（调用点 -> 物理 live 槽集合，用于 code-map）；
  - emit 在调用前把寄存器 store 到调用者帧槽，返回后 reload；分段栈 overflow
    路径同样成立，因为 save 槽在调用者父段帧中。
- call dst 属于 defs，不在 `call-live` 中，可在返回后写入其 home（preg 或 slot）；
- `tailcall` 终止路径无 live-out，不产生 call-save；
- 帧槽布局：slot `0..nparams-1` 固定为 ABI 参数槽（由调用者写入），入口
  `param` 指令把参数读到 vreg 的分配 home；spilled vreg 通过干涉图 slot
  coloring 复用 `nparams` 之后的 raw 槽；再之后是跨 call 复用的 save 区域；
- asm 的 clobber 集合若包含某 preg，只有该 preg 受影响；fixed asm vreg 若跨
  call 仍存活，同样通过 call-save 槽保存/恢复。

### 5.3 干涉与着色

- 干涉边：
  1. 普通 def 规则：`defs(i) × (live-out(i) ∪ defs(i))`；
  2. `clique?` 指令的全部 `all-vregs` 两两干涉（inline asm）；
  3. `fixed-map` vreg 预着色、unspillable，且与同指令 all-vregs 及 `live-out` 干涉；
  4. 同一指令多个 def 两两干涉。
- 分配算法：
  - 可用物理寄存器 = `riscv64-scratch-registers` 去掉 emitter 保留 scratch；
  - fixed 之外的 vreg 做 Chaitin simplify/select 乐观图着色；
  - simplify 的低度阈值计入 fixed/precolored 邻居；无低度节点时按
    `spill-cost / degree` 选择候选（cost 来自 use/def 计数）；
  - select 优先使用 move hint 颜色，其次按固定寄存器顺序选最小可用颜色；
  - 无可选颜色 -> 该 vreg spill 到 slot（由 assign 做 slot coloring 复用）；
  - fixed vreg 无可用颜色/冲突 -> 编译期内部错误；
  - fixed/unspillable 永不 spill。
- assign 后不再保留 vreg；最终 located LIR 只有 preg/slot/imm/global/label；
  call 返回点的 code-map live slot 集合包含永久 slot-home 的 call-live 槽与
  本次 call 的临时 save 槽。

---

## 6. inline asm 参与分析（统一到 inst-info）

asm 是一条 LIR 指令，不跨 block，无内部 label/branch/call/ret。

```text
asm(
  binds: (in vreg asm-name) | (out vreg asm-name) |
         (inout vreg asm-name) | (temp asm-name type)
  fixed-regs: asm-name -> preg
  effects: memory-read/memory-write/trap/csr-read/csr-write...
  raw-instrs
)
```

分析流程（`asm-analysis.rkt`）：

1. 扫描 raw instr，按 asm-name 追踪 read/write：
   - 非 temp 名称：写前读 -> external use；被写 -> external def；
   - temp：非 fixed temp 写前读报错；fixed temp 允许读物理入口状态
     （不算 external use）；局部 vreg 不进入函数外部 live-in/out；
   - `in` 被写、`out` 写前读、`inout` 缺读或缺写等 -> 诊断；
   - binding 名称不得重名/遮蔽物理寄存器，同一 vreg 不得出现在多个 binding；
   - fixed-reg 只能指向 temp，且禁止钉 ABI 固定角色寄存器/x0；
2. 校验 `effects` 覆盖 raw 指令实际 memory/CSR/trap；
3. 生成 `inst-info`：
   - `uses` = external uses；
   - `defs` = external defs；
   - `all-vregs` = 所有绑定 vreg + temp vreg；
   - `clique? = #t`；
   - `fixed-map` = fixed temp -> preg；
   - `clobbers` = fixed 占用的 preg（当前不隐式 clobber 未命名寄存器）；
   - `effects` 标记为 asm barrier/相应读写效果。

活跃性/分配只通过 `inst-info` 看 asm：
- `uses/defs` 按普通指令参与 `live-in/live-out`；
- `inout` 同时 use/def；
- temp vreg 的活跃区间退化为 asm 内部点，但参与 clique/fixed 分配；
- 所有 asm-vreg 两两干涉；fixed vreg 与 `live-out(asm)` 干涉；
- 跨 asm 的其他 live vreg 不强制落槽（若不被 asm 的 clobbers/fixed 占用），
  但不可分配到 fixed/clobbered preg；
- 有 memory/trap/CSR effects 的 asm 不可被优化删除或移动；asm 始终带
  `asm-barrier` effect 作为优化边界；
- 当前 emit 对 asm bind 要求寄存器 home；spilled asm 绑定在 asm 前后用 scratch
  load/store 的 materialization 留待后续扩展（分析/liveness/regalloc 已按
  uses/defs/clique/fixed 参与）。

---

## 7. optimize 的边界（小而有用）

只做确定、低复杂度、收益高的规则：

1. 常量折叠与局部代数简化（纯 unop/binop/const/mov）；
2. 常量分支 -> 无条件 jump，随后裁剪不可达 block；
3. 死纯 def 删除（基于 liveness；`effects` 非 pure 的指令保留）；
4. 简单 copy/mov 传播（只在同 block、无副作用干扰、且不跨 call/asm barrier）；
5. 块合并/无用 jump 删除（可选，保持确定顺序）。

不做：循环分析/LICM/CSE/逃逸分析/跨函数内联/remat/spill 调度。
call/asm（有 effects）是优化边界：不跨它们传播 load/store/call/asm。

---

## 8. emit 与 ABI

- `emit.rkt` 只消费 located LIR（preg/slot/imm/global/label）；
- 指令选择直接模板化（每个 LIR op 一段明确 RV64 序列）；
- 保留少量 emitter scratch（当前 `t0..t4`）执行 load/store/比较/调用/overflow 序列；scratch 不参与分配；
- 函数帧：
  - 16B 帧头；
  - 参数槽 `0..nparams-1`；
  - 其后是复用的 spill 槽（slot coloring）、跨 call 复用的 caller-save 槽、
    聚合槽，8B 对齐，帧大小 16B 对齐；
- 调用/尾调用/分段栈 overflow/underflow 集中在一处模板；
- ABI 只在 emit/调用模板展开；
- metadata 复用现有 `code-desc/frame-layout/code-map/type-desc`，slot class 全 raw；
- image/编码继续复用现有 `image.rkt` + 外部 riscv-compiler。

---

## 9. 文件布局

```text
compiler/backend/rt/
  ir.rkt             LIR structs / operand 类型
  analyzer.rkt       inst-info + analyze-instr/analyze-term（唯一 use/def/effects 源）
  asm-analysis.rkt   inline asm 校验与 asm-facts 生成（analyzer 包装为 inst-info）
  lower.rkt          typed AST -> LIR（四上下文仅内部辅助）
  optimize.rkt       小型 LIR 优化
  liveness.rkt       CFG + bitset live-in/out + 指令边界
  regalloc.rkt       干涉 / fixed / spill cost / move hint / 图着色 -> allocation
  assign.rkt         vreg -> preg/slot + slot coloring/caller-save + 帧布局 -> located LIR
  emit.rkt           located LIR -> RV64 asm items
  compile.rkt        compile-rt-program facade
```

---

## 10. 实施顺序与验收

1. `ir.rkt` + `analyzer.rkt` + `liveness.rkt`：
   - 单元测试：use/def、块级/指令边界、循环 fixpoint、call-live。
2. `lower.rkt` 支持现有 rt 标量/控制流/调用/尾调用/global/when/while。
3. `regalloc.rkt` + `assign.rkt` + `emit.rkt`：
   - 先用 `rt-slice` 的全部 QEMU 场景验收（算术/分支/调用/尾调用/分段栈/多模块）。
4. `optimize.rkt`：DCE/常量折叠/常量分支/死块裁剪。
5. `asm-analysis.rkt` + asm 节点：QEMU/负例测试（方向校验、clique、fixed、effects）。
6. 之后再扩：load/store/ptr/聚合/sret、literal 物化、explicit cast。

验收原则：
- 每个 pass 输入输出为确定性 struct；无 tagged list；
- 测试覆盖正例 + 负例 + QEMU 退出码；
- rt 后端采用当前 LIR/analyzer/liveness/regalloc/assign/emit 链。
