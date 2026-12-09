# RISC-V ABI 原始资料（本地副本，不入库）

> **目标架构：RISC-V（RV32 / RV64），默认 ABI：ILP32D / LP64D。**
> 这不是 x86-64 System V。x86 的返回地址压栈、red zone、`rbp` 帧记录、
> eightbyte 聚合分类等规则都不能直接套到 RISC-V 上。
>
> 抓取日期：2026-12-08。
>
> - RISC-V psABI：`v2.0-rc1`，commit `d1085d8b6cbd794c1a2be5dc03df7bfd3eea66db`
>   （2026-12-03，125 页）。
> - GCC：`master`，commit `1a0ceb01354d5ec7467672eff5017c5977f38775`。
> - LLVM：`main`，commit `285c31315a7527f356067767c62ab20a6e578b06`。
>
> psABI 2.0 还是 **pre-release**，引用时以本地副本和上面的版本为准。

这个目录是本机的研究资料副本，位于 `refs/` 下，作为本机资料保存，不随仓库
分发。本文件既是目录索引，也是面向“分段栈 / 有界延续 / 帧布局”项目的
RISC-V ABI 摘要；**原始规则以 `psabi/` 和 PDF 为准**。

## 目录

- `riscv-abi.pdf` — 官方 `riscv-abi.pdf`，v2.0-rc1 构建，125 页。
- `riscv-abi.html` — 同一套规范的渲染 HTML（来自 RISC-V psABI 的 GitHub Pages）。
- `riscv-abi.txt` — `elinks -dump` 出来的纯文本，便于 `grep`。
- `psabi/` — psABI 的 AsciiDoc 源文件（v2.0-rc1）：
  - `riscv-cc.adoc` — 调用约定（寄存器、栈、参数、变参、类型布局）。
  - `riscv-elf.adoc` — ELF 目标文件、code model、重定位、TLS、属性。
  - `riscv-dwarf.adoc` — DWARF 寄存器编号与展开相关定义。
  - `riscv-atomic.adoc` — C/C++ 原子操作到 RISC-V 指令的映射。
  - `riscv-rtabi.adoc` — 运行时 helper ABI（目前内容很少）。
  - `introduction.adoc`、`preamble.adoc`、`prelude.adoc`、`policy.md`、
    `vector_type_infos.adoc`、`UPSTREAM-README.md`、`Makefile`、`LICENSE`。
- `src/` — RISC-V 相关编译器的关键实现源码（比规范更具体）：
  - `gcc-riscv.h`、`gcc-riscv.cc` — GCC RISC-V 后端；参数分类、帧布局、
    prologue/epilogue、callee-saved 寄存器保存。
  - `llvm-RISCVCallingConv.cpp` — LLVM 的 `CC_RISCV` / `RetCC_RISCV` 实现。
  - `llvm-RISCVCallingConv.h`、`llvm-RISCVCallingConv.td` — 调用约定声明与
    callee-saved 寄存器集合。
  - `llvm-RISCVRegisterInfo.td` — 寄存器定义、ABI 名称、寄存器类。
  - `llvm-RISCVFrameLowering.cpp` — 栈帧布局、prologue/epilogue、
    callee-saved 寄存器保存/恢复。
  - `llvm-RISCVISelLowering.cpp` / `.h` — `LowerFormalArguments`、
    `LowerCall`、`LowerReturn` 等调用约定落地点。
  - `llvm-CallingConv.h`、`llvm-CallingConvLower.h` — LLVM 通用调用约定框架，
    与目标无关，保留用于理解 `CCAssignFn` / `CCState`。
- `web/` — 网页文档的 HTML 与纯文本抽取：
  - `gcc-RISC-V-Options.*` — GCC 的 `-mabi`、`-march`、code model、
    stack-clash 等选项。
  - `gccint-*.txt` — GCC internals 中与 ABI/帧/参数/异常/变参相关的章节。
    这些是**架构无关**的机制说明，里面偶尔有 x86 例子，但规则本身仍适用；
    RISC-V 的具体规则以 `psabi/riscv-cc.adoc` 为准。
  - `gcc-Optimize-Options.*`、`gcc-Code-Gen-Options.*` — 优化/代码生成选项。
  - `llvm-*.txt` — LLVM LangRef、CodeGenerator、StackMaps、Statepoints、
    GC、异常处理、后端编写等文档。
  - `itanium-cxx-abi*.txt` — Itanium C++ ABI（RISC-V 的 C++ ABI 仍以它为基础）。

## 先读哪几节

| 关心的问题 | 直接看 |
|---|---|
| 整数/浮点/向量寄存器谁保存 | `psabi/riscv-cc.adoc` §1 “Register Convention” |
| 帧指针、CFA、标准 frame record | `psabi/riscv-cc.adoc` §1.2 “Frame Pointer Convention” |
| 参数怎么分、结构体怎么传 | `psabi/riscv-cc.adoc` §2.1 “Integer Calling Convention” |
| 浮点参数、FP 结构体 | `psabi/riscv-cc.adoc` §2.2 “Hardware Floating-Point Calling Convention” |
| 变参、`va_list` | `psabi/riscv-cc.adoc` §4.6 “va_list, va_start, and va_arg” |
| C 类型大小/对齐/位域 | `psabi/riscv-cc.adoc` §4 “C/C++ Type Details” |
| ABI 名字、默认 ABI、`-mabi` | `psabi/riscv-cc.adoc` §2.7–2.8；`web/gcc-RISC-V-Options.txt` |
| ELF header、`e_flags`、重定位、TLS | `psabi/riscv-elf.adoc` |
| code model、PC 相对寻址 | `psabi/riscv-elf.adoc` §1 “Code Models” |
| DWARF 寄存器编号、展开 | `psabi/riscv-dwarf.adoc` |
| 原子操作/内存序 | `psabi/riscv-atomic.adoc` |
| 编译器实际怎么实现 | `src/gcc-riscv.cc`、`src/llvm-RISCVCallingConv.cpp`、`src/llvm-RISCVFrameLowering.cpp` |

## RISC-V ABI 速查

### 1. 寄存器约定

整数寄存器（`psabi/riscv-cc.adoc` §1.1）：

| 寄存器 | ABI 名 | 含义 | 跨调用保留？ |
|---|---|---|---|
| x0 | `zero` | 常量 0 | 不可变 |
| x1 | `ra` | 返回地址 | 否 |
| x2 | `sp` | 栈指针 | 是 |
| x3 | `gp` | 全局指针（relaxation 用） | 不可分配 |
| x4 | `tp` | 线程指针（TLS） | 不可分配 |
| x5–x7 | `t0`–`t2` | 临时寄存器 | 否 |
| x8–x9 | `s0`–`s1` | callee-saved | 是 |
| x10–x17 | `a0`–`a7` | 参数寄存器 | 否 |
| x18–x27 | `s2`–`s11` | callee-saved | 是 |
| x28–x31 | `t3`–`t6` | 临时寄存器 | 否 |

浮点寄存器（`psabi/riscv-cc.adoc` §1.3）：

| 寄存器 | ABI 名 | 含义 | 跨调用保留？ |
|---|---|---|---|
| f0–f7 | `ft0`–`ft7` | 临时 | 否 |
| f8–f9 | `fs0`–`fs1` | callee-saved | 是* |
| f10–f17 | `fa0`–`fa7` | 参数 | 否 |
| f18–f27 | `fs2`–`fs11` | callee-saved | 是* |
| f28–f31 | `ft8`–`ft11` | 临时 | 否 |

\* 只有值不超过当前 ABI 的 `ABI_FLEN` 时，`fs0`–`fs11` 才保证被保留。
在纯整数 ABI（ILP32/LP64）下，浮点寄存器全部视为临时寄存器。

向量寄存器（标准调用约定，`psabi/riscv-cc.adoc` §1.4）：

- `v0`–`v31`、`vl`、`vtype`、`vxrm`、`vxsat` 都是 caller-saved。
- 标准 CC **不用**向量寄存器传参数/返回值；要用向量寄存器传参，必须使用
  vector calling convention variant。variant 中 `v0` 传第一个 mask 参数、
  `v8`–`v23` 传数据参数，`v1`–`v7` 和 `v24`–`v31` 是 callee-saved。
- `vstart` 在进入/返回过程时约定为 0；显式写非零 `vstart` 的代码必须在
  返回或调用别人之前清零。
- `vl`/`vtype`/`vxrm`/`vxsat` 不跨调用保留，进入时值未定义。

### 2. 栈与帧

来自 `psabi/riscv-cc.adoc` §2.1（除非特别说明）：

- `sp` = x2，栈向**低地址**增长。
- 标准 ABI 要求 `sp` 在过程入口按 **128-bit（16 字节）** 对齐；标准 ABI 代码
  在过程执行期间也必须保持 `sp` 对齐。ILP32E 只要求 32-bit（4 字节）对齐。
- 入口时第一个栈参数在 `sp + 0`，后续栈参数在更高地址。
- **没有 red zone。** 过程不能依赖“地址低于 `sp` 的栈数据”在调用后仍然有效。
  这跟 x86-64 SysV 的 128 字节 red zone 完全不同。
- 栈参数的对齐是 `max(type alignment, XLEN)`，但不超过栈对齐。
- `ra` = x1 是返回地址寄存器；返回地址**不在栈上**。叶子函数可以完全不保存
  `ra`。
- `s0`–`s11` 必须跨调用保留；`a0`–`a7`、`t0`–`t6` 不保留。
- 帧指针是可选的；如果存在，**必须在 x8（`s0`）**，且 `s0` 仍然是
  callee-saved。

标准 frame record（`psabi/riscv-cc.adoc` §1.2）：

- prologue 之后，`fp` 指向 CFA（Canonical Frame Address），也就是进入当前过程
  时的 `sp` 值。
- 返回地址和上一层 `fp` 位于当前 `fp` 之前：
  - RV64：`ra` 在 `fp - 8`，上一层 `fp` 在 `fp - 16`。
  - RV32：`ra` 在 `fp - 4`，上一层 `fp` 在 `fp - 8`。
- 链表的“下一层”指针指向更低的地址；链尾的 next 为 `NULL`。
- 平台可以选择不维护 frame chain，或只对非叶子函数维护。不要假设所有
  RISC-V 代码都有标准 frame record。

> 注意方向：x86-64 SysV 的返回地址在 `rbp + 8`、旧 `rbp` 在 `rbp`；
> RISC-V 的标准 frame record 在 `fp` **下面**。这是不能照搬的地方之一。

### 3. 参数与返回值

整数调用约定（`psabi/riscv-cc.adoc` §2.1）：

- 8 个整数参数寄存器 `a0`–`a7`；前两个 `a0`/`a1` 也用于返回值。
- 不超过 XLEN 位的标量：一个参数寄存器，或没有寄存器时按值入栈。
- 2×XLEN 位的标量：一对参数寄存器，低有效位在低编号寄存器；只剩一个寄存器
  时，低半在寄存器、高半在栈。
- 超过 2×XLEN 位的标量：按引用传递，参数列表里替换成地址。
- 聚合（struct/union/array）：
  - 总大小 ≤ XLEN：一个寄存器，字段按内存布局摆放。
  - 总大小 ≤ 2×XLEN：一对寄存器，低地址的 XLEN 块在低编号寄存器。
  - 超过 2×XLEN：按引用传递。
  - C++ 中有非平凡拷贝构造/析构/vtable 的聚合也按引用传递。
- 固定长度向量按聚合处理。
- 空 struct/union 参数/返回值在 C 中可被忽略（非标准扩展）；C++ 中不是。
- 按引用传递的参数可以被 callee 修改。
- 返回值按“同类型的第一个具名参数”的方式返回；如果该参数会按引用传递，
  调用者分配返回值内存，并把地址作为隐式第一个参数传入。
  **规范明确说：不要求函数返回时 `a0` 仍然持有这个地址，软件不能依赖它。**
- 变参：
  - 变参默认按整数调用约定传递，浮点变参不走 FP 寄存器。
  - 2×XLEN 对齐且大小 ≤ 2×XLEN 的变参放在**对齐的**寄存器对（偶数编号开头），
    或按值入栈。
  - 一旦某个变参走了栈，后续所有参数都走栈；最后一个参数寄存器可能空着。
  - `va_list` 的表示与 `void*` 相同，指向按整数调用约定排列的变参序列。
  - 有寄存器变参时，函数在入口 `sp` 下方构造 varargs save area。

硬件浮点调用约定（`psabi/riscv-cc.adoc` §2.2）：

- 增加 `fa0`–`fa7` 八个 FP 参数寄存器；`fa0`/`fa1` 也用于返回。
- 浮点值尽量走 FP 寄存器，不管整数寄存器是否用完。
- 变参仍按整数调用约定，不走 FP 寄存器。
- 窄于 `FLEN` 的浮点值放入 FP 寄存器时要 1-extended（NaN-boxed）到 `FLEN`。
- 只含一个浮点实数的 struct 按单个浮点实数处理；含两个浮点实数的 struct
  用两个 FP 寄存器；含一个浮点 + 一个整数的 struct 可以用一个 FP + 一个
  整数寄存器；union 永远不 flatten，按整数调用约定。
- `fs0`–`fs11` 只在值不超过 `ABI_FLEN` 时保证保留。

`_BitInt(N)`、位域、`char`、`long double` 等细节见
`psabi/riscv-cc.adoc` §4。要点：

- `char` 是 **unsigned**（x86-64 SysV 默认是 signed）。
- `long double` 是 IEEE binary128（16 字节，16 字节对齐）。
- `__int128` 在 LP64 下是 16 字节、16 字节对齐。
- Linux 下 `wchar_t` 是 signed 32-bit，`wint_t` 是 unsigned 32-bit。
- 位域按 little-endian 风格打包；跨其整数类型对齐边界时补齐。

### 4. ABI 变体

`psabi/riscv-cc.adoc` §2.7–2.8：

- ILP32、ILP32F、ILP32D、ILP32E。
- LP64、LP64F、LP64D、LP64Q。
- RV64ILP32* 是实验性的。
- 推荐默认：
  - RV32G → **ILP32D**
  - RV64G → **LP64D**
- `*F` 需要 F 扩展，`*D` 需要 D 扩展，LP64Q 需要 Q 扩展。
- `-march` 和 `-mabi` 是两件事：ISA 有 D 扩展不代表 ABI 用 D 寄存器传浮点。
  例如 `-march=rv64ifd -mabi=lp64` 仍然使用整数寄存器传浮点参数/返回值。
- ILP32E：只有 x0–x15，6 个参数寄存器 `a0`–`a5`，2 个 callee-saved
  `s0`–`s1`，栈只要求 32-bit 对齐；不能和 D 扩展一起用。
- RV64ILP32*：指针 32-bit、XLEN 64-bit，指针在寄存器/栈中符号扩展；
  实验性，不建议作为默认。

ELF `e_flags`（`psabi/riscv-elf.adoc` §10.1）：

| 位 | 含义 |
|---|---|
| bit 0 | `EF_RISCV_RVC`：允许 16-bit 指令对齐 |
| bits 1–2 | `EF_RISCV_FLOAT_ABI_*`：soft=0、single=2、double=4、quad=6 |
| bit 3 | `EF_RISCV_RVE`：E ABI |
| bit 4 | `EF_RISCV_TSO`：需要 RVTSO 内存序 |
| bit 5 | `EF_RISCV_RV64ILP32`：RV64ILP32* ABI |

链接器会拒绝 float ABI 不一致的目标文件；RVC/TSO 可以合并。不要混用
soft-float 和 hard-float 目标文件。

### 5. DWARF 与展开

`psabi/riscv-dwarf.adoc`：

- DWARF 寄存器编号：
  - 0–31：`x0`–`x31` 整数寄存器。
  - 32–63：`f0`–`f31` 浮点寄存器。
  - 64：alternate frame return column（信号处理展开用）。
  - 96–127：`v0`–`v31` 向量寄存器。
  - 4096–8191：CSR（CSR 编号 + 4096）。
- 返回地址列是 `ra`（x1，DWARF 编号 1）；CFA 是调用点的 `sp`。
- 标准 frame record 的 `fp`/`ra` 位置见 §2。
- GCC 的 `DWARF_CIE_DATA_ALIGNMENT` 在 RISC-V 上是 `-4`；`EH_RETURN_DATA_REGNO`
  使用 `a0`–`a3`，`EH_RETURN_STACKADJ_RTX` 使用 `a4`（见 `src/gcc-riscv.h`）。
- DWARF 用于调试/展开；**精确 GC 仍然需要编译器生成的帧内槽位图**
  （哪些槽是 Scheme 指针、哪些是 raw/code pointer）。不要把 DWARF 当成
  GC map。

### 6. ELF、code model、重定位、TLS

`psabi/riscv-elf.adoc`：

- RISC-V 没有“任意 32-bit 立即数地址”指令，地址要靠指令组合或常量池：
  - `medlow`：`lui` + `addi`/load/store，覆盖 RV32 全空间或 RV64 低 2 GiB +
    高 2 GiB。
  - `medany`：`auipc` + `addi`/load/store，PC 相对 ±2 GiB。
  - PIC：非局部符号走 GOT。
  - `large`：RV64 常量池，覆盖全 64-bit 地址空间；不能和 PIC 一起用。
- 函数调用通常是 `auipc ra, %pcrel_hi(sym)` + `jalr ra, %pcrel_lo(...)`；
  相关重定位是 `R_RISCV_CALL_PLT`（`R_RISCV_CALL` 是它的 deprecated alias）。
- 常用重定位：
  - `R_RISCV_32` / `R_RISCV_64`
  - `R_RISCV_PCREL_HI20` + `R_RISCV_PCREL_LO12_I` / `_S`
  - `R_RISCV_GOT_HI20`
  - `R_RISCV_TLS_*`（DTPMOD/DTPREL/TPREL/TLSDESC 等）
  - `R_RISCV_RELAX`、`R_RISCV_ALIGN`（linker relaxation 用）
- **linker relaxation 会改写指令、缩短代码**（例如压缩 `call`、删除冗余
  `auipc`、用 `c.*` 指令）；不要依赖固定指令序列/固定代码大小。
  `R_RISCV_ALIGN` 用来在 relaxation 后保持对齐。
- `gp` 是全局指针，用于 relaxation；不要把 `gp` 拿来做运行时状态或 SFP。
  `tp` 是线程指针，TLS Variant I：`tp` 指向 TCB 末尾之后。
- TLS 模型：local exec、initial exec、local dynamic、global dynamic；
  动态链接/共享库要注意 GOT/PLT 和 `R_RISCV_TLS_*`。

### 7. 原子与内存序

`psabi/riscv-atomic.adoc`：

- RISC-V 默认是 RVWMO；只有 Ztso 扩展才提供 TSO。
- 原子读改写优先用 AMO（`amoadd`、`amoswap`、`amo*`）；AMO 不支持的
  用 LR/SC 序列。
- LR 和 SC 之间不要放浮点指令，否则可能破坏 SC 的前进保证。
- 原子操作不隐含 IO 顺序；需要时显式加 `fence`。
- float/double 的原子 load/store 用整数序列实现；RMW 用普通 load + FP 计算 +
  整数 CAS 序列，必要时保存/恢复浮点异常标志。
- 如果运行时要实现无锁的段/延续引用计数，按这份文档选择 AMO/LR-SC 和 fence。

## 与 x86-64 System V 的关键差异（不要照搬）

| 维度 | x86-64 SysV | RISC-V |
|---|---|---|
| 返回地址 | `call` 压栈，`ret` 弹出 | `ra`（x1）寄存器；`ret` = `jalr x0, 0(ra)`；叶子函数可不保存 |
| 整数参数 | `rdi,rsi,rdx,rcx,r8,r9` | `a0`–`a7` |
| 浮点参数 | `xmm0`–`xmm7` | `fa0`–`fa7`，仅硬件浮点 ABI |
| 整数返回 | `rax,rdx` | `a0,a1` |
| 浮点返回 | `xmm0,xmm1` | `fa0,fa1` |
| callee-saved | `rbx,rbp,r12`–`r15` | `s0`–`s11` |
| FP callee-saved | 无（XMM 全 caller-saved） | `fs0`–`fs11`，仅当值 ≤ `ABI_FLEN` |
| 栈对齐 | 16 字节 | 16 字节（ILP32E 为 4 字节） |
| red zone | 有，`rsp` 下 128 字节 | **没有** |
| 帧指针/帧记录 | `rbp`；`ra` 在 `rbp+8`，旧 `rbp` 在 `rbp` | `s0`；`fp`=CFA；`ra` 在 `fp-8`，旧 `fp` 在 `fp-16`（RV64） |
| 条件码 | `RFLAGS` | 无标志寄存器，compare-and-branch |
| 聚合传递 | eightbyte 分类，≤16 字节走寄存器，SSE/INTEGER 类 | ≤XLEN 一个寄存器，≤2×XLEN 一对，>2×XLEN 间接；FP 聚合特殊 |
| 变参 | 寄存器 save area，`al` = 向量寄存器数 | varargs save area，2×XLEN 对齐寄存器对，`va_list` = `void*` |
| `char` | signed（Linux x86 默认） | **unsigned** |
| `long double` | 80-bit x87 | IEEE binary128 |
| TLS | FS/GS 段寄存器 | `tp` + TLS 重定位，Variant I |
| 代码寻址 | 绝对/rel32 | PC 相对 `auipc`，GOT/PLT，code model |
| 指令对齐 | 变长 | base 4 字节；有 C 扩展时 2 字节 |
| 浮点模型 | x87/SSE/AVX | F/D/Q，NaN-boxing，`fcsr` |
| 向量 | SSE/AVX，caller-saved | V 扩展，VLEN 依赖硬件，标准 CC 下 caller-saved |
| 信号/展开 | red zone、DWARF | alternate return column 64，OS 会重对齐 `sp`，DWARF |

## 对分段栈 / 有界延续 / 帧布局设计的影响

下面这些不是 psABI 的强制规定，而是把 RISC-V ABI 映射到 Chez 风格设计时
需要提前决定的点。

### 1. 先把“两套栈”分开

- **C 栈**：`sp`（x2），向低地址增长，16 字节对齐，受 psABI 约束。
- **Scheme 段栈**：Chez 风格的 SFP 指向堆分配的栈段，段内帧向高地址增长。

RISC-V 的 `sp` 规则只直接约束 C 栈和任何 C 能调用的代码。如果 Scheme 段栈是
堆分配的，最稳妥的做法是让 `sp` 继续指向 C 栈，SFP 单独管理 Scheme 段；
不要把 `sp` 当成 Chez 的 SFP。

如果你确实要让 `sp` 指向 Scheme 段，必须同时满足：

- 段基址和 `sp` 在 C 调用边界 16 字节对齐；
- 没有 red zone 可用，所有临时槽必须在 `sp` 之上；
- 信号处理、栈探测/stack-clash、C 库对栈的假设都要重新检查；
- `sp` 向下增长，而 Chez 帧向高地址增长，偏移方向要重新设计。

> x86-64 的 `rsp`/`rbp`/返回地址压栈模型在这里完全不适用。RISC-V 的 `ra`
> 是寄存器，`sp` 只负责硬件栈；Chez 的 `SFP[0]` 是软件约定。

### 2. SFP 放在哪个寄存器

Chez 要求 SFP 在一个真实机器寄存器里。RISC-V 上可选：

- `s0`（x8）：ABI 唯一允许的 frame pointer，callee-saved。优点是“像帧指针”；
  缺点是 C 代码使用 frame pointer 时也会用 `s0`，DWARF 展开器可能把
  Scheme 的 SFP 误认成标准 frame record。
- `s11`（x27）：callee-saved 的普通寄存器。优点是可以把 `s0` 留给 C 的标准
  frame record；缺点是需要自定义 CFI/GC 元数据告诉展开器/扫描器 `s11`
  是 Scheme SFP。

两者都能跨 C 调用保留（callee-saved），所以 C 调用不会破坏 SFP。**不要用
`gp`/`tp` 存 SFP**：`gp` 用于 relaxation，`tp` 是 TLS 线程指针，信号处理器
可能依赖它们。

建议尽早确定：

- 如果运行时需要和 C 代码/调试器/系统 unwinder 共存，优先考虑 `s11` 做 SFP，
  把 `s0` 留给标准 C frame record。
- 如果运行时基本是 Scheme 自包含、自己控制展开，`s0` 也可以，但要在 CFI/GC
  中明确它不是标准 frame record。

### 3. `SFP[0]` 与硬件 `ra` 的关系

Chez 的 `SFP[0]` 保存“返回到调用者”的代码地址，返回时跳过去。RISC-V 上：

- Scheme → Scheme 调用：把返回地址写入 callee 的 `SFP[0]`，用
  `jalr x0, ...` 跳转（不要用 `jalr ra`），这样不依赖硬件 `ra`。
- Scheme → C 调用：用 `jalr ra, ...`，C 返回后继续执行；当前 Scheme 函数
  自己的返回地址仍在它自己的 `SFP[0]` 里，所以 C 调用破坏 `ra` 不影响
  Scheme 返回。
- C → Scheme 入口：C 的 `ra` 是返回地址；进入 Scheme 代码时要把 `ra` 写到
  当前帧的 `SFP[0]`（或保存到专门槽位），这样 Scheme 返回时能回到 C。
- 如果 underflow handler 是通过跳转进入的，它不能假设 `ra` 里有有意义的值；
  如果 handler 内部还要调用 C，必须自己保存/恢复 `ra`。

`ra` 是 caller-saved，`SFP[0]` 是你的软件返回地址槽。两者不要混为一谈。

### 4. 对齐与帧大小

- 所有标准 ABI 的 C 调用边界都要求 16 字节对齐；ILP32E 是 4 字节。
- 段大小、帧大小、`SFP` 推进量最好都按 16 字节向上取整，这样从任意帧调用 C
  都不会破坏 `sp` 对齐。
- `SFP[0]` 在低地址，后续槽在高地址；如果帧内要放 C 可访问的对象，注意
  RISC-V 的栈参数/局部变量对齐规则。
- 不要依赖“`sp` 以下还有 red zone 可以放临时值”。RISC-V 没有 red zone。

### 5. 条件码、浮点状态、向量状态

- RISC-V 没有 `RFLAGS` 这类条件码寄存器；分支是 compare-and-branch。
  因此捕获/恢复延续时不需要保存标志位，这点比 x86 简单。
- `fcsr`（`frm` 舍入模式 + `fflags` 异常标志）是线程存储期，跨调用不保留。
  如果延续需要跨 FFI 或浮点代码保持浮点环境，要把 `fcsr` 纳入保存/恢复。
- `vl`、`vtype`、`vxrm`、`vxsat`、`vstart` 都是 caller-saved；标准 CC 下
  向量寄存器也不保留。不要把持久 Scheme 状态放在向量寄存器里；如果要用，
  必须显式保存/恢复，且不能假设 VLEN。
- 窄浮点值进 FP 寄存器要 NaN-boxing；如果运行时用 FP 寄存器存 Scheme 值，
  这一点会影响标记/比较。

### 6. 指针、闭包与标记

- 有 C 扩展时指令按 2 字节对齐；`jalr` 会把目标地址的 bit 0 清 0。
  因此**代码指针的 bit 0 不能拿来做标记**。
- 堆对象至少按 8/16 字节对齐时，低位可以做 tag；但 RV32 可用位比 RV64 少。
- `gp`/`tp` 是固定用途，不要拿来存 tag 或 SFP。
- 如果闭包/过程对象用“代码指针 + 自由变量”表示，代码指针必须是
  `jalr` 可接受的形式；链接器 relaxation 可能改变代码布局，不要依赖固定
  代码大小或固定偏移。

### 7. GC 与栈扫描

- `s0`–`s11` 可能持有 Scheme 指针；GC 必须扫描它们，或在调用边界把它们
  spill 到有帧映射的槽位。
- `SFP` 本身是指向 Scheme 段栈的**栈指针根**，不是堆对象；GC 应把它当作
  栈根/段根，而不是普通 Scheme 对象。
- `SFP[0]`、`ra` 是代码指针，不是 Scheme 对象；扫描时要排除。
- 编译器仍然需要帧内槽位图（ptr 区/raw 区/code pointer 槽），DWARF 不足以
  做精确 GC。
- RISC-V 的 callee-saved 规则只告诉你“跨 C 调用哪些寄存器还在”，不告诉你
  “哪些寄存器里是 Scheme 指针”；后者要靠编译器的调用点/帧元数据。

### 8. underflow、prompt、有界延续

- underflow handler 可以用跳转进入（`jalr x0`），不需要 `ra` 保存返回地址；
  如果 handler 要调用 C，自己保存/恢复 `ra`。
- underflow record 里的指针/偏移按 XLEN 宽度设计：RV32 用 32-bit，RV64 用
  64-bit；不要假设 x86 的 64-bit 固定宽度。
- 段基址最好 16 字节对齐，这样 handler 或 C 代码在段上运行时满足 `sp` 对齐。
- prompt 边界就是普通 Scheme 帧边界；RISC-V 没有额外的 delimiter 寄存器或
  硬件机制。prompt 的 handler 如果通过普通函数调用进入，注意 `ra` 的使用；
  如果通过跳转进入，按 handler 约定处理。
- one-shot 延续的“撤销段分裂/原地恢复”没有 RISC-V 特有障碍；关键是恢复
  `SFP`、`ra`（如涉及 C）和 `sp`（如涉及 C 栈）时保持一致。

### 9. 原子操作

如果运行时用无锁结构管理段/延续引用计数、段缓存或 GC 标记：

- 优先用 AMO；AMO 不支持时用 LR/SC。
- 默认是 RVWMO，不是 x86 的 TSO；发布/获取需要正确的 `fence` 或带
  acquire/release 语义的原子序列。
- LR 和 SC 之间不要放浮点指令；float/double 的 RMW 按 `riscv-atomic.adoc`
  的“load + FP 计算 + 整数 CAS”模式做。
- 不要假设 x86 的 `lock` 前缀语义。

### 10. ABI 选择与 FFI

- RV64G 默认用 LP64D；RV32G 默认用 ILP32D。
- 没有 F/D 时用 LP64/ILP32；RV32E 用 ILP32E（6 个参数寄存器、4 字节栈对齐、
  不能用 D）。
- `-march` 可以有 D，但 `-mabi=lp64` 仍然是软浮点 ABI；FFI 两边必须一致。
- 不要混用 `EF_RISCV_FLOAT_ABI_*` 不同的目标文件。
- RV64ILP32* 是实验性的，除非有明确需求，不要作为默认。
- 大端 ABI 仍是实验性的；默认按 little-endian 设计。

## 快速 grep

```sh
# 调用约定/栈/参数
grep -n "Integer Calling Convention"      psabi/riscv-cc.adoc
grep -n "Frame Pointer Convention"        psabi/riscv-cc.adoc
grep -n "Hardware Floating-Point"         psabi/riscv-cc.adoc
grep -n "va_list"                         psabi/riscv-cc.adoc
grep -n "The stack grows downwards"       psabi/riscv-cc.adoc

# ABI 名字/默认 ABI
grep -n "Named ABIs\|Default ABIs"        psabi/riscv-cc.adoc

# DWARF
grep -n "DWARF Register Numbers"          psabi/riscv-dwarf.adoc

# ELF / 重定位 / TLS / code model
grep -n "e_flags\|R_RISCV_CALL_PLT\|R_RISCV_PCREL_HI20\|Thread Local Storage" psabi/riscv-elf.adoc
grep -n "Medium Any Code Model\|Large Code Model" psabi/riscv-elf.adoc

# 编译器实现
grep -n "CC_RISCV\|RetCC_RISCV"           src/llvm-RISCVCallingConv.cpp
grep -n "riscv_function_arg\|riscv_pass_by_reference\|riscv_compute_frame_info" src/gcc-riscv.cc
grep -n "LowerFormalArguments\|LowerCall\|LowerReturn" src/llvm-RISCVISelLowering.cpp
```

## 重新抓取

```sh
cd refs/abi-docs
./fetch.sh
```

- `fetch.sh` 默认会在检测到 `proxychains4` 时自动套一层代理；不想用代理时：
  ```sh
  USE_PROXYCHAINS=0 ./fetch.sh
  ```
- psABI 源文件默认抓 `v2.0-rc1` tag；改版本：
  ```sh
  PSABI_REF=v2.0-rc2 ./fetch.sh
  ```
- 网页文档（GCC/LLVM/Itanium/GitHub Pages）会随上游变化；引用时以本地副本
  + 抓取日期为准。psABI 的权威版本以 `riscv-abi.pdf` / `psabi/` 为准。
- `fetch.sh` 需要 `curl`、`python3`；HTML→文本优先用 `elinks`，没有则用
  Python 兜底。PDF 直接下载 release asset。

## 版权

这些文件是各自项目的文档/源码，版权归原项目：

- RISC-V psABI：Creative Commons Attribution 4.0 International（CC BY 4.0，见
  `psabi/LICENSE`）。
- GCC：GPLv3+（GFDL for docs）。
- LLVM：Apache-2.0 with LLVM exceptions。
- Itanium C++ ABI：见 upstream 文档。

这里只作为本机研究资料保存，不随仓库分发。
