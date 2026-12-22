# rt 世界完整设计（语言、布局、ABI、运行时与实现路线）

> 状态：完整设计基线（设计规范；实现按 §14 里程碑推进）。
> 机器层值/寄存器/帧/段/GC/continuation 的最终约束见 `design/abi.md`；
> 后端内部 IR/元数据/镜像见 `design/backend.md`；模块与宏协议见
> `design/module-syntax.md`；当前前端实现细节见 `design/rt-frontend.md`；
> 参考项目设计核心提取与兼容取舍见 `design/rt-reference-core.md`。
>
> 本文定义 **rt world**：静态强类型、显式内存/布局、无 closure/GC/
> continuation/回调的 raw 语言，以及它如何与 scheme world、runtime helper、
> 镜像、boundary 和共享后端衔接。

---

## 0. 目标、边界与不变量

### 0.1 目标

- 作为 scheme 的底层支撑：runtime helper（栈/alloc/boundary/mem/string/arena 等）
  优先用 rt 编写并由同一后端编译；
- 静态强类型、显式布局、显式内存访问，无运行期类型检查、无隐式 truthiness；
- 控制流、数据流和布局可静态确定；编译结果确定、可打印、可复现；
- 支持裸机 RV64GC 单 hart、QEMU `virt` 启动与测试；
- 与 scheme 共用固定寄存器角色、帧/段调用骨架；rt 帧为 raw/no-scan 帧。

### 0.2 非目标（第一版）

- rt 内闭包、`apply`、`case-lambda`、动态类型、GC、自动内存管理；
- rt 内 continuation/prompt/异常（错误走显式 fatal/helper trap）；
- rt 回调 scheme（方向严格为 scheme → rt）；
- C ABI/FFI 兼容、C 栈帧、C callee-save；
- 浮点/向量寄存器类、多线程/原子（单 hart，第一版顺序一致）；
- `quote`/quasiquote 语义（rt reader 直接拒绝 quote）；
- 隐式类型转换/隐式 truthiness/隐式聚合↔指针转换。

### 0.3 硬不变量

1. **rt 帧 raw/no-scan**：rt 帧只有 raw 槽，不产生 GC 根；scheme GC 不扫描 rt 帧；
   rt 代码不能把 managed scheme 堆指针放进 raw 槽期待 GC 追踪。
2. **无隐式转换**：所有具体类型之间禁止隐式转换；操作数/结果类型必须静态对应；
   跨类型变换必须是显式 primitive；整数字面量是上下文定型的未定类型常量。
3. **身份不是显示名字符串**：模块级/局部/字段/类型绑定使用卫生解析后的稳定 ID；
   label 使用结构化 label chain；`spelling` 只用于展示/导出/诊断。
4. **单一核心 IR 链**：`raw AST → typed AST → optimized AST → storage plan →
   Core IR → final IR → asm`；分析数据是纯数据/派生视图，不反复改写同一控制流。
5. **确定性与诊断数据化**：dense ID、显式排序、固定候选寄存器/tie-break；
   pass 不依赖 hash 遍历顺序；诊断是数据，只在 driver/CLI 边界转异常；
   所有源相关节点保留 `srcloc`/`origin`。
6. **ABI 单一来源**：寄存器角色、tag/对象/帧/段/描述符/边界块常量必须先在
   `compiler/abi/layout.rkt`（或对应 ABI 表）声明，再供前端、后端、runtime、asm 使用。
7. **rt 核心不插 GC/safepoint/自动 trap**：rt 编译器不生成 alloc/safepoint/GC；
   核心算术/索引不自动做除零/溢出/越界检查；显式运行期失败由 runtime helper
   或 asm 处理。
8. **层间数据是数据结构，s-exp 只是打印能力**：pass 契约使用 immutable struct/variant/
   vector/hash/path-value/ID 等数据结构；tagged list（`(tag ...)`）、`->datum` 结果和
   打印文本不得作为下一层输入。`printable->datum`/`->datum`/`->string` 只用于 dump、
   诊断、测试、导出；外部 assembler/image 边界的 asm items/rich-data 由显式适配器
   转换，不扩散到前端/IR/分析数据中。

---

## 1. 两个世界与 rt 执行模型

### 1.1 world/context

```text
scheme world : 动态类型、closure、GC 堆、精确栈扫描、定界延续
rt world     : 静态类型 raw 语言、raw 帧、无 GC/continuation/apply
```

- 两个 world 各自维护自己的活动分段栈/arena；per-process `ctx`（`x22`）保存
  当前 world 与跨世界切换所需的 context/world-context 指针；
- 共用固定寄存器角色（`design/abi.md §2.1`）：
  `rv(x10)`、`ctx(x22)`、`seg(x23)`、`slim(x24)`、`lim(x25)`、`ap(x26)`、
  `sfp(x27)`；`x0` 恒零；
- 在 rt world 下，`lim/ap` 作为分段栈/rt arena 的分配上限与 bump 指针；
  `seg/slim/sfp` 是当前 rt 段/帧；
- 其余 GPR 是 caller-clobbered scratch，无 callee-saved scratch；跨调用仍活的
  raw 标量值仍可保持寄存器 home，由 call 点 caller-save 槽临时保存/恢复
  （当前实现见 `design/rt-backend.md §5.2`），真正寄存器压力 spill 的 vreg
  按干涉图 slot coloring 复用 raw 帧槽；
- 机器 `sp/ra` 不属于语言调用 ABI，只用于 boot/trap/adapter。

### 1.2 rt 栈与帧

- rt 帧头、帧大小/对齐、调用/返回/尾调用/分段栈 overflow/underflow 遵守
  `design/abi.md §6-§8`；**当前 ABI v1 使用 16B 统一帧头**
  （`SFP[0]` 返回地址 raw、`SFP[1]` 父帧段内偏移 raw），rt/scheme 不混排帧；
  参考设计的 24B rt 帧头（含 no-scan marker）作为未来 ABI v2 选项记录，
  引入需同步 ABI 常量/代码/测试；
- rt 帧所有槽都是 raw class：参数/局部/聚合/sret/spill 槽按自然对齐排布；
  rt 帧不生成 GC root map，scheme GC 跳过 rt 帧；
- 本项目可为调用/调试/boundary 工具生成 `code-desc`/`frame-layout`/`code-map`，
  但它们不是 scheme GC 的扫描依据（rt 帧无 `value/ptr` 扫描窗口）；
- 分段栈：overflow 从 segment arena 分配新段（`design/abi.md §8.4`），
  新段首帧/参数复制/underflow 记录遵守 ABI；大聚合帧大小纳入栈检查。

### 1.3 返回值与多值

- 单值 raw 标量/`addr`/`(ptr τ)`/`lambda-ptr`/`val` 返回在 `rv`；
- `void` 调用返回 `rv = 0`；
- 聚合返回值使用 hidden `sret` 指针参数（§4.4）；
- 第一版不做多值返回；多返回值用 struct 聚合或显式 out 指针。

### 1.4 运行期失败/fatal

- rt 语言核心无异常/trap 语言形式，核心算术/数组索引不自动做检查；
- 显式 runtime fatal/trap helper（`rt_trap`/halt/trap adapter）仅用于：
  arena/segment 耗尽、boundary manifest 校验失败、boot 异常、runtime helper
  显式检测到的致命错误等；不可恢复，不返回；
- 编译期可诊断字面量除零、越界常量索引等；运行期除零/溢出/越界按 raw/UB
  语义（或由具体 runtime helper 自己处理）。

---

## 2. 模块、绑定身份与编译单元

### 2.1 模块形式与命名空间

```text
(module <path> rt
  (require ...)
  (provide ...)
  form ...)
```

- 模块路径使用 `common/path.rkt` 的 `path-value`；文件 reader 把相对路径
  解析成规范模块路径，核心数据不再保留文件系统字符串；
- 默认语法模块 `#%rt-default-syntax` 也是 rt 模块，只参与宏/syntax phase；
- 命名 phase：`runtime` / `syntax` / `meta-syntax`；rt value/function/type
  绑定属于 `runtime`，宏由 macro 层处理；
- **命名空间分离**：`value`、`type`、`macro`、`label` 四类；同名 value 与
  type 可共存，使用位置决定查询空间；字段名按 struct 声明做 hygienic 解析；
- 模块顶层只允许声明/协议/宏形式（`struct`、`layout-struct`、`define`、
  `lambda-ptr` 声明糖、require/provide/replace/layout-bind/bind-rt-entry、
  define-syntax/begin-for-syntax 由宏层消费）；不允许顶层普通表达式；
- 模块内同名定义冲突默认诊断；只有显式 `(replace <form>)` 才允许覆盖
  phase/space 中对应绑定；`#%` 是保留前缀，用户不得绑定 `#%...` 名字。

### 2.2 绑定身份与 label

- **身份来自卫生解析后的稳定 ID**（scope/hname → symbol-id / local-id /
  field-id / type-id），显示名（spelling）只用于导出/展示/诊断；
- 模块级符号 ID 由 `(module-path, phase, defined-symbol-id)` 唯一确定；
  跨模块 import 解析为 provider 的 ID，不按字符串二次绑定；
- 局部绑定（formals/let/block define-var）在函数内唯一 `local-id`；
  struct 字段唯一 `field-id`；
- label 使用结构化 chain（模块路径/函数/块/数据/常量等 parts），
  不是简单字符串拼接；代码/数据/链接符号跨 world 比较前规范化；
- 当前实现用 `path__name` scoped symbol 作为过渡，完整实现迁移到上述
  ID/chain 模型；显示名/路径变化不得悄悄改变链接身份。

### 2.3 require / provide / replace

- 复用 `common/module-spec.rkt` 的 variant struct，不再临时解析 datum：
  - require：模块路径、`rename-in`、`prefix-in`、`only-in`、`except-in`、
    `for-phase`/`for-syntax`；
  - provide：裸名字或 `(value ...)`/`(type ...)`/`(macro ...)`、
    `all-defined-out`、`all-from-out`、`rename-out`、`prefix-out`、
    `except-out`、`for-phase`；
- value/function 与 type（struct/layout）分别投影；跨模块类型/布局查询
  provider 的 struct/layout 定义，不复制声明副本；
- import 是别名，不复制 global/code；未导出名字不可见；冲突默认诊断；
- 未定义/不支持的 spec、缺失导出、冲突、phase mismatch 均报诊断，不静默忽略；
- `(replace <form>)` 覆盖被包住的 require/provide/绑定项，是唯一覆盖方式；
- `layout-bind` 把本模块自身变量/函数绑定到显式 layout 符号（不参与
  provide/require）；`bind-rt-entry` 导出 raw entry 并生成边界 manifest（§9）。

### 2.4 初始化、入口与编译单元

- 模块级名字环境是 **letrec 预绑定**：同一模块所有函数/全局/类型在解析 body
  前已建立绑定，因此名字允许前向引用；
- **初始化按源码顺序执行**：与名字前向引用无关；运行期读尚未初始化的 global
  得到当前存储值（零初始化 global 为 0），不做 letrec 重排；
- 模块按 provider-first 拓扑初始化；每模块生成 `rt_module_init_<path/id>`；
  静态可物化字面量进 `data`（含必要 label 重定位），其余进 `bss` + init；
- 入口：reader 标注入口模块；rt declare 取入口模块第一个函数声明（或未来显式
  entry 协议）生成 entry 信息，lower/后端只消费 entry；
- `%rt-start`/`__init` 按拓扑调用模块 init 后进入/尾调 entry；
- 所有模块在编译期展开，运行期没有模块系统/动态加载；第一版整程序编译，
  模块接口摘要保留供后续分离编译/链接。

---

## 3. 类型系统

### 3.1 类型全集

```text
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | bool | char | void | never
    | addr
    | (ptr τ)
    | val
    | string | bytes
    | (lambda-ptr (τ ...) τ)
    | (struct <label-chain>)
    | (array τ n)          ; n >= 1 常量
    | (vector τ n)         ; n >= 1 常量
```

- `b*` 无符号位模式/模 2^width；`s*` 补码有符号/算术模 2^width；
- `bool` 仅规范 0/1，无隐式 truthiness；
- `char` 4B Unicode scalar（合法码点，排除 surrogate）；
- `void` 无值；`never` 控制流 bottom；
- `addr`/`(ptr τ)`/`val`/`lambda-ptr`/`string`/`bytes` 均为 8B raw 值；
  `val` 是 opaque word，不是 GC 追踪根；
- `struct` 是名义值聚合；`array/vector` 是固定长度同质值聚合。

**前端类型 → 后端最小核心类型投影**（单向显式步骤）：

```text
char              -> b32
string / bytes    -> (ptr b8)
(vector τ n)      -> (array τ n)
其余              -> identity（含 struct/array/ptr/lambda-ptr/bnum/bool/addr/val/...）
```

下游/backend 不重新解释语言类型名；语言层的 `char/string/bytes/vector`
语义（UTF-8 校验、可变性、bounds 规则等）由 rt 前端/运行库保证。

### 3.2 大小、对齐与表示

| 类型 | 大小 | 对齐 | 表示 |
|---|---:|---:|---|
| b8/s8、bool | 1B | 1 | raw bit / 规范 0/1 |
| b16/s16 | 2B | 2 | raw / 补码 |
| b32/s32 | 4B | 4 | raw / 补码 |
| b64/s64 | 8B | 8 | raw / 补码 |
| char | 4B | 4 | b32 Unicode scalar |
| addr/(ptr τ)/lambda-ptr/val/string/bytes | 8B | 8 | raw 64-bit handle/word |
| (struct <label>) | 字段自然布局后对齐 | max field align（<=8） | 字段按声明顺序 + padding |
| (array τ n) | n*stride(τ)，对齐到 align(τ) | align(τ) | 连续 n 元素，无长度字 |
| (vector τ n) | 长度字/头 + n*stride(τ) | max(8,align(τ)) | 固定长度值聚合（长度信息可含头部，按 layout 定义） |

- `stride(τ)=align-up(size(τ),align(τ))`；
- `string`：immutable UTF-8 handle（8B raw）；字面量在 literal 层验证 UTF-8；
- `bytes`：mutable bytevector handle（8B raw，`bytevector` 表面别名）；
- 二者前端是可区分的 8B handle，底层 descriptor/对象布局由 ABI/runtime 统一
  定义（实现时进 `abi/layout.rkt`），rt 语言不直接对其做字段算术；
- `val` 不得作为 struct 字段或 array/vector 元素；不得对 `val` 做算术/比较/
  字段访问/下标；
- struct 声明与布局：
  - `(struct <label-chain> ((τ field) ...))`：自然布局，字段顺序 + 对齐，
    大小对齐到最大 field align；
  - `(layout-struct <label-chain> size align ((τ field offset) ...))`：显式
    size/align/offset（用于兼容/绑定外部布局），需校验无非法重叠/越界；
  - 字段名唯一；by-value 递归 struct 报诊断，经 `(ptr (struct ...))` 递归允许；
- 编译期查询：`sizeof`、`alignof`、`offsetof`、`array-bytes` 及
  `layout-addr/layout-end/layout-size/layout-align`（layout 引用可产生内部
  `(layout-ref name kind)` 常量；具体地址由可选 boundary adapter 提供，
  非 rt trunk 必需产物）。

### 3.3 类型检查规则

1. **无隐式转换**：`b8↔b16↔b32↔b64↔s*↔addr↔(ptr τ)↔val` 等具体类型之间
   禁止隐式赋值、传参、返回或混合运算；聚合赋值/传参/返回只允许完全相同聚合
   类型（nominal struct / array/vector 元素+长度一致）。
2. **整数字面量**：fresh integer ivar；由使用处上下文统一；未约束默认 `s64`；
   收口后检查 literal 范围；这是字面量定型，不是具体类型转换。
3. **运算类型对应**：
   - `+ - * / rem band bor bxor`：操作数同型，结果同型；
   - `neg bnot`：操作数/结果同型；
   - `= != < <= > >=`：操作数同型，结果 `bool`；比较支持整数同型以及
     相同 `char/string/bytes` 的相等/不等（string/bytes 语义由运行库定义）；
   - `shl shr sar`：按本项目规则采用**左右同型、结果同型**（参考设计允许
     右操作数 `b64` 作为计数；若放宽需作为显式类型规则修订）；
   - `land lor lnot`：只接受 `bool`，结果 `bool`；
   - 不做隐式数值提升/截断/聚合↔指针转换。
4. **控制与绑定**：
   - `if` 三分支必需；test 必须 `bool`；两臂类型 join（相同或 `never` 吸收；
     字面量按上下文定型）；结果不能既 `void` 又具体值；
   - `when`/`while` test 必须 `bool`，body 是 `block`，整体类型 `void`；
   - `return` 与当前函数返回类型一致；`return` 类型为 `never`；
   - 函数体/`let` body/`when`/`while` body/`begin` 统一为 `block`；
   - `let` 顺序绑定：第 i 个 init 只能看到前面绑定，允许顺序遮蔽，同组
     前向/自引用 unbound；
   - block 内顶层 `(define (τ x) [init])`（内部 `define-var`）为该 block
     letrec 作用域：名字先进入 block env（可见前向），initializer 在声明
     位置按源码顺序执行；未初始化读取由定值检查/运行期语义处理；
5. **聚合**：
   - `(make S (field expr) ...)` 必须恰好覆盖所有字段一次、无重复；
   - `make-zero` 只接受 struct/array/vector；`array-of`/`vector-literal`
     元素统一到 elem 类型且长度一致；
   - 聚合不参与寄存器分配（§12.2）；值复制边界见 §4；
6. **place/内存**：
   - `place ::= var | (field place field-key) | (index place idx) | (deref ptr)`
   - field base 必须是 struct place（不能直接是 typed ptr）；
   - index base 必须是 array/vector place，index 收口到 64-bit 无符号 `b64`；
   - `(deref ptr)` 取 typed ptr 的 pointee；`(deref raw T)` 用显式 T；
   - `(addr-of place)` 结果是 `(ptr place-type)`；被取地址标量由 storage-plan
     放到帧槽；place 读归一为 `read`，写归一为 `set!`；
7. **`val` 限制**：只可赋值/传参/返回、`value-tag`、受控 `unsafe-borrow`；
   不得算术/比较/解引用/下标/字段访问；不得作为聚合字段/元素；
8. **重复/遮蔽**：参数/字段/导出重名报错；内层 let 可显式遮蔽外层但
   local-id 不同；模块同名冲突默认错误，`replace` 才覆盖；
9. **typed AST 收口**：check 输出后所有 AST/place 类型非 `#f`、无类型变量/
   ivar；lower 不再推导类型或按显示名查绑定；
10. **不自动运行期整数检查**：`/`/`rem` 不插除零/溢出检查；字面量除零等
    可编译期诊断；数组索引 raw 语义（具体 vector 索引边界若需要运行期检查，
    必须由显式 primitive/运行库实现，不作为编译器隐式 trap）。

### 3.4 reader、literal 与默认语法

- rt reader 独立完整：`(...)/[...]/{...}` 等价、行注释 `;`、可嵌套块注释
  `#|...|#`、datum 注释 `#;`、`|escaped symbol|`、整数/布尔/字符串/字符/
  bytes/vector 等；
- quote/quasiquote/unquote 不是 rt 语法，reader 直接报错；不存在 `#%quote`；
- reader 规范化 head：

| 源形式 | 核心形式 | 语言值 |
|---|---|---|
| 整数 | integer atom | 上下文整数类型；范围检查 |
| `#t/#f/#true/#false` | boolean | bool |
| `#\A/#\space/#\x41` | `(#%utf8 spec)` | char（literal 层解析名字/码点） |
| `"..."` | `(#%string b ...)` | string（immutable UTF-8，验证字节） |
| `#u8(...)`/`#vu8(...)` | `(#%bytes b ...)` | bytes（mutable bytevector） |
| `#(e ...)` | `(#%vector e ...)` | `(vector τ n)`，元素是表达式 |

- `#%...` 是编译器求值形式不是宏：macro 层原样保留，rt literal/parse 负责
  转成强类型字面量；`#%` 是保留前缀；
- `string` 与 `bytes` 核心形式/类型严格分开，不合并；
- char spec：合法 Unicode scalar 整数、名字（`space newline tab return nul
  null altmode backspace delete escape alarm vtab page`）、`x`+hex、
  单字符；未知名字报诊断；
- 编译期标量常量优先用普通宏展开为 literal，不占运行时函数/global；
- 默认语法模块 `#%rt-default-syntax` 提供 `cond`/`unless` 等宏；`when` 是核心
  形式，`unless` 展开为 `(when (lnot test) ...)`；`cond` 支持普通/单表达式/
  `=>`/`else` 规则；宏只做语法展开，不做常量判断；
- 常量 `if` 分支消除由 optimize/lower 通用完成（§5.4）。

### 3.5 显式转换与边界原语

禁止隐式转换，跨类型必须显式调用（名称/语义按参考设计核心）：

| primitive | 类型规则 | 语义 |
|---|---|---|
| `(truncate τ expr)` | 整数或 char -> 更窄整数/char（目标宽度 <= 源） | 截断低位 |
| `(zext τ expr)` | 无符号整数或 char -> 更宽整数 | 零扩展 |
| `(sext τ expr)` | 有符号整数 -> 更宽整数 | 符号扩展 |
| `(bitcast τ expr)` | 同宽整数互转；char↔32-bit 整数；指针/lambda-ptr↔64-bit 值/指针 | 保留 bit 模式 |
| `(ptr-null)` / `(ptr-null? p)` | 产生地址零 / 地址 -> bool | 支持地址/指针视图 |
| `(ptr-add p n)` / `(ptr-sub p n)` | 左地址，右 `b64`，结果保留左前端类型 | 字节/按元素地址移动按 primitive 定义 |
| `(ptr-diff a b)` | 两侧地址 -> `s64` | 地址差 |
| `(load τ p off)` / `(store τ p off v)` | τ 必须 scalar/raw（bnum/bool/addr/char/string/bytes/ptr/lambda-ptr）；p 地址类型；off 收口 b64 且 core 中必须立即数 | 显式内存读写；动态偏移先算地址 |
| `(object-as-layout e τ)` / `(layout-as-object e τ)` | 显式地址/布局转换（unsafe） | 只用于受控边界/runtime helper |
| `(make-foreign ...)` / `(foreign? e)` / `(foreign-ptr e)` / `(value-tag e)` / `(unsafe-borrow e)` | 显式 foreign/val 边界原语 | 只允许受控 runtime/helper，不得把 managed 指针长期存 raw 槽 |

- 转换 primitive 自身是显式语义步骤，不构成未声明处的自动 cast；
- 未来新增转换必须遵循同一显式表与负例测试。

---

## 4. 值语义、聚合布局与调用 ABI

### 4.1 标量、聚合与存储位置

- **可寄存器分配的 raw 值**：整数、bool、char、addr、`(ptr τ)`、
  `lambda-ptr`、`string/bytes`（8B handle）、`val`；
- **不参与寄存器分配**：`struct/array/vector` 值聚合与取地址（address-taken）
  标量，全部存放在帧槽/全局槽/参数槽，按字节复制/清零；
- 标量参数：callee 参数槽 + 入口显式 load 到 vreg；
- 聚合返回值：hidden `sret` 指针参数 + caller 返回临时槽；
- 聚合参数/局部：连续 frame slots，自然对齐；frame layout 由 storage-plan
  与 frame pass 一次定稿（§12.3）。

### 4.2 struct / layout-struct

- `(struct label ((τ field) ...))`：
  - 自然布局：`offset[0]=0`，
    `offset[i]=align-up(offset[i-1]+size[i-1], align[i])`；
  - struct align = max field align；size = align-up(end, align)；
- `(layout-struct label size align ((τ field offset) ...))`：
  - 显式 size/align/offset，仍为 nominal 值聚合；
  - 校验 align 为 2 的幂（>=1）、offset 自然对齐/不越界/字段不重叠；
- 禁止 `val` 字段；字段名重复报诊断；by-value 递归非法，指针递归允许；
- 聚合复制语义：逐字节/逐槽复制，pad 内容不保证；赋值/传参/返回均复制值；
- 跨模块结构布局通过 provider 的 struct/layout 声明查询，不复制字段表副本。

### 4.3 array / vector

- `(array τ n)`：`n` 个元素连续排布，无运行期长度字；索引 raw 语义不插
  运行期越界检查；
- `(vector τ n)`：固定长度值聚合；布局按 §3.2（含长度信息/头由 layout 定义），
  `vector-literal` 构造时长度一致；非常量索引边界检查若需要由显式 runtime
  primitive/库完成，编译器不隐式插入 trap；
- 聚合元素按 `stride(τ)=align-up(size,align)` 排布；`sizeof/alignof/
  array-bytes/offsetof` 在编译期计算。

### 4.4 rt 调用 ABI 分类

在“参数槽在 callee 帧、返回在 rv、无 callee-saved scratch”的骨架上：

1. **标量参数**：每个源参数占 callee 参数区一个或多个按宽度对齐的 raw 槽；
   调用者按目标 param offset 写入宽度对应的 load/store（1/2/4/8B）；
2. **聚合参数**：按字节复制到 callee 的 raw 参数槽；callee 在自身帧内按
   struct/array layout 访问；修改被调副本不影响调用者；
3. **返回值**：
   - 标量/`void`、以及小聚合（如 <=8B 按具体分类）经 `rv`；
   - 大聚合/`struct`/`array`/`vector` 返回：源级签名之后追加隐藏 raw 指针
     参数 `sret`（kind=sret），caller 在自身帧预留结果临时槽并写入其地址；
     callee 将结果按字节复制到 sret 指向存储；`rv` 无意义；
   - `frame-layout`/`code-abi` 记录每个 ABI 参数的 `(index, offset, kind=raw|sret,
     width, align)`；`param-slots` 为显式偏移数组；
4. **调用/返回序列**：按 ABI 建帧（返回地址/父偏移/参数复制）、`sfp=new`、
   跳入口；返回读 `SFP[0]/SFP[1]/seg`；不保存 scratch；
5. **尾调用**：
   - 直接/间接尾调用复用当前帧，参数槽不覆盖帧头；
   - 参数/聚合源与目标重叠时先 staging/安全方向复制，无法静态证明则保守
     fallback 普通 call+return（语义仍为尾调用）；
   - 聚合返回尾调用把当前 sret 指针转发给目标；
   - 栈检查失败按 ABI 申请新段并保留返回/父帧 underflow 记录；
6. **歧义/边界**：聚合参数按字节复制；若目标含聚合参数，尾调用原地快路径
   需可证明无重叠或有 staging，否则 fallback。

### 4.5 lambda-ptr 与 call-descriptor

- `(lambda-ptr (τ ...) τ)` 是 8 字节 raw 值，指向 rodata 的 **rt call-descriptor**；
- descriptor 建议/设计形状（位置无关，8 对齐）：

```text
+0              entry - descriptor 的代码地址偏移（b64）
+8              frame-size（b64）
+16..           abi param offset[0..n-1]（b64；含 hidden sret 槽）
```

- 类型携带静态签名（参数/返回类型），同签名函数类型相等；
- `(lambda-ptr-ref <fn>)` / `lambda-ptr` 声明糖产生 descriptor 指针；不隐式把
  函数名变成整数；
- 间接调用 `(lambda-ptr-call target arg ...)` lower 为 `call-ptr`：
  建帧前从 descriptor 读 frame-size 做栈检查、按 param offsets 复制参数、
  读 entry 后间接跳转；无 closure/arity/GC 检查（静态类型保证形状）；
- 溢出 slow path 用运行期 frame-size 计算新段大小并从段 arena 分配；
- `tailcall-ptr` 语义为尾调用；动态重叠无法证明时 v1 可保守 fallback 普通
  间接 call + return（后续再做动态安全原地重建）；
- descriptor 可含签名/manifest 供 boundary/调试校验；普通 rt 调用以静态签名
  为准。

---

## 5. 表达式、求值顺序与核心形式

### 5.1 模块级声明

```text
(define (name (τ param) ...) ret body ...)   ; 函数
(define (τ name) [init])                     ; 全局变量（初始化按源码顺序）
(struct <label> ((τ field) ...))             ; 自然布局
(layout-struct <label> size align ((τ field offset) ...)) ; 显式布局
(lambda-ptr <name> ...)                      ; lambda-ptr 声明糖（设计）
(bind-rt-entry <id> ...)                     ; raw entry + boundary manifest
(layout-bind <id> <layout-symbol>)           ; 保留协议
(require ...) (provide ...) (replace ...)    ; 模块协议
```

- 函数 body 非空且是 `block`；最后表达式类型兼容返回类型；`return` 可提前返回；
- 全局 init 在 runtime phase 按源码顺序求值；名字环境 letrec 前向可见；
- 编译期标量常量优先用宏展开，不占运行时 global；
- `bind-rt-entry`/`layout-bind` 的 driver/link 消费在 boundary 阶段实现。

### 5.2 核心 AST 节点集合

typed AST 是带字段的 immutable variant struct 集合；下表名称是节点/打印标签，**不是**
tagged list。每个节点 struct 显式携带 srcloc、收口后的 type 及各字段；打印视图
`(ast ...)` 只用于 dump/测试/诊断，不得被任何 pass 当作输入。primitive 操作数同样使用
强类型 variant（expr / type / field-key 等），不用 `(ast)`/`(type τ)` 列表编码。

关键节点：

| tag | 说明 |
|---|---|
| `literal` | integer/boolean/char/string/bytes/layout-ref；类型已收口/范围校验 |
| `var` | 已解析 key（local-id/symbol-id） |
| `define-var` | block 内 letrec 局部定义；`key btype init-or-#f`；节点 type=void |
| `set!` | `(set! place value)`；类型完全相同；先求值 rhs，再求 place 地址，后写；结果 void |
| `if` | 三分支必需；test bool；值/丢弃/尾上下文分别 lowering |
| `when` | `(when test block)`；单臂 guard 区域；结果 void |
| `while` | `(while test block)`；循环区域；结果 void |
| `return` | `(return)` 或 `(return expr)`；类型 never；不调用后续 continuation |
| `block` | 顺序表达式列表；`begin`/函数体/let body/when/while body 统一归一；空 block 类型 void |
| `let` | `(((τ key) init) ...) body-block`；顺序绑定 |
| `call` | 直接调用：静态 label/callee ID + args |
| `lambda-ptr` | 函数指针常量，类型为目标函数签名 `(lambda-ptr ...)` |
| `call-ptr` | 间接调用：运行期 target 表达式（lambda-ptr）+ args |
| `prim` | 同质原语/带类型参数/字段参数：`name operand...`；operand 为强类型 variant（expr / type / field-key） |
| `addr-of` | `(addr-of place)` -> `(ptr place-type)` |
| `read` | `(read place)`；标量 load / 聚合按值复制到临时聚合槽 |
| `make` | `(make struct-type (field expr) ...)`：字段全/不重复 |
| `zero` | `(make-zero target-type)` 聚合清零 |
| `array-of` | `(array-of elem-type expr ...)` |
| `vector-literal` | 同 `array`，产生 `(vector elem n)` |
| `asm` | inline asm（§6） |

**place 子语言**（以下 BNF 只描述语义形状；实现为 struct variant
`place-var` / `place-field` / `place-index` / `place-deref`，不用列表）：

```text
place ::= var(key)
        | (field place field-key)
        | (index place index-expr)
        | (deref ptr-expr)         ; typed ptr 取 pointee
        | (deref raw τ ptr-expr)   ; 显式 raw 类型视图
```

- place type 是该存储位置的类型；`read`/`set!`/`addr-of` 消费 place；
- `field` base 必须 struct place；`index` base 必须 array/vector place，
  index 收口到 `b64`；`addr-of` 对标量变量强制其走帧槽；
- 读未初始化的严格定值检查属于后续补充；block letrec 作用域保留声明位置
  初始化语义。

### 5.3 求值顺序

- 表达式从左到右求值；函数实参按源码顺序求值到 caller 槽/临时槽后建帧；
- `block`/`let`/`make`/`array-of`/`vector-literal`/调用参数严格从左到右；
- `if` 只求值选中分支；`when` 仅 test 为真时求值 body；`while` 每次为真
  求值 body；
- `set!`：先求值 rhs，再求值 place 子表达式（从左到右），最后 store/copy；
- 非最后 block 项/discard 上下文丢弃值，任何类型（含 void/never）合法；
  `never` 路径终止后不再发射后续 lowering 指令；
- 多参数同质原语（`+`、`<`、`land` 等）**严格从左到右求值一次，不短路**
  （`land/lor` 也不短路；短路用 `if`/`when` 表达）；`!=` 保持二元。

### 5.4 核心 primitive 与语义

**整数/位/布尔**（操作数同型，signed/unsigned 按类型分派）：

```text
+ - * / rem neg
band bor bxor bnot
shl shr sar
= != < <= > >=
land lor lnot
```

- 溢出按 2^width 回绕；不插运行期除零/溢出检查；字面量除零等可静态诊断，
  optimize 不折叠除零/越界移位；
- `shl/shr/sar`：按本项目规则左右同型，结果同型；`shr` 逻辑右移，
  `sar` 算术右移；`shl` 移位量按目标宽度低位掩码（具体规范写入测试）；
- 比较：两侧同型（整数/相同 char/string/bytes），结果 bool；
- `land/lor/lnot` 只收 bool；
- 可变参数原语按 arity class：
  - `fold-left`：`+ * band bor bxor` 及左结合 `- / rem`（min arity 2，
    max 无上限）；
  - `chain`：`< <= > >=`（相邻比较 + `land`，严格求值）；
  - `all-equal`：`=`（相邻相等链）；
  - `fixed`：`!=` 二元、一元 `neg/bnot/lnot`、移位二元、内存/转换等；
  - 不定义 `(+)` 等零元 identity；一元取反用 `neg/bnot/lnot`；
  - Core IR 只保留二元 `binop/cmp`，多参数在 lower 链式展开。

**指针/地址/内存**：

```text
ptr-add ptr-sub ptr-diff ptr-null ptr-null?
load store
addr-of / read / set!
```

- `(load τ p off)` / `(store τ p off v)`：τ 只能 scalar/raw；p 为地址类型；
  off 在 Core IR 必须是立即数（动态偏移先 `ptr-add`/`lea`）；
- 指针/地址不隐式互转；显式转换见 §3.5；
- `ptr-add/ptr-sub` 保留左前端类型；`ptr-diff` -> s64；`ptr-null?` -> bool；
- `addr-of place` 得到 `(ptr τ)`；标量变量被取址后 storage-plan 放帧槽。

**编译期查询**：

```text
sizeof alignof offsetof array-bytes
layout-addr layout-end layout-size layout-align
```

- 结果 `b64`；类型/字段实参不是表达式；可在 optimize 折叠为常量；
- `layout-ref` 只作为受控内部引用/可选 boundary metadata，不属于 rt trunk
  必须发射的数据。

**显式转换/边界原语**：见 §3.5（`truncate/zext/sext/bitcast`、
`object-as-layout/layout-as-object`、`make-foreign/foreign?/foreign-ptr/
value-tag/unsafe-borrow`）。

### 5.5 optimize 与不可达裁剪

- optimize 只做：
  1. 纯常量原语折叠（整数/布尔/比较/位/移位/转换/编译期查询）；
  2. 常量函数识别与调用折叠（无条件返回标量、参数未用、安全纯体；
     实参副作用安全判定）迭代到不动点；
  3. 不可变 let 标量常量传播（set!/addr-of/asm out/inout 写入安全）；
  4. 全局初始化不被错误静态化（初始化顺序语义保持）；
- 不折叠含 call/asm/load/store/place 读写/set!/可能改变错误时机的表达式；
- 常量 `if` 在 lower 变无条件 `jump`，配合统一不可达 block prune；
- 所有 lower 输出 block 顺序确定，prune 后 vreg/slot 同步清理/重编号。

---

## 6. inline `(asm ...)` 设计

inline asm 是**分析边界不是分配边界**：

```scheme
(asm
  (bind ((in x a)
         (in base p)
         (inout y r)
         (out z o)
         (temp t (b64))))
  (effects :memory-write)
  (fixed-reg t x31)
  (add t a 1)
  (store 8 p 0 t))
```

### 6.1 bind 模式

```text
(in    rt-var asm-name)
(out   rt-var asm-name)
(inout rt-var asm-name)
(temp  asm-name (τ))
```

- `in/out/inout` 左侧是 rt 变量（局部/全局/导入/layout-bind 变量）；
  对 vreg-backed 标量变量**直接复用其已有 vreg**（别名），不做边界复制；
  全局变量在 asm 边界由 lower 显式 global-get/global-set；聚合/slot/取地址
  变量不支持（报诊断）；
- `temp` 无 rt 绑定，必须显式类型；lower 创建 `kind=asm` 新 vreg；
- asm-name 是 region 局部名字，不能与物理寄存器同名（`x0` 作为常量零例外）；
- raw instr 操作数只能写 asm-name；物理寄存器只能出现在 `fixed-reg` 第二参数
  （`x0` 可读作零，不能钉）。

### 6.2 fixed-reg

- `(fixed-reg asm-name preg)`：只接受 GPR；`x1..x31`（含 ABI 固定角色）
  可钉，别名规范化 `xN`；`x0` 不可钉；
- v1 只允许钉 `temp`（避免 precolor 扩散到整个函数）；
- 同块两个 vreg 不得钉同一 preg；duplicate fixed 报诊断；
- fixed 活跃范围是整个 asm；liveness 通过 asm all-vregs clique 表达；
- fixed temp 可读作物理寄存器入口状态，不作为 vreg live-in 传播；
- 固定角色寄存器只在受控 runtime helper/asm adapter 中使用；修改固定角色即
  改变 ABI 状态，由 runtime 语义保证；普通 rt 函数不得把固定角色当私有 scratch。

### 6.3 effects 与约束

- 表面 effects：`:memory-read`、`:memory-write`、`:memory`、`:trap`、
  `:csr-read`、`:csr-write`、`:csr`；`:memory`/`:csr` 表示读+写；
- 实现须校验声明覆盖实际 raw instr 的内存/CSR 效果；未实现的 token 报
  `unknown asm effect` 诊断；
- asm 是直线块：禁止 label/branch/jump/call/ret/mret/sret；禁止 `la`
  伪指令；取地址通过 rt `addr-of`/显式地址表达式作为输入；
- 支持 GPR 指令、A 扩展（AMO/LR/SC）、Zicsr、`fence/fence.i/ecall/ebreak`；
  load/store size ∈ {1,2,4,8} 且与类型匹配；
- asm 表达式类型 = 第一个 `out/inout` 绑定类型；没有则 `void`；
- 指令操作数保持 native 顺序，emit 为 raw item 原样交外部汇编器。

### 6.4 分析/分配/物化流程

1. lower 对 bind 完成 vreg 复用/创建/fixed 标注；
2. `asm-analysis` 从 raw instr 计算 reads/writes/effects，校验方向/覆盖/
   非 fixed temp 先定义后读、fixed temp 可读物理入口状态、inout 既读又写、
   binding 不重名/不共享 vreg、无物理寄存器（x0 例外）；
3. liveness 直接用 reads/writes；不与 in/out mode 混用；
4. interference 额外对所有 asm vregs（bind ∪ fixed）建 clique，并与
   live-after 连边；fixed vreg 进入 `inst-info.fixed-map`，预着色/unspillable；
5. materialize：asm-name -> preg；当前 emit 要求 binding 位于寄存器 home，
   spilled asm 绑定在 asm 前后的 scratch materialization 留待后续；
   fixed 不可 spill；raw instr 中不得残留 vreg/asm-name；
6. final IR 只保留 effects/instrs，emit raw item；不在 asm 前后生成隐式
   mov/load/store 复制 in/out。

v1 限制：fixed 只钉 temp；in/out/inout 只看 vreg-backed scalar；
不支持聚合/全局/layout 变量的 asm bind；不支持 asm 内控制流。

---

## 7. 内存模型、段与镜像布局

### 7.1 内存区域（QEMU virt 固定 profile）

当前 profile（`target.rkt` / `design/backend.md §2`）：

| 区域 | 起始 | 说明 |
|---|---:|---|
| code | `0x80000000` | 64KiB 基线代码段（超出触发长跳转约束） |
| rodata | `0x80010000` | 描述符/常量/字符串/bytes/边界 manifest |
| data | `0x80020000` | 可静态初始化全局/数据 |
| bss | `0x80030000` | 零初始化全局/hole 段 |
| scheme heap | `0x80040000` | 当前 scheme bump（未来 GC semispace） |
| initial stack segment | `0x80100000` | 64KiB 初始段 |
| segment arena | `0x80200000..0x80600000` | 固定 64KiB 段 arena |

完整 rt world 建议预留（实现时进 ABI/target 单一来源并加 golden）：

| 区域 | 建议范围 | 用途 |
|---|---|---|
| rt arena | `0x80600000..0x80a00000` | rt 段/堆 arena（helper/string/bytes 临时） |
| world-context/init-desc/boundary-state | `0x80a00000..0x80b00000` | L3 冻结块与 per-context 状态 |

### 7.2 rodata / data / bss

- rodata：字符串/bytes 常量、lambda-ptr call-descriptor、boundary manifest、
  rt/scheme 描述符与调试名、必要的 layout/type 元数据；当前项目的
  code-desc/frame-layout/code-map/type-desc 继续用于调用/工具/boundary，
  不被当作 rt 帧 GC root map；
- data：静态可物化全局（标量/聚合常量、字符串/bytes 句柄、label 重定位项）；
  rich-data 支持 label chain 重定位；
- bss：零初始化/运行期初始化全局；module init 按源码顺序执行；
- 所有标签由稳定 binding ID/label chain 生成，输出确定。

### 7.3 内存模型/别名/顺序

- 单 hart 顺序一致；无并发数据竞争；编译器不重排跨 call/asm/global store/
  place 的内存访问；inline asm 保守视为内存 seq-point（除非显式声明）；
- 语言级 load/store 保证自然对齐；通过 raw 指针强制非对齐/越界访问为 UB；
- `addr`/`(ptr τ)` 无 provenance/生命周期检查；逃逸栈指针在使用点前必须仍
  有效，否则 UB；
- `val`/raw 指针不被 scheme GC 追踪；rt 代码不可长期持有 managed scheme 指针。

---

## 8. 运行时与 runtime helpers

### 8.1 helper 契约

- 所有 runtime helper 使用统一 raw 帧协议与调用/返回/分段栈 ABI；
- helper 名称集中在 `runtime-abi.rkt`；codegen 不写裸标签字符串；
- 少量必须 asm 的 adapter（boot/trap/overflow/underflow）由 backend 生成；
  其余 helper 优先用 rt 编写并由同一后端编译；
- helper 不产生 GC 根；只有受控 scheme GC 路径由 scheme world 保存根；
- 编译期标量常量/ABI 偏移常量可由共享宏/生成 `.rt` 模块提供，避免手写魔数。

### 8.2 helper 目录（目标）

| 标签/类别 | 契约 |
|---|---|
| `rt_boot` / `rt_halt` | 初始化固定寄存器/段/arena，halt/trap 出口 |
| `rt_stack_overflow` / `rt_stack_underflow` | 段 arena 分配/父段恢复（ABI §8） |
| `rt_trap` | 显式致命失败 helper（runtime/helper 使用，不自动插核心运算） |
| `rt_memcpy` / `rt_memmove` / `rt_memset` | raw 字节复制/填充（聚合复制/构造） |
| `rt_arena_alloc` | 从 rt arena bump 分配（对齐），失败走 fatal/trap |
| `rt_gc_collect` | 仅 scheme 受控路径；rt 用户代码不可调用 |
| `rt_boundary_call` / adapter | scheme→rt 切换协议（§9），rt 不解释 scheme 语义 |
| `rt_world_init` / `scheme_world_init` | L3 `__init` 阶段两 world 初始化（§9/§7） |

### 8.3 聚合复制与初始化

- 小聚合按槽/宽度 load/store；大聚合内联复制（小常量长度）或调用
  `rt_memcpy`/`rt_memmove`；值复制要求源/目标重叠时使用 memmove/staging；
- 聚合构造（`make`）可先 `zero` 再按字段写/复制；`vector-literal`/`array-of`
  按元素顺序拷贝；
- 聚合全局初始化：静态可物化的进 data（含重定位），否则 bss + module init；
- pad 字节不保证；比较聚合/内存需按字段/显式字节比较。

### 8.4 运行期失败码（runtime fatal，非语言自动 trap）

| code | 含义（仅显式 fatal/helper 使用） |
|---:|---|
| 1 | 通用显式 trap |
| 2 | 保留（除零等核心运算不自动 trap） |
| 3 | 保留（数组/vector 索引核心不自动检查；库可显式处理） |
| 4 | 非法显式 cast/char 码点（若实现显式检查） |
| 5 | rt arena 耗尽/分配失败 |
| 6 | segment arena 耗尽 |
| 7 | boundary/manifest 校验错误 |
| 8 | 未实现/非法运行时路径 |

QEMU 测试通过 halt/trap 出口低 8 位验证；保留 255 为通用 fatal。

---

## 9. scheme ↔ rt boundary（完整设计）

### 9.1 方向与隔离

- 只允许 `scheme → rt`；rt 不得 `require` scheme、不得回调 scheme 闭包；
- 两 world 各自拥有活动栈/arena；`ctx` 指向 per-process world-context，
  保存 scheme/rt 的 `seg/slim/sfp/lim/ap` 等固定角色镜像；
- 调用前 scheme 保存现场/根，切到 rt world 的 rt-stack/rt-arena 固定角色；
  返回时 rt 写回 ctx、恢复 scheme 固定角色；
- rt 帧 raw/no-scan，scheme GC 不扫描 rt 帧；rt 调用期间无 rt 帧残留于
  scheme continuation。

### 9.2 三层契约（L1/L2/L3）

- **L1 raw link**：section（code/data/hole）、code/data/anchor export/import、
  code-abi（frame-size/header/params/ret）、world-artifact、可序列化 world 文件；
  不含转换/GC/live-map/边界语义；
- **L2 boundary manifest**（消费方 scheme compiler 拥有，link 层校验）：

```text
boundary-manifest:
  link-abi
  entries:
    symbol          ; 解析到唯一 L1 code export
    args            ; conversion-type list
    ret             ; conversion-type
    state-param     ; #f | 0-based rt 参数下标
    flags           ; leaf | may-gc?
conversion-type: raw | addr | fixnum | boolean | void(ret)
```

  校验规则：
  1. link-abi/entry symbol 唯一且解析到 L1 code export；
  2. `len(args) + (state-param 存在 ? 1 : 0) = rt code-abi 参数数`；
  3. rt 参数 kind=raw width=8；ret=void 对应 void，否则 raw8；
  4. `may-gc?` 必须带整数 `state-param`；flags 至多一个 leaf/may-gc?；
- **L3 image plan**：worlds/boot/entry/init-desc/context/section-order/image；
  boot 只读冻结 init-desc/context 并跳 `__init`；`__init` 调用
  `rt-world-init(ctx, init-desc)` / `scheme-world-init(ctx, init-desc)` 后按
  entry-world dispatch；L3 不重新解释符号解析/转换/GC 语义。

### 9.3 冻结 raw 块（设计参考；实现时定版进 ABI）

参考设计把跨世界状态固定为以下块（数值仅是待本项目 ABI 重新定版的参考，
不直接搬常量）：

```text
world-context (16B 对齐):
  scheme 角色槽（seg/slim/sfp/heap-lim/heap-ap/live-map/resume...）
  rt 角色槽（rt-seg/rt-slim/rt-sfp/rt-arena-lim/rt-arena-ap/rt-entry/rt-rv...）
  flags / boundary-state / stack/arena 元数据

init-desc (8B 对齐):
  entry-world / entry / context / runtime-state / code-map / underflow-entry /
  global-roots / stack-arena / heap / snapshot-arena / rt-stack / rt-arena ...

boundary-state (per-call raw 槽，位于 scheme caller frame 内):
  live-map / ctx / scheme 固定角色镜像 / heap / reserved

runtime-state:
  heap from/to/end、seg-arena ap/lim、gc-alloc、snapshot free-list ...
```

- 布局常量由 ABI 单一来源声明并 golden 校验；rt 只拥有/解释自己的槽
  （rt-seg/slim/sfp/arena）。本项目 implementation 可按当前简洁布局逐步引入，
  不要求一次照搬参考尺寸。

### 9.4 boundary 调用协议

1. scheme caller 在 caller frame 分配 raw boundary-state 槽（或标记根槽）；
2. may-gc? 时保存 scheme 现场/live-map；把槽地址发布到 per-process ctx；
3. 保存 scheme 固定角色到 ctx；从 ctx 载入 rt 固定角色（rt 段栈/arena）；
4. 按 rt frame-layout/param-slots 建 rt 帧，写 raw 参数；有 state-param 时
   传稳定 ctx 句柄（不传可搬移的 boundary-state 地址）；
5. 调 rt entry（leaf 不发布 live-map；may-gc? 由 rt helper 从 ctx 取
   boundary-state 并通过 GC 协议更新搬移后的栈/边界地址）；
6. 返回后 rt 固定角色写回 ctx，scheme 从 ctx 恢复固定角色与现场，
   按 manifest 转换返回值到 scheme 值。

- scheme 对象跨边界只允许受控 `val`/opaque word/foreign pointer 或后续 handle
  协议；rt 不得对 managed 指针做标签/算术/长期保存期待 GC；
- rt 触达显式 fatal/trap 时整体程序退出，不返回 scheme；
- `bind-rt-entry` 生成 manifest；scheme wrapper/lower 消费 manifest，
  不解析源名字/不要求目标在 scheme module code-info 中。

---

## 10. 内存分配器/arena（rt 侧）

- rt 侧动态内存由 per-context rt arena（world-context 的 rt-arena-ap/lim）提供：
  `rt_arena_alloc(size, align)` 按 2 的幂对齐 bump 分配；失败 fatal/trap；
- 无 GC；无语言级 free；arena 生命周期由 boundary/context 作用域管理，
  边界返回后可在 context 层整体重置/复用；
- 分段栈 arena 与 rt 对象 arena 分开（固定角色/固定段服务）；alloca 失败与
  segment 耗尽有明确 fatal 路径；
- string/bytes 运行期创建、聚合常量临时、helper 临时使用该 arena 或调用者
  提供指针目标；
- 需要长期/共享对象由 scheme world 分配并经 boundary handle/foreign pointer
  协议传入；rt 不实现通用 GC 堆。

---

## 11. 错误处理、确定性与诊断

- reader/declare/parse/check/optimize/storage/lower/verify/backend 均产生
  结构化诊断（kind/who/message/srcloc/form/site），带 `srcloc`/`origin`；
- 编译期可诊断：类型不匹配/隐式转换、字面量范围/除零、重复绑定/参数/字段/
  导出、未知模块/导出、非法聚合（val 字段/递归 by-value/layout 重叠）、
  非法 cast/load-store、非法 asm（寄存器/effects/方向/控制流）、大帧超容量、
  不支持的 protocol spec；
- pass 返回 `(values output diagnostics)`；用户错误不中途抛宿主异常；
  driver/CLI 边界统一转异常/文本；
- 所有集合/id 输出顺序显式确定：源码顺序、声明顺序、ID 升序、固定候选/
  scratch 顺序；同一输入重复编译结果 `equal?`/字节一致。

---

## 12. 编译器内部架构（完整 rt 流水线）

```text
source text/files
  -> rt reader（surface text -> syntax struct 节点/#%... 形式；path/依赖/默认模块）
  -> macro frontend（宏/phase/模块图；#%... opaque）
  -> rt declare（命名空间绑定、struct/layout、签名、exports/imports、entry）
  -> rt parse（原始 AST；局部 key 已解析；类型未定）
  -> rt check（typed AST；类型/literal/place/aggregate/asm 全部收口）
  -> rt optimize（纯常量折叠/let 常量传播/常函数折叠）
  -> rt storage（storage-plan：vreg/slot/param/sret 分类）
  -> rt lower（四上下文 continuation lowering -> 共享 Core IR）
  -> backend engine（rt profile）
       verify -> dce -> cfg -> liveness -> weights -> interference
         -> allocate -> slot-coloring/caller-save -> materialize
         -> frame -> emit -> relax
  -> world/link/image（L1 artifacts + L2 manifest + L3 image plan）
  -> flat image
```

### 12.1 声明/身份/模块

- 模块级 letrec 预绑定，跨模块 provider-first 拓扑；import/export 投影解析到
  provider 稳定 ID；type/struct layout 从 provider facet/声明查询；
- 局部 formal/let/block define-var 绑定 local-id；字段 field-id；
- 模块最终产出 `module/core` 索引（有序 global-id/function-id/entry/init），
  不复制函数体；程序级 core index 只拼接 ID 引用。

### 12.2 类型/布局/存储计划

- 声明层建立 struct/layout 布局（size/align/field offsets）与类型定义；
- check 输出完全收口的 typed AST（不可变；不在原 AST 上就地改类型）；
- storage-plan 一次扫描决定：
  - `struct/array/vector` -> 帧槽（聚合，不参与 RA）；
  - address-taken 标量 -> 帧槽；
  - 标量参数 -> 参数槽 + entry 显式 load 到 vreg；
  - 其他 raw 标量（含 `val`/`char`/`string`/`bytes`/`ptr`/`lambda-ptr`）
    -> vreg；
  - 聚合返回值 -> hidden sret 槽/参数；
- vreg/slot/param id 函数内 dense，顺序确定（参数按签名顺序，局部按源码顺序）；
- 当前项目的 MIR 槽分配是简化基线（虚拟槽->帧槽）；完整实现迁移到上述
  storage-plan + 通用寄存器分配（§12.4）。

### 12.3 四上下文 lowering 协议

```text
lower-expr    ast k             ; 值上下文，正常完成调用 k(operand,state)
lower-discard ast               ; 丢弃上下文，不消费值
lower-tail    ast               ; 尾位置，必须产生 terminator/return
lower-place   place k           ; 位置地址，正常完成调用 k(addr,state)
```

- continuation 是否被调用表达正常完成 vs `never`/`return` 终止；
- lower 入口一次构建扁平 `key -> location` 环境（来自 storage-plan/
  globals），let/block 不扩展 env；block define-var 按声明位置写 init；
- `block`：非最后项 discard，最后项按上下文；`let` 顺序 init 写位置；
- `if`：value 分配结果目标（标量 vreg / 聚合临时槽）两臂写同目标后 join；
  discard 不分配结果；tail 两臂各自 terminator 不建 join；`never` 臂不连边；
  常量 bool test 发无条件 jump，最后统一 prune 不可达 block；
- `when`：单臂 guard 区域（test->body/exit），body discard；`while`：
  head/test/body/backedge/exit；两者结果 void；
- `return`：void/标量/聚合返回（聚合复制到 sret）；不调用后续 continuation；
- `set!`：rhs 先，place 地址后，store/copy；`place`：var 查 env 得 slot/global
  地址；field 加 offset；index 加 index*stride；deref 用指针值；
- 聚合构造 `make`：分配聚合临时槽、zero、按字段写/复制；`read` 聚合复制到
  临时槽；`addr-of` lower place 地址；
- string/bytes literal 生成确定性 const global（init-bytes）；layout-ref
  作为可选常量/占位，由 boundary adapter 消费；
- tail 位置的 direct/`lambda-ptr-call` 调用降为 `tailcall`/`tailcall-ptr`
  （聚合返回转发 sret）；void 调用不建结果 vreg；
- 所有生成/插入指令继承源 AST 的 `srcloc`/origin；输出 block prune 并保持
  源码顺序/确定 ID。

### 12.4 共享 Core IR 与后端设计核心

**Core IR 记录**（语言的已投影最小视图）：

```text
core-module-index(path/id, global-ids, function-ids, entry-label, image-init)
core-function(id, label, name, params, ret-type, vregs, slots, entry-block,
              blocks, srcloc, meta)
core-global(id, label, type, init(init-imm/init-global-ref/init-code-ref/
                                  init-bytes), srcloc)
core-vreg(id, type, kind(param|local|temp|asm), name, key)
core-slot(id, type, kind(param|local|aggregate|sret|spill), name, key)
core-block(label, instrs, term, srcloc)
core-instr(op, origin, operands)
core-term(op, origin, operands)
operand = vreg | slot | global | code | imm | preg(final only)
```

以上字段名及括号记法是设计记法：实现中 record / operand / instruction 均为
struct/variant/vector，不使用 tagged list 表示指令、操作数或分析结果。

- Core 类型已是投影后最小类型（§3.1）；struct core-type 自带 size/align
  与布局引用，backend 不依赖语言层类型系统；
- op 集合（按 profile 声明 schema）：`const mov binop cmp norm lea load store
  copy-bytes zero-bytes global-get global-set brz brnz jump call call-ptr
  tailcall tailcall-ptr ret asm`（scheme profile 后续扩展自有 op）；
- terminator：`jump brz brnz ret tailcall tailcall-ptr trap(可选)`；
- 每个 block 恰好一个 terminator；无独立 label 指令；无 spill/reload 伪指令；
- verify 检查：operand 角色、id 唯一/类型一致、每 vreg 至少一个 def、
  `live-in(entry)=∅`、block label 唯一、call 目标合法、asm 字段完整。

**op-schema 单一来源**：每条指令 operand 角色
（`dst/dst-mem/value/mem-value/addr/const/label/code/global`）与
reads/writes/barrier/purity 由 schema 表描述；liveness/verify/materialize/
emit 共用，不各写一份 case。

**后端 pass（目标架构）**：

```text
verify -> dce -> cfg -> liveness -> weights -> interference
  -> allocate -> slot-coloring/caller-save -> materialize -> frame
  -> emit (per-module/data/metadata) -> relax -> link/image
```

- **dense ID/bitset**：vreg id 0..n-1、block id 布局顺序 dense、扁平 pos；
  bitset 内部为 struct/vector（`bits`/`words` 字段），`(bits n (w ...))` 仅是 dump 打印视图；
- **cfg**：label/succs/preds/rpo/depth/positions；succ/pred 升序；
- **liveness**：每 block 求 use/def（upward-exposed），逆 RPO 不动点；
  `live-info` 只存块级 `live-in/out`、`call-live`（barrier live-after−defs
  并集）、`barrier-sites`（call/tailcall/asm 逐位置）、`dead-pure`、`nvregs`；
  逐位置 live-before/after 由反向 fold 派生；
- **call/tailcall/asm barrier**：本 ABI 无 callee-saved scratch；
  call/tailcall clobber 全部可分配寄存器。参考设计中的
  `call-live(v) ⇒ forced-spill(v)` 已被本项目当前实现修订为：
  跨 call live vreg 正常参与寄存器着色；`assign` 在 call 点分配跨调用复用的
  caller-save 槽，`emit` 在调用前后 save/reload；永久 slot-home 的 call-live
  值直接使用其 home 槽并进入 call-live map；
- **interference**：边仅 `defs × (live-after ∪ defs)`；同一指令 defs 互相
  干涉；asm 额外 all-asm-vregs clique（fixed 与 asm 后 live 值干涉）；
  固定着色/fixed-map、clobber、uses/defs 由 analyzer 统一提供；
- **allocate**：Chaitin simplify/select（乐观）+ fixed precolor + spill cost +
  move hint + 确定 tie-break；无可选颜色则节点离图成为 spilled；
  fixed/unspillable 无颜色报诊断；
- **slot coloring**：为 spilled vreg 分配 raw home 槽，按干涉图复用槽；
  参数槽 `0..nparams-1` 保留；call-save 区域位于 spill 区之后并按调用点复用；
  remat/spill-plan 作为后续目标待 join；
- **materialize**：当前单 LIR 实现直接由 `assign` 把 vreg 重写为
  preg/slot/imm/global，最终 IR 无 vreg；scratch 展开在 emit 模板中完成；
  未来完整目标架构可将 op-schema/materialize 纯重写独立成 pass；
- **frame**：materialize 后一次定稿：header、参数槽（含 hidden sret）、
  其余 slot 按自然对齐顺序排布；frame-layout/code-abi 从此派生；
- **emit**：ABI 只在 emit 展开：call/tailcall（栈检查/建帧/参数复制/
  sret/overflow stub）、返回序列、underflow、全局/rodata/data；
- **inline asm**：见 §6；final IR 中 asm 只留 effects/raw instrs；
- **relax**：asm 后显式单调松弛（`j -> auipc+jalr`、
  `branch -> branch-jal -> auipc+branch-jalr`），section-aware 布局，
  外部编码器做最终 layout/check/encode；
- **profile**：rt/scheme 后端的差异通过 `backend-profile`（roles/ops/
  abi/frame/emit/metadata/artifact）表达；共享 engine 不按语言名分支；
  当前项目 `mir.rkt`/`liveness.rkt` 槽级基线向后兼容，后续按里程碑切换到
  共享 Core IR/RA 架构。

### 12.5 元数据扩展

- `code-desc`/`frame-layout`/`code-map`: 当前项目 ABI 结构继续使用；
  rt 侧元数据用于调用/栈/boundary/调试，不是 GC 扫描依据；
- call-descriptor（lambda-ptr）：`{entry-rel-offset, frame-size, param offsets}`；
- `boundary-manifest`：§9.2；L2 只由 scheme compiler/link 校验；
- ABI/布局常量（tag/对象/帧/段/类型描述符/world-context/init-desc/
  boundary-state/runtime-state）统一进单一来源表并 golden 测试。

---

## 13. 标准库、syntax 与代码组织

建议目录（按需创建，不要求一次全部存在）：

```text
compiler/abi/                       ABI/layout 单一来源 + 生成 .rt 宏
compiler/reader/ + frontend/        rt/scheme reader、module normalize
compiler/macro/                     宏/phase/协议展开/模块图
compiler/lang/rt/
  types.rkt                        前端类型/布局/投影查询
  declare.rkt                      form/声明/struct/layout/模块环境
  parse.rkt                        raw AST（局部 key 已解析）
  check.rkt                        typed AST（类型收口/字面量/place/asm）
  optimize.rkt                     纯常量/let/常函数折叠
  storage.rkt                      storage-plan（vreg/slot/param/sret）
  lower.rkt                        四上下文 lowering -> Core IR
  asm-analysis.rkt                 inline asm reads/writes/effects 校验
  reader/ + literal.rkt            rt reader/literal 求值/默认模块
compiler/backend/rv64/ + core/     共享 Core IR、backend engine、profiles
  ir/schema/verify/cfg/liveness/weights/interference/allocate/
  slot-coloring/caller-save/materialize/frame/emit/relax/meta/image
compiler/link/                      L1 world-artifact、L2 boundary manifest 校验、
                                    L3 image-plan/linker
lang-lib/
  rt-default-syntax.rt              编译期宏（cond/unless 等）
  rt/ runtime 模块                  raw mem/object/trap/arena/boot/world-init（rt 写）
tests/                              lang 前端/类型/模块/布局；backend/AI/元数据；
                                    QEMU 垂直片；syntax 负例
```

- 核心 forms/primitives 实现在编译器；语法糖/编译期常量为宏模块；
- runtime helper 用 rt 写并由同一编译流水线编译；只有必须的 boot/trap/
  overflow/underflow adapter 用 backend asm；
- `rt/**` 不依赖 `scheme/**`；共享 core/backend 不出现 scheme 专用语义分支；
- 测试分层：`tests/lang`（无 QEMU 前端/类型/模块/布局）、`tests/backend`
  （分析/元数据/QEMU）、`tests/syntax`（reader/语法/负例）、后续
  boundary/GC/QEMU 组。

---

## 14. 实现里程碑与验收

### RW-0：当前基线（已完成，代码见仓库）

- rt scalar `s64/b64/bool/void/never`、顺序 let/if/begin/return/prim；
- 模块作用域唯一 id、require/provide value 投影、provider-first init；
- typed MIR ops（s64/b64 signed/unsigned codegen）、严格类型/无隐式转换；
- 分段栈 overflow/underflow、data/bss/module init、QEMU 测试；
- 当前简化槽分配/代码生成基线（非最终 Core IR/RA 架构）。

### RW-1：前端模型与类型完整化

- raw/typed AST 分离（消除 mutable type 标注），typed AST 不可变收口；
- 全部标量/窄整数/char/string/bytes/val/聚合类型；
- reader 64-bit 整数范围、`#%utf8` 字符名、string/bytes/vector literal；
- 上下文 literal ivar/默认 s64/范围检查；严格类型规则、place 规则；
- 显式 cast primitive、编译期查询/布局查询；
- optimize：纯常量折叠、let 常量传播、常函数调用折叠、常量 if 裁剪；
- 模块 ID/label chain、命名空间分离、replace、type namespace/struct 导出；
- 验收：前端单测（正/负例）、类型/布局 golden、多模块/协议投影测试。

### RW-2：存储计划、Core IR 与聚合/内存

- storage-plan pass（vreg/slot/param/sret/address-taken 分类）；
- 四上下文 continuation lowering（block/let/define-var/when/while/if/
  return/set!/place/read/addr-of/make/zero/array-of/vector-literal）；
- 共享 Core IR 记录/operand/op-schema/verify；
- struct/layout-struct/array/vector 布局与值复制、hidden sret、聚合参数/
  返回/全局初始化；
- 显式内存 load/store/pointer primitives、地址取用/逃逸槽规则；
- 验收：Core IR golden/verify、聚合/sret/内存/布局 QEMU 回归。

### RW-3：共享后端引擎与寄存器分配

- 采用参考设计核心：dense id/bitset cfg/liveness（块级 live-info、
  call-live、barrier-sites）、interference、Chaitin simplify/select
  （fixed/move hint/spill cost）、caller-save + slot coloring；remat/
  spill-plan/materialize 拆分作为后续目标，不改变无 callee-saved 的 ABI；
- rt profile 与 scheme profile 分离，共享 engine 不按语言名分支；
- 验收：每个 pass 确定性 golden/性质测试、spill/物化/frame/emit QEMU。

### RW-4：lambda-ptr、inline asm、runtime helper/arena

- call-descriptor/lambda-ptr/call-ptr/tailcall-ptr（静态签名、动态 frame-size、
  sret、溢出新段）；
- inline asm 全链路（bind/temp/fixed/effects/asm-analysis/clique/materialize/
  raw emit）+ QEMU UART/asm 测试；
- rt arena/seg-arena 分配、mem* / trap / boot/world-init helper（rt 实现）；
- 验收：间接调用/尾调用/asm/helper/arena/golden/QEMU。

### RW-5：L1/L2/L3 world/link/boundary

- world-artifact（sections/exports/imports/code-abi）、L1 校验/序列化；
- L2 boundary manifest、`bind-rt-entry` 生成/校验、scheme wrapper 消费；
- L3 world-context/init-desc/boundary-state/boot/`__init`/image-plan/linker；
- scheme→rt 标量/val/addr 转换、per-call boundary-state/ctx、leaf/may-gc?；
- 验收：双 world 镜像 QEMU、manifest 正负例、GC 搬栈/边界根保存测试。

### RW-6：与 scheme 精确 GC/M3/M5 集成

- scheme safepoint live-map 完整化、semispace GC、segment arena 回收/冻结、
  continuation/multi-shot 与 rt boundary 协同；
- 验收：GC 不丢根、段回收、continuation + scheme↔rt 边界 QEMU。

### RW-7：库/优化/文档/覆盖

- runtime 库（objects/numbers/hash/string/bytes/arena）用 rt 实现并自举部分；
- 更激进优化（在保持 trap/asm/memory 语义下）、诊断增强、golden 全覆盖。

---

## 15. 当前实现与完整设计差距速查

| 设计项 | 当前状态 | 目标/备注 |
|---|---|---|
| 标量/复合类型 + typed 运算 | 前端完成（全整数宽度/char/addr/val/string/bytes + ptr/array/vector/lambda-ptr/struct 类型、ivar/范围、literal 归一化、窄整数回绕） | 显式 cast/编译期查询、string/bytes/vector 后端物化、内存/聚合待 RW-1/RW-2 |
| 严格类型/无隐式转换/上下文 literal | 已实现基础 | 补 literal ivar/范围/全类型/负例 |
| 模块 scoped id/require/provide value 投影 | 已实现基础 | 迁移 hname/稳定 ID/label chain/type namespace/replace |
| 层间数据表示 | 已约定：struct/variant/vector；decl/signature/scheme raw items 已结构化 | 继续清理 tagged list；模块路径/身份迁 `path-value`/稳定 ID/label chain |
| 全局 data/bss/顺序 init | 已实现 | 聚合/重定位/label chain 待 RW-2 |
| 分段栈 overflow/underflow/tailcall | 已实现标量基线 | 聚合帧/参数/sret/tailcall-ptr 待扩展 |
| raw/typed AST 分离 | 已完成（`raw-ast.rkt`/`ast.rkt`/`check.rkt`，immutable typed AST） | 继续补全类型/place/literal |
| storage-plan/四上下文 lower/LIR | 部分完成（rt 标量 LIR + 基本块/param/terminator；聚合/place 后续） | RW-2 |
| struct/layout-struct/array/vector、place/load/store | 未实现 | RW-2 |
| lambda-ptr/call-ptr/call-descriptor | 未实现（scheme 后端已移除） | RW-4 |
| inline asm | 分析/分配基线已接入（bind/effects/fixed/clique）；raw emit 需寄存器 home | RW-4 |
| runtime helpers/arena | boot/halt/overflow/underflow 已落 | mem*/trap/arena/world-init 待 RW-4 |
| L1 world artifact/L2 manifest/L3 image plan | 未实现 | RW-5 |
| rt LIR/统一 analyzer/liveness/图着色分配/assign/emit | rt 基线已完成（`backend/rt/`）；旧 slot MIR/scheme 后端已清理 | 聚合/asm spilled materialization/更多优化后续 |
| scheme↔rt boundary / GC/M3/M5 | 未实现 | RW-5/RW-6 |
| 测试覆盖 | 13 个测试全过；前端/后端/QEMU/优化/asm 分析基线 | 按里程碑补 golden/负例/boundary/GC |

> 实现顺序：RW-1 → RW-2 → RW-3 是公共基础；layout/storage-plan/Core IR
> 稳定后再做 lambda-ptr/asm/boundary，避免在简化 MIR/槽模型上堆功能后返工。
> 每个里程碑同步更新 `compiler/abi/layout.rkt` 单一来源、`design/*.md` 与回归测试。
