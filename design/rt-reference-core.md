# 参考设计核心提取（lang-backfloder → 本项目 rt 设计）

> 参考目录：`~/work/lang-backfloder/`（`backa/design/rt-*.md`、
> `rebuild/design/rt-language-core.md`、`mini-clean-rebuild/design/*`）。
> 本文记录从参考设计提取、并落入当前 rt 设计的不变量与取舍。
> 当前契约以 `design/rt-world.md`、`design/rt-abi.md`、
> `design/rt-interface.md`、`design/scheme-abi.md`、`design/scheme-world.md` 为准。

## 1. 表示分层与 pass 边界

1. **单一核心 IR 链**：`raw AST → typed AST → optimized AST → LIR/Core IR →
   final IR → asm`；分析数据是纯数据/派生视图，不反复改写同一控制流。
2. **raw AST 与 typed AST 分离**：parse 输出类型未定的 raw AST；check 输出所有
   节点/place 类型收口的 immutable typed AST。
3. **storage-plan 独立**：变量落 vreg 还是帧槽由一次扫描决定，lower 消费 plan：
   - aggregate/array → 帧槽（聚合不参与寄存器分配）；
   - address-taken 标量 → 帧槽；
   - 标量参数 → 参数槽 + entry 显式 load 到 vreg；
   - 其他 raw 标量（整数/bool/addr/ptr/lambda-ptr）→ vreg；
   - 聚合返回 → hidden `sret` 槽/参数。
4. **四上下文 lowering + 编译期 continuation**：
   `lower-expr` / `lower-discard` / `lower-tail` / `lower-place`；
   `never`/`return` 不调用 continuation；block define-var 为 letrec 作用域；
   let 为顺序绑定。
5. **扁平 key→location 环境**：storage-plan 已为函数内全部 formal/let/define-var
   分配位置；lower 入口一次建立 env。
6. **纯 pass + 诊断数据**：pass 输出 `(values output diagnostics)`；用户错误以
   结构化诊断返回；只有 driver/CLI 边界转异常。
7. **确定性**：dense id、显式排序、固定候选寄存器/tie-break、集合输出顺序；
   不依赖 hash 遍历顺序。
8. **`srcloc`/origin 贯穿**：AST/place/core 指令/asm/data/诊断保留源位置或可追踪
   origin；合成指令继承源位置。
9. **身份来自 scope/hname 而非显示名**：value/type/macro/label 命名空间分离；
   声明/引用/字段/类型使用稳定 ID；label 使用结构化 label chain。
10. **层间数据是数据结构**：pass 契约使用 struct/variant/vector/hash/ID/path-value；
    tagged list、`->datum`/`printable->datum` 结果和打印文本不作为下一层输入；
    `printable->datum`/`->string` 只用于 dump/诊断/测试/导出；外部 assembler/image
    格式由 `rv64/asm.rkt`/`image.rkt` 适配器转换。

## 2. 类型、布局与存储

1. **严格静态类型、无隐式转换**：整数 width/signedness 完全匹配；无隐式提升/
   截断；聚合要求完全相同类型；无聚合↔指针隐式转换。
2. **整数字面量 fresh integer ivar**：由上下文统一；未约束默认 `s64`；收口后
   检查范围；这是字面量定型，不是具体类型转换。
3. **raw 类型面**：整数宽度、`bool`、`void`、`never`、`addr`、`(ptr τ)`、
   `(lambda-ptr (τ ...) τ)`、`(struct <label-chain>)`、`(array τ n)`；
   字符串/字节/字符等高层语义由 rt 库以 raw 内存实现，不进入编译器核心类型。
4. **聚合与布局**：
   - struct 自然布局（声明顺序 + 对齐）与 `layout-struct` 显式布局；
   - array stride = align-up(size, align)，size = stride*n；
   - 聚合构造/赋值/传参/返回按字节复制；大返回 hidden sret。
5. **place 子语言**：`var | field | index | deref`；field base 必须是 struct place；
   index base 必须是 array place，index 收口到 `b64`；`addr-of` 返回 `(ptr τ)`；
   读写归一为 `read`/`set!`。
6. **核心形式集合**：`literal/var/define-var/set!/if/when/while/return/block/let/
   call/call-ptr/lambda-ptr/prim/addr-of/read/make/zero/array-of/asm`；
   `when`/`while` 是核心形式不是宏。
7. **同质原语 arity class**：`fold-left`（`+ * band bor bxor` 及左结合 `- / rem`）、
   `chain`（`< <= > >=`）、`all-equal`（`=`）、`fixed`（`!=`、一元、移位、内存、
   转换）；所有参数严格从左到右求值一次；lower 折成二元 Core IR 操作。
8. **不插入运行期整数检查**：`/`/`rem` 等不自动除零/溢出 trap；字面量可静态
   诊断；rt 编译器不生成自动 alloc/safepoint/GC/trap；显式运行期失败由 runtime
   helper/asm 处理。
9. **optimize 边界**：纯常量原语折叠、常量函数调用折叠到不动点、不可变 let
   常量传播、常量 `if` 裁剪；不折叠有副作用/除零/越界移位/未知 offsetof 的表达式。

## 3. 后端核心

1. **rt 自有 LIR 链**：`typed AST -> LIR -> optimize -> liveness/allocate ->
   assign -> emit`；不引入 scheme profile/共享语义 IR。
2. **单一指令分析器**：`analyzer.rkt` 统一提供每条指令（含 inline asm）的
   uses/defs/effects/clobbers/fixed；liveness、DCE、干涉、分配共用。
3. **块级 liveness + bitset**：dense block id/扁平 pos；块级 live-in/out、
   call-live、barrier-sites；逐位置 live-before/after 由反向 fold 派生。
4. **无 callee-saved scratch**：跨 call live vreg 保持寄存器 home，`assign` 在
   call 点分配复用的 caller-save 槽，`emit` 做 save/reload；spilled vreg 通过
   干涉图 slot coloring 复用 raw 帧槽。
5. **干涉与分配分离**：干扰边为 `defs × (live-after ∪ defs)`；Chaitin
   simplify/select + fixed precolor + spill cost + move hint + 确定 tie-break。
6. **ABI 只在 emit 展开**：call/tailcall/ret/stack-check/overflow/underflow/
   sret 处理集中在 emit；分析阶段 call 是普通指令。
7. **inline asm 是分析边界不是分配边界**：asm 为单条指令，不跨基本块；禁止
   label/branch/jump/call/ret/la；in/out/inout 复用已有 vreg；fixed-reg 预着色
   temp；effects 必须覆盖实际内存/CSR/trap 效果；raw instr 原样交外部汇编器。
8. **relax/image**：asm 后显式单调松弛 `j → auipc+jalr`、`branch → branch-jal →
   auipc+branch-jalr`；section-aware 布局；外部编码器完成最终 layou/check/encode。

## 4. 模块、接口与链接

1. **模块身份**：列表路径 `path-value` + 命名空间 `value/type/macro/label`；
   模块级 letrec 预绑定（名字可前向引用，初始化按源码顺序）；冲突默认错误，
   `replace` 显式覆盖；require/provide 支持 Racket 风格投影与 phase。
2. **rt 编译器接口**：`rt-interface` 导出模块导出/依赖/init、函数 raw 参数槽/
   返回/frame-size/link-label、global 类型/section/链接标签、platform/ABI 版本；
   rt 不包含 scheme 转换/GC/boundary 语义。
3. **scheme 侧消费**：scheme 编译器读取 `rt-interface`（可跨进程文件编解码），
   解析 raw binding 与 init 拓扑；scheme 值转换、对象 pin/copy、GC 根、栈/arena
   切换和 wrapper 由 scheme 编译器负责。
4. **初始化与链接**：模块按 provider-first 拓扑 init；rt 启动 wrapper 调用模块
   init 后进入 entry；raw linker 处理 symbol/section/reloc/init，不理解 scheme 语义。
5. **reader/module**：rt reader 拒绝 quote/quasiquote/unquote；`#%` 为保留前缀；
   rt parse 拒绝 `#%utf8`/`#%string`/`#%bytes`/`#%vector` 等 scheme literal form；
   模块路径/文件解析只在 reader/loader 层。

## 5. 本项目取舍

| 主题 | 设计取舍 |
|---|---|
| 帧头 | rt 帧头 16B（return/parent）；scheme 独立 ABI 当前 v1 16B、v2 目标 24B（增加 return_gc_info）；帧大小均 16B 对齐，跨世界不混排帧 |
| 固定寄存器 | `rv(x10)`、`seg(x23)`、`slim(x24)`、`lim(x25)`、`ap(x26)`、`sfp(x27)`；`x22` 为 scheme runtime ctx，不进入 rt 语言语义 |
| 移位规则 | `shl/shr/sar` 左右同型、结果同型；不隐式提升 |
| 运行期整数检查 | 不插除零/溢出/越界检查；`rt_trap`/fatal 仅用于显式运行期失败/helper/arena/segment 耗尽 |
| 字符串/字节等 | 不进入 rt 核心类型；由 rt 库以 raw 内存实现；scheme 对象模型独立 |
| rt 元数据 | rt 帧 raw/no-scan；`rt-interface` 是跨编译器 raw ABI 契约；type-desc 等 scheme 对象元数据由 scheme ABI 定义 |
| 语法名 | `truncate/zext/sext/bitcast`、`ptr-add/...`、`load/store` 立即数 off 作为核心 primitive 设计名；当前子集逐步补齐 |
| 身份标识 | 稳定 binding ID/label chain 为目标；当前实现以 `path__name` scoped symbol 表示绑定 id |
| 后端实现 | rt 使用自有 LIR 链（analyzer/liveness/regalloc/assign/emit）；通用机器层算法可按需抽离复用 |
