# rt inline asm：分析边界，不是分配边界

> 状态：A1–A6 已在 `compiler/` 落地（`core/asm-analysis.rkt`、
> `core/ir.rkt`、`core/verify.rkt`、`core/interference.rkt`、`core/allocate.rkt`、
> `core/materialize.rkt`、`core/emit.rkt`、`core/image.rkt`、`lang/rt/lower.rkt`）；
> rt 前端 `parse`/`check`/`storage`/`lower` 已接入 inline asm，
> `tests/rt/frontend-test.rkt` 覆盖前端 asm 链路，`tests/core/asm-test.rkt`
> 覆盖后端与 QEMU `AOK`。
> 本文只定义 inline `(asm ...)`，不定义独立 asm module。
> 关键结论：asm vreg 是普通 core vreg；`in/out/inout` 只是名字绑定，不产生边界复制。

---

## 0. 结论

```text
asm 是一条 core instruction
asm vreg 是普通 core vreg
in/out/inout 直接复用 rt 变量的 vreg
temp 才创建新的 asm-local vreg
fixed-reg 只把 vreg 预着色到物理寄存器
fixed 的活跃范围 = 整个 asm，用 asm 局部干涉事件表达
liveness / allocate / spill 保持通用
asm 后端只负责 raw 指令的 reads/writes/effects
```

由此：

- 不在 asm 前后生成 `mov` / `load` / `store` 来复制 in/out；
- asm 不创建第二套 vreg 身份；
- asm 不创建独立 region 分配器；
- fixed 不扩展普通 live range，只在 asm 内部形成干涉团。

---

## 1. 设计事实与不变量

| ID | 不变量 |
|---|---|
| ASM1 | inline asm 不跨基本块，内部没有 label / branch / jump / call / ret |
| ASM2 | asm 是一条 core instruction，不是一组 block |
| ASM3 | asm vreg 进入函数统一的 dense vreg id 空间 |
| ASM4 | `in/out/inout` 的 asm-name 是 rt 变量 vreg 的别名，不是新 vreg |
| ASM5 | `temp` 是 asm-local vreg，才由 lower 新建 |
| ASM6 | `fixed-reg` 只是预着色，不改变 vreg identity |
| ASM7 | fixed 的活跃范围是整个 asm；通过 asm all-vregs clique 表达 |
| ASM8 | asm 的 reads/writes 由 asm 后端从 raw instrs 计算，再映射成 core vreg id |
| ASM9 | `in/out/inout` 模式只做方向校验，不决定 liveness |
| ASM10 | 普通指令操作数只能是 asm-name；物理寄存器只能出现在 `fixed-reg`，`x0` 例外 |
| ASM11 | inline asm 不提供 `la`；取地址用 rt 的 `get-addr` / 显式地址计算 |
| ASM12 | final IR 的 asm raw 操作数只有 preg / imm / CSR / symbol |

---

## 2. 表面语法

```scheme
(asm
  (bind ((in x a)
         (in base p)
         (temp t (b64))
         (out y r)))
  (effects :memory-write)
  (add t a 1)
  (fixed-reg t x31)
  (store 8 p 0 t))
```

`bind` 条目：

```scheme
(in    rt-var asm-name)
(out   rt-var asm-name)
(inout rt-var asm-name)
(temp  asm-name (type))
```

- `in/out/inout` 的左边是 rt 变量 key；
- `temp` 没有 rt 绑定，类型必须显式；
- asm-name 只在当前 asm 内存在；
- asm-name 不能与物理寄存器同名。

`fixed-reg`：

```scheme
(fixed-reg asm-name preg)
```

parse 时从 raw instrs 提升为 asm 的 `fixed` 字段，不进入 raw instrs。
`preg` 接受 GPR `x1..x31` 及标准 ABI 别名，别名在 lower 时规范化为 `xN`；
`x0` 不可钉。`fixed` temp 表示对应物理寄存器在 asm 入口的当前状态，可作为输入
直接读，且不作为 vreg live-in 传播。

---

## 3. typed AST 形状

```scheme
(ast asm src type
     (bind ((asm-name mode source-key source-type) ...))
     (fixed ((asm-name preg) ...))
     (effects (:memory ...))
     (instrs ((datum src) ...)))
```

- `mode ∈ {in, out, inout, temp}`；
- `source-key`：rt 变量 key；`temp` 为 `#f`；
- `source-type`：rt 变量类型；`temp` 为显式类型；
- `type`：第一个 `out/inout` 的类型；没有则为 `void`；
- `instrs` 保持 native 操作数顺序，只使用 asm-name。

方向约束：

```text
in    : 只能被 raw instrs 读
out   : 只能被 raw instrs 写
inout : 可读可写
temp  : 无约束
```

实际 reads/writes 以 asm 后端分析为准；模式只做校验。

---

## 4. core IR pre-RA 形状

```scheme
(asm src
     (bind ((asm-name vreg-id mode) ...))
     (fixed ((vreg-id preg) ...))
     (effects (:memory ...))
     (reads (vreg-id ...))
     (writes (vreg-id ...))
     (instrs ((datum src) ...)))
```

- `in/out/inout` 的 `vreg-id` 来自 rt 变量已有的 vreg；
- `temp` 的 `vreg-id` 是 lower 新建的 `kind = 'asm` vreg；
- `fixed` 引用 vreg-id；v1 只允许 `temp`；
- `reads/writes` 是排序后的 core vreg id，由 asm-analysis 生成；
  `reads` 是 asm 内的 upward-exposed 读（第一次写之前发生的读），这样 asm 内部
  定义的 temp 不会错误地成为块活入；
- fixed vreg 加入 `writes`，保证有 def；如果 raw 指令读取它，也加入 `reads`；
- raw instrs 继续使用 asm-name，`bind` 提供 asm-name -> vreg-id。

没有 `dst` 字段；asm 结果就是第一个 `out/inout` 的 vreg。

---

## 5. lower

对每个 bind：

### in/out/inout

```text
env[source-key]
  -> loc-vreg id
  -> bind asm-name -> 这个 vreg-id
```

不生成任何边界指令。

变量位置处理：

```text
loc-vreg   -> 直接复用 vreg-id
loc-global -> 为 in/out/inout 创建 asm vreg；in/inout 先 global-get，
              out/inout 在 asm 后 global-set 写回
loc-slot / aggregate
  -> diagnostic（slot/aggregate 仍不允许）
```

### temp

```text
new-vreg(source-type, kind='asm', name=asm-name)
bind asm-name -> 新 vreg-id
```

### fixed

```text
asm-name -> vreg-id
只允许 temp
检查 preg 合法、未重复、未保留
加入 fixed 列表
```

### asm-analysis

```text
raw instrs + asm-name -> vreg-id
  -> reads / writes / required-effects
fixed vregs -> writes
```

校验：

- 方向约束；
- effects 覆盖（当前 analyzer 只识别 `:memory-read` / `:memory-write`）；
- raw instrs 中无物理寄存器（x0 除外）；
- temp 读前已定义；
- out/inout 被写。

### 结果

lower 返回第一个 `out/inout` 的 vreg；没有则 void。

不生成 post-mov；global 绑定的全局读写由 lower 在 asm 边界显式发出。

---

## 6. liveness

asm 的 uses/defs 直接来自 core asm 的：

```scheme
(reads (vreg-id ...))
(writes (vreg-id ...))
```

不使用 `in/out/inout` 模式来推导 liveness。

因此：

- 变量的 live range 自然穿过 asm；
- asm 前后没有额外临时 vreg；
- `in` 变量在 asm 处被读；
- `out` 变量在 asm 处被写；
- `inout` 同时读写；
- `temp` 是 asm 内新 vreg，正常参与活跃性。

liveness 不需要知道 asm 的语义。

---

## 7. interference / RA

普通指令：

```text
defs × (live-after ∪ defs)
```

asm 额外一个局部事件：

```text
all-asm-vregs = bind 里的 vregs ∪ fixed vregs
```

连边：

```text
all-asm-vregs × (live-after ∪ all-asm-vregs)
```

含义：

- fixed vreg 和所有 asm vreg 互相干涉；
- fixed vreg 和 asm 后仍活着的 vreg 干涉；
- fixed 的“活跃整个 asm”由此表达；
- 不需要扩展普通 liveness；
- 不需要独立 asm region 分配器。

`ra-problem.fixed` 从 asm 的 `fixed` 列表生成。

fixed vreg：

- 预着色；
- unspillable；
- duplicate preg 报错；
- 保留寄存器报错；
- 冲突时 spill 其他 vreg。

temp 的非 fixed vreg：

- 普通 vreg；
- 可 spill；
- 参与通用分配。

---

## 8. materialize

### 已着色 asm vreg

```text
asm-name -> preg
```

### spilled asm vreg

普通 spill 槽已经在 `spill-map` 里。materialize：

1. 从当前点空闲候选寄存器里选 scratch；
2. asm 前 `load scratch, spill-slot`；
3. raw instr 里的 asm-name -> scratch；
4. asm 后 `store spill-slot, scratch`。

fixed vreg 不可 spill。

因为 asm vreg 都互相干涉，多个 spilled asm vreg 需要不同的 scratch；不足即 diagnostic。

最终 asm：

```scheme
(asm src
     (effects (:memory ...))
     (instrs ((datum src) ...)))
```

raw instrs 中：

- 没有 asm-name；
- 没有 vreg；
- 只有 preg / immediate / CSR / symbol；
- 没有 `fixed-reg`；
- 保持 native 操作数顺序。

---

## 9. emit / image

final asm 输出成 raw item：

```scheme
(raw (datum src))
```

- 不做 operand 重排；
- 不做 vreg 替换；
- 不发射 fixed-reg；
- 不做 ABI 展开。

`image` 对 `raw` item 直接交给 upstream backend。

普通 emit 生成的 `(insn ...)` 仍走现有转换；`raw` 是另一条路径。

---

## 10. asm-analysis

纯函数：

```scheme
(asm-analysis bind fixed instrs)
  -> (values reads writes required-effects)
```

输入：

```scheme
bind   : asm-name -> vreg-id
fixed  : vreg-id -> preg
instrs : native raw datums
```

处理：

1. 用 `riscv-api` 的 `riscv-instruction-reads` / `riscv-instruction-writes` / `riscv-instruction-effect`；
2. asm-name -> vreg-id；
3. fixed vreg 加入 writes；
4. 校验 effects 覆盖；
5. 校验 raw instr 中无物理寄存器（x0 除外）；
6. 校验 temp 读前已定义、out/inout 被写；
7. 返回 reads/writes。

`core verify` 可以重算并对比，防止 core IR 的 reads/writes 被写错。

---

## 11. 编译流

```text
rt syntax
  -> parse
       fixed-reg 提升为 fixed
       effects 解析
       asm-name 保持 region-local
  -> check
       asm type = 第一个 out/inout 类型
  -> storage
       只分类 rt 变量；asm 不产生新的 storage 分类
  -> lower
       in/out/inout -> 复用变量 vreg
       temp -> 新 asm-local vreg
       asm-analysis -> reads/writes/effects
       生成 core asm
  -> core verify
  -> cfg
  -> liveness
       asm 用 reads/writes，和普通指令一样
  -> interference
       普通事件 + asm all-vregs clique
       fixed -> ra-problem.fixed
  -> allocate
       通用 simplify/select
  -> materialize
       asm-name -> preg
       spilled asm vreg -> scratch load/store
  -> final IR
       asm 无 bind/fixed/vreg
  -> emit
       asm -> raw native item
  -> image
```

---

## 12. v1 限制

1. `fixed-reg` 只允许钉 `temp`。
   - 因为 fixed 活跃范围是整个 asm；
   - 钉 `in/out/inout` 会把 precolor 扩散到整个函数。

2. `in/out/inout` 只允许引用 vreg-backed scalar 变量。
   - 聚合、取地址标量、全局变量没有 vreg；
   - 需要它们时先引入显式内存约束，而不是在 asm 边界复制。

3. inline asm 禁止：
   - label / branch / jump / call / ret / mret / sret；
   - `la`；
   - 普通指令里的物理寄存器（`x0` 除外）。

4. `fixed-reg`：
   - 只接受 GPR；
   - `x1–x31` 可钉，包括 `x23–x27` ABI 固定角色和 `s7–s11` 等别名；
   - `x0` 不可钉；
   - fixed temp 可作为物理寄存器输入（读前不要求 asm 内先定义）；
   - 同块 duplicate preg 报错；
   - 钉到 ABI 固定角色并修改它等于显式改变 ABI 状态，由 runtime 保证语义。

5. effects：
   - parser 接受 `:memory-read` / `:memory-write` / `:memory` / `:trap` /
     `:csr-read` / `:csr-write` / `:csr` 这些表面 token；
   - 当前 `asm-analysis.rkt` 只校验 `:memory-read` / `:memory-write` 覆盖；
     其余 token 尚未实现，会产生 `unknown asm effect` diagnostic；
   - `:memory` / `:csr` 的“读 + 写”语义是后续扩展项。

---

## 13. 测试

### 数据级

- bind 名字复用变量 vreg，lower 不产生边界 mov；
- temp 创建新 vreg；
- fixed 从 raw instrs 提升；
- reads/writes 与 raw instrs 一致；
- out/inout 无写 -> diagnostic；
- in 被写 -> diagnostic；
- out 被读 -> diagnostic；
- raw 指令出现物理寄存器 -> diagnostic；
- fixed 非 temp -> diagnostic；
- duplicate fixed / reserved preg -> diagnostic；
- effects 缺失 -> diagnostic。

### 后端级

- asm vreg 进入普通 liveness；
- asm all-vregs clique；
- fixed 预着色、unspillable；
- spilled asm vreg 的 scratch load/store；
- final asm raw 无 vreg。

### QEMU

最小 UART 例子：

```scheme
(asm
  (bind ((temp uart (addr))
         (temp ch (b8))))
  (effects :memory-write)
  (li uart #x10000000)
  (li ch 65)
  (fixed-reg uart x31)
  (store 1 uart 0 ch))
```

输出 `A`，boot 再输出 `OK`，检查 `AOK`。

---

## 14. 实施顺序

| 阶段 | 内容 |
|---|---|
| A1 | `rt-asm.md` / typed AST asm / bind / fixed / effects / raw instr |
| A2 | lower：复用变量 vreg、temp 新 vreg、asm-analysis、core asm |
| A3 | verify：bind/fixed/effects/raw/方向/读写 |
| A4 | liveness + interference：reads/writes、asm clique、fixed precolor |
| A5 | materialize + emit + image：preg 替换、spill scratch、raw item |
| A6 | 测试 + QEMU `AOK` |

A1–A6 已实现并接入前端：parse 从 raw instrs 提升 `fixed-reg` 到 typed AST 的
`fixed` 字段，check 推导 asm 表达式类型，storage 不新增分类，lower 复用/创建
vreg 并调用 asm-check，后端完成 liveness/interference/materialize/emit/image。
memory effects 由 `asm-analysis.rkt` 的小型助记符表检查（当前仅
`:memory-read` / `:memory-write`），因为 upstream `instruction-effects` 只报告
寄存器/CSR。
