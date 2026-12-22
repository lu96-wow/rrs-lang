# 参考设计核心提取（lang-backfloder → 本项目 rt 设计）

> 参考目录：`~/work/lang-backfloder/`（`backa/design/rt-*.md`、
> `rebuild/design/rt-language-core.md`、`mini-clean-rebuild/design/*`）。
> 目标：**提取设计核心、不变量和分层思路，不搬运代码**。
> 本文说明哪些核心被吸收进 `design/rt-world.md`，哪些按本项目已确认 ABI
> 做兼容取舍。

---

## 1. 吸收的核心原则

### 1.1 表示分层与 pass 边界

1. **单一核心 IR 链**：`typed AST → Core IR → final IR → asm`，
   不再引入多层语义相同的 MIR/flow/BIR 反复改写同一控制流。
2. **raw AST 与 typed AST 分离**：parse 输出 raw AST（类型未定）；
   check 输出所有节点/place 类型已收口的 typed AST；不在原 AST 上就地
   `set-type!` 修改（当前实现已拆为 raw-ast.rkt / ast.rkt，typed AST 不可变）。
3. **storage-plan 独立 pass**：变量落 vreg 还是帧槽由一次性扫描决定，
   lower 只消费 plan；分类规则固定：
   - aggregate/vector → 帧槽（聚合不参与寄存器分配）；
   - 被取地址（address-taken）标量 → 帧槽；
   - 标量参数 → 参数槽 + entry 显式 load 到 vreg；
   - 其他标量（含 `addr`/`(ptr τ)`/`lambda-ptr`/`val`/`char`/`string`/`bytes`）
     → vreg；
   - 聚合返回值 → hidden `sret` 槽/参数。
4. **lower 用四上下文 + 编译期 continuation**：
   `lower-expr` / `lower-discard` / `lower-tail` / `lower-place`；
   `never`/`return` 不调用 continuation，自然短路后续 lowering；
   `if` 在 value/discard/tail 上下文分别 lowering；`when`/`while` 是独立
   区域形式；block 内 `define-var` 是 letrec 作用域，`let` 是顺序绑定。
5. **lower 的 key→location 环境扁平且不变**：storage-plan 已为函数内全部
   formal/let/define-var 分配位置；lower 入口一次建立 env，let/block 不扩展 env。
6. **纯 pass + 诊断数据**：pass 输出 `(values output diagnostics)`，
   用户错误以结构化诊断返回；只有 driver/CLI 边界转异常。
7. **确定性**：dense id（vreg/slot/block/position）、显式排序、
   固定候选寄存器/贡献 tie-break/集合输出顺序；不依赖 hash 遍历顺序。
8. **`srcloc`/origin 贯穿**：AST/place/core 指令/asm/data/诊断均保留源位置或
   可追踪 origin；合成指令继承源位置。
9. **身份来自 scope/hname，不是显示名字符串**：
   value/type/macro/label 命名空间分离；声明/引用/字段/类型用稳定 ID；
   `spelling` 只用于展示/导出/诊断；label 使用结构化 label chain 而非字符串拼接。
10. **层间数据是数据结构，s-exp 只是打印能力**：pass 契约使用
    struct/variant/vector/hash/ID/path-value；tagged list、`->datum`/`printable->datum`
    结果和打印文本不得作为下一层输入。打印视图是单向的 dump/诊断/测试/导出能力；
    外部 assembler/image 格式由边界适配器转换。

### 1.2 类型、布局与存储核心

1. **严格静态类型、无隐式转换**：整数 width/signedness 完全匹配；
   无隐式提升/截断；聚合要求完全相同类型；无聚合↔指针隐式转换。
2. **整数字面量 fresh integer ivar**：由上下文统一；未约束默认 `s64`；
   类型收口后检查 literal 范围；这是字面量定型，不是具体类型转换。
3. **存储分类与 `val` 语义**：
   - 聚合（struct/array/vector）是值聚合，raw 存储，不参与寄存器分配；
   - `val` 是 opaque 8 字节 raw word，可进入 vreg；禁止算术/比较/字段/下标，
     不得作为 struct 字段或 array/vector 元素；
   - `char` 4 字节 raw；`string` immutable UTF-8 handle、`bytes` mutable
     bytevector handle，二者都是 8 字节 raw 值，reader/literal 层严格区分。
4. **类型投影单向显式**：语言类型在 lower 投影到 backend 最小核心类型：
   `char → b32`、`string/bytes → (ptr b8)`、`vector → array`；
   下游不重新解析语言类型名。
5. **布局**：
   - struct 自然布局（声明顺序 + 对齐），支持 `layout-struct` 显式
     size/align/field offset；
   - array/vector stride = align(size, align)，size = stride*n；
   - 编译期 `sizeof/alignof/offsetof/array-bytes` 与
     `layout-addr/layout-end/layout-size/layout-align` 查询；
   - 聚合值构造/赋值/传参/返回按字节复制；大返回值 hidden sret。
6. **place 子语言**：`var | field | index | deref`；
   field base 必须是 struct place；index base 必须是 array/vector place，
   index 收口到 64-bit 无符号；`addr-of` 返回 `(ptr place-type)`；
   `get-addr` 归一为 `addr-of`，读写归一为 `read`/`set!`。
7. **核心形式集合**：`literal/var/define-var/set/if/when/while/return/block/
   let/call/call-ptr/lambda-ptr/prim/addr-of/read/make/zero/array-of/
   vector-literal/asm`；`when`/`while` 是核心形式不是宏；`begin`/函数体/
   `let` body 归一成 `block`；无独立 `void` AST 节点（空 block 类型 void）。
8. **可变参数同质原语**：按 arity class `fold-left`（`+ * band bor bxor`
   及左结合 `- / rem`）、`chain`（`< <= > >=`）、`all-equal`（`=`）、
   `fixed`（`!=`、一元、移位、内存、转换等）处理；所有参数严格从左到右
   求值一次，`land/lor` 多参也不短路；lower 折成二元 Core IR 操作。
9. **不插入运行期整数检查**：`/`/`rem` 等不自动插除零/溢出 trap；
   字面量可静态诊断（如除零不折叠/报错）；rt 编译器不生成自动
   alloc/safepoint/GC/trap；显式运行期失败由独立 runtime helper/asm 处理。
10. **optimize 边界**：纯常量原语折叠（含编译期查询/转换）、常量函数调用
    折叠到不动点、不可变 let 常量传播（set!/addr-of/asm 写入安全）；
    不折叠有副作用/除零/越界移位/未知 offsetof；常量 `if` 在 lower 变
    `jump` 并 prune 死块。

### 1.3 后端核心（参考设计 / 目标架构）

> **本项目当前修订**：参考项目在“无 callee-saved scratch”前提下采用
> `call-live ⇒ forced-spill`；本项目保持 ABI 无 callee-saved，但当前实现改为
> **caller-save around calls + slot coloring**：跨 call live vreg 保持寄存器
> home，`assign` 分配复用的 caller-save 槽，`emit` 在调用前后 save/reload；
> spilled vreg 通过干涉图 slot coloring 复用槽。以下 4~6 条保留参考设计原貌，
> 实际落地契约以 `design/rt-backend.md` 与 `design/abi.md` 为准。

1. **Core IR 记录**：`core-module-index / core-function / core-global /
   core-vreg / core-slot / core-block / core-instr / core-term`；
   operand 强类型 variant（vreg/slot/global/code/imm/preg），不能靠字符串 tag。
2. **op-schema 单一来源**：每条指令的 operand role（dst/dst-mem/value/
   mem-value/addr/...) 和读写语义由 schema 表描述；verify/liveness/
   interference/materialize/emit 共用，不各自写 `case`。
3. **块级 liveness + bitset**：dense block id、扁平 pos；`live-info` 只存
   块级 `live-in/out`、`call-live`、`barrier-sites`（call/tailcall/asm）、
   `dead-pure`、`nvregs`；逐位置 live-before/after 是反向 fold 派生视图。
4. **无 callee-saved scratch（本项目已修订）**：
   参考结论 `call-live(v) ⇒ forced-spill(v)` 不再采用；当前实现保留无
   callee-saved ABI，但由 caller 在 call 点 save/reload 寄存器 home 的
   call-live 值；`live-in(entry)=∅`、每个 vreg 至少一个 def。
5. **干涉与分配分离**：
   - 干涉边仅 `defs × (live-after ∪ defs)`（允许 dst 复用最后读取的源）；
   - 输出 `ra-problem`（k/candidates/adj/fixed/forbidden/forced/spillable/
     unspillable/cost/moves），分配器只消费 `ra-problem`；
   - Chaitin simplify/select；固定预着色/asm clique；
   - 参考设计里 call/tailcall clobber 全候选寄存器、跨 call 活值直接
     forced spill；本项目当前改为 call 点 caller-save 槽。
6. **spill/materialize**：
   - `spill-map` 分配 home 槽（同 size/align 非干涉复用、参数槽 home、
     唯一 def 纯 const 可 remat）；当前实现直接做 slot coloring，caller-save
     槽跨调用复用；
   - `spill-plan` 在 barrier 之间安排寄存器缓存段（后续目标，当前未做）；
   - materialize 只做局部重写，不产生新 vreg、不重算 liveness；插入指令继承
     origin；final IR 无 vreg；
   - frame layout 在 materialize 后一次定稿。
7. **ABI 只在 emit 展开**：call/tailcall/ret/stack-check/overflow/underflow/
   sret 处理集中在 emit；分析阶段 call 是普通指令。
8. **inline asm 是分析边界不是分配边界**（见 §1.4）。
9. **relax/image**：asm 后显式单调松弛
   `j → auipc+jalr`、`branch → branch-jal → auipc+branch-jalr`；
   section-aware 布局；外部编码器负责最终 layout/check/encode。

### 1.4 inline asm 核心

1. asm 是单条 Core IR 指令，不跨基本块；禁止 label/branch/jump/call/ret/
   mret/sret；禁止 `la` 伪指令；取地址用 rt 表达式/`addr-of`。
2. 语法：`(asm (bind ((in/out/inout/temp ...) ...)) (effects ...)
   (fixed-reg ...) raw-instr ...)`。
3. `in/out/inout` 绑定 rt 变量的**已有 vreg**（别名，不做边界复制）；
   `temp` 才创建新的 asm-local vreg；`fixed-reg` 只预着色 `temp`（v1），
   不创建新身份；fixed 活跃范围为整个 asm，通过 all-asm-vregs clique 表达。
4. raw instr 操作数只能写 asm-name；物理寄存器只能出现在 `fixed-reg`
   （`x0` 可作为常量零例外，不能被钉）；fixed-reg 接受 GPR `x1..x31`
   （含 ABI 固定角色，供 runtime helper 使用）；修改固定角色即修改 ABI 状态，
   必须由 runtime 语义保证。
5. `effects` 必须覆盖实际内存/CSR/trap 效果；surface 支持
   `:memory-read/:memory-write/:memory/:trap/:csr-read/:csr-write/:csr`；
   analyzer 只识别已实现子集，未实现 token 报诊断。
6. reads/writes 由 asm 后端分析 raw instrs 得到，不由 in/out mode 反推；
   liveness 直接使用；spilled asm vreg 在 materialize 时用 scratch load/store；
   emit 为 raw item，原样交给外部汇编器。

### 1.5 world / link / 跨世界边界核心

1. **三层正交契约**：
   - **L1**：raw symbol/section/export/import/code-abi/world-artifact，
     只描述 raw 链接，不含转换/GC/语言语义；
   - **L2**：消费方（scheme）boundary manifest：参数/结果转换类型、
     `state-param`、`leaf`/`may-gc?` flags；只被语言 compiler/lowering 消费；
   - **L3**：boot/entry/init-desc/context/section-order/image-plan/image，
     不重新解释跨 world 符号解析。
2. **冻结 raw 块**：world-context（per-process，`x22 ctx` 指向，保存两世界
   固定寄存器镜像）、init-desc（boot/entry/context/runtime/stack/arena 等
   标签相对偏移）、boundary-state（scheme caller frame 内 per-call raw 槽）、
   runtime-state（GC/段/arena 状态）；布局常量单一来源并 golden 校验。
3. **boundary manifest 验证**：
   - entry 解析到唯一 L1 code export；
   - 参数个数 = args + state-param；
   - rt 参数 kind=raw width=8；ret void↔void/else raw8；
   - `may-gc?` 必须带整数 `state-param`；flags 至多一个 leaf/may-gc?。
4. **boundary-call 协议**：
   - scheme caller 在自身 frame 分配边界状态槽，save live-map/ctx/scheme
     固定角色；把槽地址发布到 per-process ctx；
   - 切到 rt world 的 rt-stack/rt-arena 固定角色，按 rt frame-layout 建帧；
   - may-gc? 的 rt helper 通过 `state-param`（ctx 句柄）取 boundary-state；
     GC 搬移 scheme 栈时更新 ctx 中 scheme 状态与 boundary-state 地址；
   - 返回时 rt 角色写回 ctx、恢复 scheme 固定角色/返回 scheme 点；
   - rt 帧 raw/no-scan，scheme GC 不扫描 rt 帧；rt 不解释 scheme 值/GC/
     continuation 语义；rt 反向 `require` scheme 禁止。
5. **world section/image**：rt/scheme 分别产出 world-artifact，
   独立世界产物可持久化/decode；linker 校验 section/exports/imports、
   按 image-plan 排序组合；boot 只读 init-desc 并跳 `__init`，
   `__init` 调 rt-world-init/scheme-world-init 再按 entry-world dispatch。

### 1.6 reader / module / identity 核心

1. rt reader 独立完整：`(...)/[...]/{...}` 等价、行/块/datum 注释、
   escaped symbol、整数/布尔/string/char/bytes/vector 归一化；
   quote/quasiquote/unquote 在 reader 直接报错；`#%` 保留前缀禁止用户绑定。
2. reader 规范化 head：`"..."→#%string`、`#\x→#%utf8`、
   `#u8/#vu8→#%bytes`、`#()→#%vector`；`#%...` 是编译器求值形式不是宏，
   macro 层原样保留，rt literal/parse 求值；`string`/`bytes` 严格分开。
3. 模块路径/文件解析只在 reader/loader 层；核心只消费规范模块路径/绝对路径
   标识；默认语法模块按文件读取其 module path 后注入 require。
4. 命名空间：`value` / `type` / `macro` / `label` 分离；模块级名字 letrec
   预绑定（名字可前向引用，初始化按源码顺序）；冲突默认错误，`replace`
   是显式覆盖；局部 let 顺序绑定、block `define-var` letrec。
5. 模块协议：require 全投影（rename/prefix/only/except/for-phase/for-syntax）、
   provide（value/type/macro、all-defined/all-from/rename-out/prefix-out/
   except-out/for-phase）、replace；缺失/冲突/phase mismatch 诊断。
6. `layout-bind`/`bind-rt-entry` 作为保留协议形式；entry function 来自入口
   模块第一个函数声明（或显式声明），lower/后端只消费 entry 信息。

---

## 2. 与本项目已确认 ABI/语义的兼容取舍

| 主题 | 参考设计核心 | 本项目取舍（`design/rt-world.md`） |
|---|---|---|
| rt 帧头 | 24B：return / no-scan marker / parent | **保留当前 ABI v1 16B 统一帧头**（return/parent），rt 不扫描语义由 world/boundary 隔离与 raw 帧保证；若未来引入共享 frame walker，可把 24B no-scan 标记作为 ABI v2 选项，需同步修改 `design/abi.md`、codegen、tests。 |
| 固定角色名 | `x26 seg-ap`、`x25 seg-lim` | 本项目 `abi/riscv64.rkt` 固定角色为 `ap(x26)`/`lim(x25)`；语义等价（rt 下作段/arena 分配指针与上限），保持本项目常量名。 |
| 移位类型规则 | 左 `τ`，右 `b64`，结果 `τ` | 按本项目用户确认规则采用**更严格同型**：`shl/shr/sar` 左右同型、结果同型；不引入隐式提升。若未来放宽为 b64 计数，属显式 ABI/类型规则修订。 |
| 运行期整数检查 | 不插除零/溢出/越界检查；字面量可静态诊断 | 采用。rt 核心算术/数组索引不自动 trap；`rt_trap`/fatal 仅用于显式运行期失败/helper/arena/segment 耗尽等。 |
| `string`/`bytes` 布局 | 前端 8B raw handle，immutable UTF-8 / mutable bytevector；后端投影 `(ptr b8)` | 采用 handle 语义；底层 descriptor 结构在 runtime/ABI 中规定（不在 rt 前端硬编码字段访问），字面量在 literal 层验证 UTF-8。 |
| rt 帧元数据 | rt trunk 不生成 per-frame GC layout/code-desc | 本项目当前为栈/调用/boundary 工具生成 code-desc/frame-layout；采用其核心：**rt 帧 raw/no-scan、不参与 scheme GC 扫描**；元数据仅作调用/code-map/boundary/调试用途，不作为 GC root map。 |
| `rt_trap` | 语言无 trap/异常，编译器不插 trap | 采用“rt 语言核心无自动 trap/异常”；保留显式 runtime fatal helper 用于 arena/segment/boundary/boot 失败（不是语言级算术/内存检查）。 |
| 语法名 | `truncate/zext/sext/bitcast`、`ptr-add/...`、`load/store` 带立即数 off | 采用为核心形式/primitive 设计名；本项目当前 RW-0 子集（`cast` 概念、`+` 等）逐步迁移，旧名可作为兼容层。 |
| 类型/模块身份 | 卫生 hname/scope + 稳定 ID + 结构化 label chain | 采用。当前实现用 `path__name` scoped symbol 作为过渡，完整实现迁移到稳定 ID/label chain，显示名不参与身份。 |
| AST 标注 | raw/typed 分离、typed AST 不可变收口 | 采用；当前已拆为 raw-ast.rkt / ast.rkt，check 返回新的 immutable typed AST。 |
| 后端实现 | Core IR + op-schema + 寄存器分配/spill/plan | 采用为完整目标架构；当前 rt 实现是单 LIR 链（analyzer/liveness/regalloc/assign/emit），已含 caller-save + slot coloring，无 callee-saved；后续按里程碑接入共享 Core IR/ra-problem/materialize。 |

---

## 3. 不搬运代码的边界

- 参考实现中的 Racket 代码、具体函数/模块名、固定测试数据不直接复制；
- 参考的 layout 数值（如 208B world-context、176B init-desc、64B boundary-state、
  24B rt header）作为**设计参考**；本项目若引入 L3 冻结块，必须按本项目
  `design/abi.md` 单一来源重新定版并加 ABI golden 测试；
- 参考的 `core/ir.rkt`/`backend` 算法只提取数据结构与不变量（op-schema、
  liveness 块级 bitset、ra-problem、caller-save、slot coloring、spill-plan），实现按本项目
  Racket 代码结构与风格重写。
