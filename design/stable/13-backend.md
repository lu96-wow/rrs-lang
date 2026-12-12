# 13 · 后端：BIR → 机器码 → 镜像

> `08` 把两个 profile 收敛到 BIR。本文定义 BIR 之后的那一段：指令选择、度量、编码、镜像落盘，
> 以及它与 `riscv-compiler` 的契约。
>
> **本文不重复指令编码、伪指令展开与寄存器读写集**：那些是 `riscv-compiler` 的对外 API
> （`07 §5.4` 已引用 `tools/instruction-effects`）。本文只定义"谁在什么时候用哪个 API、
> 布局由谁算、地址在什么时候定下来"。
>
> 待定项见 `T5`；v1 的脚手架取舍见 §8 与 `changes/0010`。

---

## 1. 分工

```
BIR ──[本文 §4–§5]──> code + data-items ──[riscv-compiler]──> 段字节
                        │                    layout / check / bind-labels / encode
                        └── 度量结果 ──> layout link（`11 §4.2`）
```

| 层 | 负责 | 明确不负责 |
|---|---|---|
| 前端（`01`/`07`/`08`） | 槽归属、帧布局、块与跳转形式、vasm 块、模块与类型 | 指令编码、字节序、重定位 |
| **本文（后端）** | BIR→native 映射、帧寻址、scratch 分配、代码/数据布局与顺序、镜像落盘 | label 地址求解、编码 |
| `riscv-compiler` | 指令编码、`instruction-size`、伪指令展开（`li`/`la-*`/`branch-*`/`jump-*`）、段内度量、label 绑定、数据项、`link-file` | 选择跳转形式、帧布局、段基址、产物格式 |
| `layout`（`11`） | 段（region）基址/大小/对齐、`place`、`layout-bind`、绝对地址 | 指令序列 |

**E1** 两个 profile 共用同一条 BIR→native 与 code 发射路径，不按 profile 分叉；差异只在上游（类型系统与可用形式）。

**前端自己布局**的含义：帧内槽偏移、`frame-size`、块顺序、`falls`、每条控制转移用哪种形式（近/远）、段归属与顺序，全部由前端决定。`riscv-compiler` 的 `layout` 只度量位置，`check` 只检查已选形式，**不改尺寸、不做松弛**。

**machine 视图**：BIR 槽分配前先建立确定性的扁平位置（SlotIndex）：

```text
BIR block × 指令顺序
  -> minstr(pos, uses, defs, clobbers)
  -> CFG liveness
  -> live intervals
  -> interval 干涉图
  -> slot-regs 着色 / 局部 spill
```

`slot-regs` 以一个 live interval 为分配单位：同一个槽仍只选一个 home 寄存器；
未着色的 interval 留在帧槽，并在 home/memory 边界插入 `i-spill` / `i-reload`。
每条指令处 home 是否生效由 `bir-code.instr-homes` 表示。

`i-asm` 在 machine 视图中展开为 `asm` 主事件 + `asm-start`/`asm-sub`/`asm-end`
事件；asm vreg 与 BIR 槽进入同一个 live interval / 图着色问题。vreg 身份仍只属于
当前 asm 表达式，跨 asm 的值走 rt 槽。配色结果写入 `bir-code.asm-colors`，
由 `asm-region/lower` 做 native 化。

每条 BIR 指令在发射时记录 `(code, instruction, code-relative-offset)` mark；`code-offset-map` 在 link 后把它解析为：

```text
absolute address | section offset | flat image offset
```

该映射进入 `image-result.code-map`，是后续 source loc / debug info 的落点。所有 BIR 指令都携带 `src` 并进入 `code-position.src`；`i-asm` 的块内 raw 指令还各自携带 `asm-instr.src`，展开后的每条 native 行以 `native-line(rel, datum, src)` 进入 mark 与 `asm-listing`。


---

## 2. 目标与确定性

| 项 | v1 取值 | 出处 |
|---|---|---|
| target | `target-rv64-all`（RV64 + 全部非 RV32 扩展），扩展集在驱动里写死，不随环境变化 | 本节 |
| 端序 | little | `riscv-compiler` 固定 |
| 压缩指令 | **不发射**（`c.*` 只由 `padding-bytes` 产生 2 字节 `nop`） | §8 |
| code 段填充 | `nop` | `riscv-compiler/TARGET.md` |
| data/hole 段填充 | `0` / 无字节 | `riscv-compiler/USAGE.md §6` |

**E2** 相同 BIR + 相同 `layout` ⇒ 相同的指令序列、相同的 label 表、相同的字节。顺序只看 §6 的固定规则（模块拓扑序 → 源码序 → 区内首次使用序），不看 hash 遍历。

---

## 3. 寄存器

| 物理 | 角色 | 谁维护 |
|---|---|---|
| `s11` | `sfp` 当前帧基址 | `04`（调用者建帧推进，被调不改） |
| `s10` | `ap` 分配指针 | `04`/`06` |
| `s9` | `lim` 分配上限 | `04`/`06` |
| `s8` | `slim` 段上限 | `04` |
| `s7` | `seg` 当前段基址 | `04` |
| `a0–a7`、`t0–t6`、`s0–s6` | scratch（全部 caller-clobber） | 指令选择内部短生命期 |
| `x0` | 零 | — |
| `sp` | 预留（v1 只保证有效，不参与帧） | `rt.init` |
| `ra` | 不用于调用/返回（`04` 用 `SFP[0]`） | — |

- **E3** 选择器**不得**分配 `s7–s11`、`sp`、`ra`；`asm` 块的 `(fixed-reg vreg preg)` 与本文表格不一致即为编译错误。同一 `asm` 块内两个 vreg 钉同一 `preg` 也是编译错误（`07 §5.1`）。
- `asm` 的 vreg/fixed 作用域是单个 asm region；不同 asm 块不共享 vreg，也不共享颜色保留。fixed vreg 默认 live 到 region 结束，避免 fixed 的最后使用点分析。
- `fixed-reg` 当前只接受 GPR；`x0`/`ra`/`sp` 保留，不能钉住。`x3`–`x31` 可钉，包括 `s7–s11`；钉到固定角色寄存器时由使用者保证不破坏该角色。
- asm 指令操作数只允许 vreg；物理寄存器只能出现在 `fixed-reg` 声明里。vreg 名不得与物理寄存器同名。分配器只处理 vreg，`fixed-reg` 把 vreg 钉到物理寄存器，避免“指令文本一个身份、效果分析另一个身份”的不一致。`x0`/`zero` 作为常量零是唯一例外。
- `ra` 不参与调用/返回：link 操作数一律写 `x0`，返回地址进 `SFP[0]`（**C4**），因此 `ra` 不承载活值。
- vasm 声明的 `uses`/`defs`/`effects` 在降到 native 后，用 `instruction-effect` / `instruction-read-registers` / `instruction-write-registers` / `instruction-csr-reads` / `instruction-csr-writes` 逐条复核（`07 §5.4`）；不透明 vreg 名原样透传，因此 vasm 的虚拟名可以直接查。
- A 扩展和 Zicsr 走同一 GPR/vasm 路径：AMO、LR/SC、CSR、`fence`/`fence.i`、`ecall`/`ebreak` 直接编码，`(effects ...)` 必须覆盖内存/CSR/trap 实际效果。向量 V 不在这条路径上，见 `T5`。
- 调用点的 clobber 集合 = 上表 scratch 全体 ∪ `asm` 块声明的 effects；因为 `C2` 规定没有 callee-saved scratch，不需要保存/恢复。

---

## 4. 帧与地址

### 4.1 帧寻址

- 帧基址恒为 `sfp`（`s11`）；槽偏移相对 `sfp`，与 `layout` 的 `ptr-base`/`raw-base`/`val-base` 同口径。
- 帧头固定：`0` = `SFP[0]` 返回地址、`8` = `SFP[1]` layout 指针、`16` = `SFP[2]` 父帧段内偏移（**M6**）。
- 所有帧访问一律走 `la-frame rd s11 off #:scratch …`：`off ∈ [-2048, 2047]` 时是 `addi`，否则自动展开为 `li tmp, off; add rd, s11, tmp`。**不手写大偏移拆解**。
- `load`/`store` 的 `off` 同理；`off` 超出 s12 时先把地址算进 scratch，再以 `off = 0` 访问。

**E4** 帧访问只经 `sfp`（`s11`），不经 `sp`；`la-frame` 的 `base` 参数在此恒为 `s11`。

### 4.2 标量的落位

| 类型 | 帧槽 | 访问宽度 |
|---|---|---|
| `b8` / `s8` | 1 字节 | `lbu`/`lb`、`sb` |
| `b16` / `s16` | 2 字节 | `lhu`/`lh`、`sh` |
| `b32` / `s32` | 4 字节 | `lwu`/`lw`、`sw` |
| `b64` / `s64` / `addr` / `(ptr τ)` / `lambda-ptr` / `val` | 8 字节 | `ld`/`sd` |
| `bool` | 1 字节 | `lbu` + `andi 1`、`sb` |
| struct / array | 自然尺寸 | 不参与 RA；整体复制/清零走 `i-copy-at` / `i-zero`，字段标量按宽度访问 |
| `void` / `never` | 不占槽 | — |

- 帧槽按真实宽度布局；BIR 值统一为 64 位规范值。
- `slot-load` 按类型扩展；`slot-store` 按类型截断；home 寄存器保持 canonical。
- `bool` 的存储是 0/1 的 1 字节；分支以 `≠0` 为真。
- 聚合类型按 `align` 在 raw 区对齐放置（`08 §4.1`），内部字段用自然宽度；**R11** 保证聚合内没有 `val`。
- 聚合复制/清零按字节序列发射（`lbu`/`sb`），因此支持未对齐/显式布局；聚合槽不参与寄存器分配。

### 4.3 绝对地址

| 用途 | 形式 |
|---|---|
| 常量 | `li rd imm`（任意 64 位，`li-size` 精确度量） |
| 代码/数据符号地址 | `la-pcrel rd (chain)`（±2 GiB，**R2**） |
| `(at …)` 区外地址 | `li rd imm`（layout 已给出绝对数值） |
| 运行期重定位 | **不存在** |

**E5** 绝对地址只以三种形态出现：`li` 立即数、`la-pcrel` 的结果、数据项里的 `(value 8 expr)`；不产生任何运行期重定位。

vasm（`07 §5.1`）里的 `(la d sym)` 在发射层展开为 `la-pcrel`；需要固定上界时用 `la-pcrel-li-add`（rv64 40 B，短出部分由 `encode` 补 `nop`）。`(li d imm)` 直接对应 `li`。

---

## 5. BIR → native

`t` 表示任取一个 scratch（§3），`off` 按 §4.1 展开。

| BIR | native | 备注 |
|---|---|---|
| `(const dst imm)` | `li dst imm` | 64 位立即数 |
| `(const dst sym)` | `la-pcrel dst (chain)` | `sym` 是 module symbol / 布局符号 |
| `(mov dst src)` | `addi dst src 0` | |
| `(load size dst addr off)` | `la-frame` + `ld/lw/lh/lb`（有符号）或 `lwu/lhu/lbu`（无符号），`off=0` | `size` 与类型符号性决定助记符 |
| `(store size addr off src)` | `la-frame` + `sd/sw/sh/sb` | |
| `(i-copy-at dst src size)` | 从两个地址槽加载地址，逐字节 `lbu`/`sb` | 聚合整体复制 |
| `(i-zero dst type)` | 对聚合槽逐字节 `sb x0` | `make-zero` |
| `(binop add/sub/and/or/xor)` | 同名 native | 回绕（`07 §2.1`；**R16 不适用于 `rt`**） |
| `(binop mul/div/rem/divu/remu)` | `mul` / `div` / `rem` / `divu` / `remu` | 直接发 native；除零/`INT_MIN/-1`/溢出按机器结果，不插入 `rt.trap`（`0016`） |
| `(norm dst src type)` | `slli` + `srli`/`srai` | 按 `bnum` 的 width/signedness 规范化；width=64 为 no-op |
| `(binop shl/shr/sar)` | `sll/srl/sra` | 移位量按机器 6 位掩码（§8 P6） |
| `(cmp eq dst a b)` | `sub t a b; sltiu dst t 1` | |
| `(cmp ne …)` | `sub t a b; sltu dst x0 t` | |
| `(cmp lt/ltu …)` | `slt` / `sltu` | |
| `(cmp ge/geu …)` | `slt t a b; xori dst t 1` | |
| `(cmp gt/gtu …)` | `slt dst b a` | |
| `(cmp le/leu …)` | `slt t b a; xori dst t 1` | |
| `(jump l)` | `jump-auipc-jalr x0 t (l)` | §8 P1：v1 全远形式；`t` 是 auipc 基址 scratch |
| `(br cc l)` | `branch-auipc-jalr t cc a b (l)` | 条件按上表取反后跳 |
| `(call sym …)` | `04 §3` 六步 + `jump-auipc-jalr x0 t (entry)` | 需要 4 个 scratch；聚合参数按字节复制，聚合返回追加 sret 实参 |
| `(call-ptr target …)` | rt 不再生成；`lambda-ptr` 调用由类型确定目标，走静态 call | — |
| `(tailcall sym …)` | `04 §5` | 需要同一组 scratch |
| `(tailcall-ptr target …)` | rt 不再生成；尾位置直接 `(tailcall f …)` | — |
| `(ret v?)` | 标量：`04 §4` 四条；聚合：先复制到 hidden sret 指向的槽，再四条返回 | 聚合返回不使用 `a0` |
| `(alloc dst size)` | scheme only：内联 bump + 慢路径；rt 不生成 `i-alloc`（分配器是 runtime 库的 asm，`0030`） | `alloc` 是 scheme 侧 safepoint（`03 §2`） |
| `(box-new/-get/-set)`、`(closure …)`、`(global-get/-set)` | 按 `05` 的对象布局做 `alloc` + 存取 | scheme 侧 |
| `(capture prompt)` | **内联序列**（不以调用实现，见下） | 要复制**本帧**并改 `seg`/`slim`/`sfp` |
| `(resume k v)`、`(prompt-push/-pop)`、`(abort-to-prompt)` | `(call rt.<op> …)` | `04 §7`；这些入口都不返回或只改全局链 |
| `(make-foreign/foreign-ptr)` | `ori` / `andi`（`02 §1` tag `100`） | 各 1 条 |
| `(trap code)` | scheme only；rt 没有语言级 trap（`0030`） | `never`；截断到 prompt（**C11**） |
| `(asm bind effects instr…)` | 直插；`fixed-reg` 按 §3 校验；effects 与实际指令比对 | 不是 safepoint（**R14**） |

- **`capture` 不能是一条 `call`**：它要复制**当前帧**（也就是发出 capture 的那个函数自己的帧），然后改 `seg`/`slim`/`sfp` 并继续在原返回点执行（`04 §7.2`）。若做成调用，被调帧在将被冻结的旧段上，返回时就回到冻结段了。因此它是内联序列：先调用段分配路径（与 `04 §6.3` 同一入口，暂名 `rt.new-segment`；`03 §3.2` 要求段由 GC 统一管理，不另设分配器），此时还未冻结，safepoint 合法；然后整帧复制到新段、写段头、把副本的 `SFP[2]` 置 0 并把 `SFP[0]` 置为 `underflow_entry`（**C7**），最后改 `seg`/`slim`/`sfp`。
- 返回地址（`04 §3` 第 5 步的 `new[0]`）= `la-pcrel t (call-site-label)` 后 `sd t 0(new)`。因此**每个调用点需要一个 label**；capture/resume 点同理（`resume-addr` 是 `C10` 的链接期常量）。
- **E6** 需要“代码内某个位置”的地址时，一律给该位置一个 label，用 `la-pcrel` 取；`resume-addr` 与该 label 同源（等价于 `code-desc.entry + offset`，但不需要算术表达式）。
- 标量 `(call …)` 的结果按 **C9** 留在 `a0`；发射器紧跟一条 `mv dst a0`。聚合返回由 hidden sret 指针写入调用者提供的返回槽，不经过 `a0`。
- 前导 prologue 只做 `val` 区填 `undefined`（**M5**，`all-value-init` 为真时跳过）；因为调用者已经建好帧（**C3**），prologue 不做 `sfp` 调整、不保存任何寄存器。
- 定值检查（`08 §3.3`）已在类型检查阶段完成，后端不再插入初始化。

---

## 6. 代码与数据的布局

### 6.1 代码

- 块顺序 = `lower` 输出顺序 = 模块拓扑序（`12 §8`）× 源码序；`falls` 只声明物理相邻关系（`if`/`while` 的直线布局），`riscv-compiler` 会校验（`broken-fallthrough`）。
- 每个 `code` 一个 label chain；`code-desc.entry` 用该 chain 的地址。
- 每个调用点、capture 点、resume 点各一个点 label（§5 E6）。点 label 不放 block head。

### 6.2 数据项（顺序固定，先 code 后数据）

| 序 | 内容 | 每个的 label |
|---|---|---|
| 1 | 每个 `code` 的 `code-desc`（48 B） | `(…path <code-name> desc)` |
| 2 | 每个 `code` 的 `layout`（§6.3） | `(…path <code-name> layout)` |
| 3 | 类型描述符表（按类型码排序） | `d.types` |
| 4 | 常量池（`05 §1.5`） | `(…path k<n>)`，按首次出现序 |
| 5 | 模块全局槽（`data` / `bss`） | `(…path <section>)` |

- `…path` 表示把模块 path 的各级**拍平**进同一个 chain：`(app start)` 的模块里的 `main` 的 `code-desc` 是 `(app start main desc)`。label chain 不能嵌套（`riscv-compiler` 的 `chain := (name ...)`）。

- 数据项只用 `(label …)` / `(value w expr)` / `(bytes …)` / `(fill …)` / `(pad …)` / `(align …)` / `(reserve n)`（`reserve` 只在 hole 段）。
- `code-desc.name` 在 v1 写 0；调试名走 s-expression listing，不进镜像字节。

### 6.3 描述符的 v1 编码

字段语义见 `03 §1.3`、`04 §2.2`、`05 §1.2`；v1 的字节编码（provisional，`changes/0010 §3`）：

| 描述符 | 大小 | 字段（偏移 0 起，各 8 B） |
|---|---|---|
| `code-desc` | 48 | `entry, frame-size, layout-ptr, n-param, flags, name` |
| `layout` | `80 + 8·n-param` | `size, align, ptr-base, ptr-n, raw-base, raw-n, val-base, val-n, n-param, flags`，随后 `param-slot[i]` |
| `type-desc` | 32 | `kind, ptr-off, n-ptr, name` |

- `param-slot[i]` 是该形参槽**相对 `sfp`** 的字节偏移（已含 24 字节帧头），`04 §3` 第 5 步直接使用；`lambda-ptr` 调用目标由类型确定，不再通过 `code-desc` 读这张表。
- 所有描述符进 `rodata`（`09 §1.1`），`immutable`；GC 只读（**M16**）。

### 6.4 段与 place

`11` 的 region/section 与 `riscv-compiler` 的 segment 对应如下：

| `11` | layout-spec | 备注 |
|---|---|---|
| `text` region | `(segment (kind code) …)` | 各模块的 code 块按拓扑序串在同一 code 段 |
| `rodata` region | `(segment (kind data) …)` | 只读；`binds` 不在这里 |
| `data` region | `(segment (kind data) …)` | 每模块一个 `m/s` 单节链游程 |
| `bss` region | `(segment (kind hole) …)` | `(reserve n)`，不产字节 |
| section `(module, kind)` | `(place <segment> (m/s))` | 头 label = `11 §3.5` 的自动符号名作为**单节链**（名字里含字面 `/`） |
| `(at …)` 符号 | **不建段** | 纯常量，经 `li` / `externs` 使用 |
| `layout-bind` 目标 | `(place …)` 到对应段 | 或被钉住后不计入普通 section 大小（`11 §4.2` 第 1 步） |

- 只有 layout 布局符号用“文本名作单节链”（`m/s`）；代码/描述符/常量池的 label 是普通拍平 chain（`(…path <name>)`），不进入 `layout` 的符号表。
- `layout-spec` 的段基址/对齐直接取 `layout` 的 region；前端不再算一遍。
- **E7** `layout` 是段与地址的唯一真值来源；`layout-spec` 只是它的投影，不引入第二套地址。

---

## 7. 流水线顺序

```
lower                     BIR
  -> select/emit          code + data-items（全部尺寸由形式决定，与地址无关）
  -> measure              riscv-compiler 'layout'（不需要 label 地址）
  -> layout link       size provider = 上一步的 section 度量（`11 §4.3`）
  -> layout-spec          段/place 投影（§6.4）
  -> bind-labels          解析所有 label 与 `(value 8 expr)`
  -> encode               生成段字节
  -> image                段字节 + `(link …)` 表 + 入口（**E9**）
```

**E8** 度量先于 link、编码晚于 link；`bind-labels` 之后不得再改变任何 code/data 尺寸。

这条顺序同时修正 `11 §4.2/§4.3` 的措辞：`text` 大小不是"lower/emit 之前可知"，而是**指令选择之后、`encode` 之前可知**——`instruction-size` / `li-size` 不需要 label 地址，因此没有循环依赖。

---

## 8. v1 脚手架（不是最终设计）

以下取舍只为把架构跑通；每条都有退出条件，登记在 `changes/0010`，收敛去向在 `T5`。

| # | v1 做法 | 为什么先这样 | 退出条件 / 正解 |
|---|---|---|---|
| P1 | 所有跳转/分支用远形式（`jump-auipc-jalr` 8 B、`branch-auipc-jalr` 12 B），不做松弛 | 免掉 link 定点迭代与 `11 §4.5` 接口 | 代码尺寸成为约束时：按 `fits-*` 分级 + 可重入 link |
| P2 | 不发射压缩指令 | 尺寸可预测，确定性简单 | 与 P1 一起做 |
| P3 | 每个调用点/capture 点一个 label | `la-pcrel` 只接受 chain | 若 `SFP[0]` 改存段内偏移则省 label，但那动 `C6`，不在 v1 |
| P4 | 镜像 = 段字节 + link 表 + 入口地址（flat），不做 ELF | 最小可启动面 | 需要加载器/GDB/多段权限时写 ELF 头 |
| P5 | 除零/`INT_MIN/-1`/溢出不插入检查，按 RV64 机器结果 | 控制权交给 rt 使用者（`0016`） | 已定；需要检查时用户自己写 helper |
| P6 | 移位量不检查范围，直接用机器 6 位掩码 | 少一条检查 | 语言层若要求 `trap`，加检查 |
| P7 | ~~帧内标量统一 8 字节读写~~ | 已退出：改为按类型真实宽度布局（`0018`） | — |
| P8 | 无独立寄存器分配：scratch 在指令选择内部固定轮转 | BIR 无虚拟寄存器（**R13**） | 引入 vreg 层或需要跨块分配时 |
| P9 | `alloc` 内联 bump + `call rt.alloc` 慢路径 | scheme 侧；rt 分配器是 runtime 库 asm（`0030`） | GC 落地后按 `T2` 重做慢路径 |
| P10 | 标量 `call` 结果按 **C9** 留在 `a0`，紧跟 `mv dst a0`；聚合返回写 hidden sret 槽 | `08 §5` 的 `(call sym new-frame)` 没有结果字段 | 给 `call` 加显式结果槽（改 `08`） |

---

## 9. 不变量

**E1** 两个 profile 共用同一条 BIR→native 与 code 发射路径，不按 profile 分叉。
**E2** 相同 BIR + 相同 `layout` ⇒ 相同指令序列、label 表与字节；顺序只看 §6 规则。
**E3** 选择器不分配 `s7–s11`/`sp`/`ra`；`asm` 的 `fixed-reg` 与 §3 表一致，冲突即编译错误。
**E4** 帧访问只经 `sfp`（`s11`）+ `la-frame`，不经 `sp`。
**E5** 绝对地址只以 `li`、`la-pcrel` 结果、数据项 `(value 8 …)` 出现；无运行期重定位。
**E6** 需要“代码内某个位置”的地址时，一律给该位置一个 label，用 `la-pcrel` 取；`resume-addr` 与该 label 同源（等价于 **C10** 的 `code-desc.entry + offset`）。
**E7** `layout` 是段与地址的唯一真值来源；`layout-spec` 只是投影。
**E8** 度量先于 link、编码晚于 link；`bind-labels` 之后尺寸冻结。
**E9** 镜像只由 `build` 的段字节 + `link` 表 + 入口地址组成，不存在第三种真值来源。
