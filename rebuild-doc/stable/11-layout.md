# 11 · layout：映像布局模块

> **已确定。** 本文定义“用一个 `module` 描述整个映像的段与地址布局”的语言与编译层。
> 它是 GCC linker script 的本项目版本：**声明式、全局、编译期求值、无运行期表示**。
> 前端见 `01`，宿主契约见 `09`，多实例 VA 约定见 `10`；未定项见 `T3`。

---

## 1. 定位

`layout` 是一个**编译期模块**，不是运行期模块：

| 项 | 内容 |
|---|---|
| 表面 | `(module <path> layout <decl> ...)` |
| 输入 | 展开后的 layout 声明 + 各运行期 module 的 `text`/`rodata`/`data`/`bss` 大小 + `layout-binding` |
| 输出 | `layout`：region / section / symbol 的绝对地址；`layout-ref` 标记被替换为整数字面量 |
| 运行期产物 | **无**。不生成 code、不分配全局槽、不进入 `core-expr` / BIR |
| 生命周期 | 宏展开之后、任何需要具体地址的消费者之前；link 完成后 layout module 从程序中移除 |

**为什么必须是单独的层，而不是宏**：布局是全局的、跨 module 的、顺序敏感的，并且需要看到最终 section 大小。宏只能看语法，不能看到全局布局。  
**为什么不是运行期 module**：它没有运行期值，也没有初始化顺序；它的全部结果都是编译期常量。  
**为什么放在宏展开后**：layout 的声明可以由普通宏生成；展开器先完成卫生宏，再由 layout 层消费展开后的声明。这样 layout 自己也可以用宏，而 layout 层不需要理解 scope。

### 1.1 与多实例模型的关系

layout 描述的是**每个实例共享的 VA 模板**：

| 区域 | 物理页 | VA |
|---|---|---|
| `text` / `rodata` | 所有实例共享只读页 | 全实例相同 |
| `data` / `bss` | 每实例私有 | 全实例相同 |
| `symbol (at ...)`（MMIO 等） | 由内核映射策略决定 | 编译期固定 |

因此“同一个 data 地址在 A 实例和 B 实例指向不同物理内存”是合法的；这正是 **N1** 的“一实例一地址空间”与 **R2** 的“无重定位”能同时成立的原因。layout 不分配物理页，只给 VA 布局。

---

## 2. 表面语法

```scheme
(module demo layout
  ;; 这里可以写宏；宏展开结果必须是 region/place/symbol 声明

  (region text   (base #x40000000) (size #x100000) (align 4096) (flags r x))
  (region rodata (after text)      (size #x100000) (align 4096) (flags r))
  (region data   (after rodata)    (size #x100000) (align 4096) (flags r w))
  (region bss    (after data)      (size #x100000) (align 4096) (flags r w))

  (place app text text)
  (place app data data)
  (place app bss  bss)
  (place lib data data)
  (place lib bss  bss)

  (symbol kernel-entry (at #x40000000) (size #x1000) (align 16) (kind code) (flags r x))
  (symbol uart         (at #x10000000) (size #x1000) (kind mmio) (flags r w))
  (symbol frame-buffer (region bss) (size #x400000) (align 4096) (kind bss))

  (entry (boot start)))
```

### 2.1 识别与数量

- 一个程序**恰好一个** layout module；缺失或多个 ⇒ 编译错误。不存在隐式默认布局。
- layout module 的 `path` 只用于诊断和命名空间展示，不进入全局槽、不产生符号；布局符号是独立的链接符号表。
- 运行期 module 的 `path` 必须唯一；`layout-bind` 用完整 `module-symbol` 区分同名定义（`12 §3`），path 重复即编译错误。
- 默认 placement 的 module 顺序 = 源码中 module 形式的顺序，**忽略** layout module 的位置；展开/初始化顺序见 `12 §2.1`/§8。

### 2.2 展开规则

`layout` 是编译期 module profile（与 `rt` / `scheme` / `asm` 并列）：

- 复用同一个展开器、同一套 scope/卫生宏/phase 机制。
- 允许 `#%define-syntaxes`、`begin-for-syntax`、`begin`（在同层拼接声明）。
- **禁止**运行期定义（`#%define-values`）、`lambda`、`set!` 等；layout 不产生运行期值。
- **禁止** `provide`/`require`；layout 不是运行期 module，不参与依赖图（`12 §2`）。
- `region` / `place` / `symbol` / `entry` 是 `layout` profile 专属的 core form；它们**不进入** `scheme` 的 13 个 core form（**S9** 不变）。
- 这些 core form 的参数是**不透明数据**：展开器只展开声明头，不递归展开参数（类似 `quote`）。因此 `(base (+ #x1000 16))` 是链接脚本表达式，不是 Scheme 调用。
- 宏可以生成整条声明；宏不能出现在参数内部。需要计算参数时，让宏生成整条 `region`/`place`/`symbol`/`entry`。

---

## 3. 声明语义

### 3.1 `region`

```scheme
(region <name> <option> ...)
```

| option | 含义 |
|---|---|
| `(base <mexpr>)` | 绝对起始地址；与 `after` 互斥 |
| `(after <region>)` | 紧接在已声明 region 之后；该 region 必须有显式 `size` |
| `(align <mexpr>)` | 2 的幂，默认 `1`；region 基址必须按它对齐 |
| `(size <mexpr>)` | 保留容量；region 结束 = `base + size` |
| `(flags <flag> ...)` | `r` / `w` / `x`；用于页表元数据与合法性检查 |

规则：

- 每个 region 必须有 `base` 或 `after`；`after` 只能引用**更早声明且带显式 `size`** 的 region，禁止前向引用。`base` 表达式只能引用更早声明的 region（`addr`/`end`/`size`/`align`）与整数运算，不能引用 `symbol`/`place`。
- region 名全局唯一；地址范围互不重叠（显式 alias 不在 v1 范围）。
- 有 `size` 的 region 是**保留区**：`end = base + size`，内容不得超过；未使用的尾部是填充/保留空间。
- 无 `size` 的 region 是**开放区**：所有 placement 处理完后 `end = cursor`，`size = end - base`。
- 默认对齐：`text`/`rodata`/`data`/`bss` 的默认 align 由目标平台给；显式声明覆盖。
- flags 检查：`text` 必须含 `x`，`rodata` 不得含 `w`，`data`/`bss` 应含 `w`。矛盾 ⇒ 编译错误。

### 3.2 `place`

```scheme
(place <module-path> <section-kind> <region-name> <option> ...)
```

`<section-kind>` ∈ `text | rodata | data | bss`。option：

| option | 含义 |
|---|---|
| `(align <mexpr>)` | 该 section 的起始对齐；与 section 自然对齐取最大值 |
| `(at <mexpr>)` | 固定绝对起始地址；不推进 region cursor |
| `(size <mexpr>)` | 保留容量；实际 section 大小不得超过它，后续 placement 按容量推进 |

规则：

- `(module-path, section-kind)` 至多一个显式 `place`；重复 ⇒ 错误。
- 没有显式 `place` 的 section 进入同名默认 region（`text`/`rodata`/`data`/`bss`），按运行期 module 的源码顺序排列；默认放置发生在**所有显式 `place`/`symbol` 之后**，使用该 region 当时的 cursor。若默认 region 不存在，该 section 报错。
- 有 `(size n)` 时，地址在 link 前即可确定：`start = align-up(cursor, align)`，`cursor = start + n`；实际大小 ≤ n 在 link 时检查。
- 无 `(size n)` 时，`size` 来自 size provider（§4），地址在大小已知后才能最终确定。
- `(at ...)` 是固定放置：不推进 cursor，但仍检查落在 region 内、对齐、不与其它范围重叠。

### 3.3 `symbol`

```scheme
(symbol <name> <location> <option> ...)
```

三种 location：

| 形式 | 含义 |
|---|---|
| `(at <mexpr>)` | 绝对地址；不推进任何 cursor |
| `(region <r>) (offset <mexpr>)` | `addr = base(r) + offset`；固定，不推进 cursor |
| `(region <r>) (size <mexpr>)` | 在 region 中分配 `size` 字节，推进 cursor |

option：

| option | 含义 |
|---|---|
| `(size <mexpr>)` | 符号范围大小；`(at ...)` / `(offset ...)` 形式默认 `0` |
| `(align <mexpr>)` | 分配对齐；默认 `1` |
| `(kind ...)` | 符号类别：`code` / `data` / `bss` / `mmio`；用于 `layout-bind` 的兼容性检查，省略时按位置推断 |
| `(flags <flag> ...)` | 符号所在页的权限元数据 |

规则：

- 符号名全局唯一，且不能与自动符号（§3.5）重名。
- `(region r) (size n)` 在 region 的 cursor 处分配：`addr = align-up(cursor, align)`，`end = addr + n`，`cursor = end`。
- `(at ...)` / `(offset ...)` 是固定符号，不推进 cursor；其范围仍参与重叠检查。
- 符号不能跨 region；不能越出带 `size` 的 region。
- `kind` 省略时：`(at ...)` 默认为 `mmio`，`(region ...)` 默认为 `data`。被 `layout-bind` 作为目标的符号应显式写 `kind`；若不写，按默认推断并在 link 时检查。

### 3.3.1 `entry`

```scheme
(entry <label-chain>)
```

- 每个 layout module 至多一个 `entry`。
- `entry` 是镜像入口 label chain，必须是已定义的 code label（例如 asm module 的 `(rt.boot start)`）。
- 缺失 `entry` 时不能生成完整镜像；入口地址由 layout link 解析。
- `entry` 不推进 cursor，不产生 section；它只记录入口地址。

### 3.4 链接脚本表达式（`mexpr`）

参数里的表达式是**极小的纯整数语言**，不是 Scheme：

```
mexpr ::= integer
        | symbol                     ; 已定义布局符号的地址
        | (addr <symbol>)
        | (end <symbol>)
        | (size <symbol>)
        | (align <symbol>)
        | (+ <mexpr> <mexpr>)
        | (- <mexpr> <mexpr>)
        | (* <mexpr> <mexpr>)
        | (div <mexpr> <mexpr>)
        | (mod <mexpr> <mexpr>)
        | (align-up <mexpr> <mexpr>)
        | (align-down <mexpr> <mexpr>)
        | (min <mexpr> ...)
        | (max <mexpr> ...)
```

- 只有整数；求值用宿主任意精度，最后检查是否落在 `u64` 地址空间内。
- 符号引用必须是**已经定义**的 region/place/symbol；禁止前向引用。`region` 的 `base`/`after` 只允许引用更早的 region；`place`/`symbol` 的表达式可以引用更早的 region/place/symbol。
- `(size ...)` / `(align ...)` 在 option 位置和表达式位置含义不同：前者是声明选项，后者是查询已定义符号。
- 需要更复杂的计算（条件、循环、表）时，用展开期宏生成声明；不要扩大 `mexpr`。

### 3.5 自动符号

布局完成后，以下符号自动存在：

| 对象 | 地址 | 结束 | 大小 | 对齐 |
|---|---|---|---|---|
| region `r` | `r` | `r-end` | `r-size` | `r-align` |
| placement `m` / `s` | `m/s` | `m/s-end` | `m/s-size` | `m/s-align` |
| 显式 `symbol x` | `x` | `x-end` | `x-size` | `x-align` |

- 自动符号与显式符号共享一个命名空间；重名 ⇒ 错误。
- 带 `(size n)` 的 region/placement 的 `*-size` 返回**保留容量** `n`，不是实际内容大小；实际内容大小由 size provider 给出并只用于容量检查。
- `m/s` 中的 `/` 是字面分隔符；`m` 是 module path 的文本，`s` 是 section kind。
- 对固定符号（`at`/`offset`）没有 `size` 时，`x-size = 0`，`x-end = x`。

### 3.6 静态地址变量

运行期 module 通过**编译期常量标记**读取布局符号：

```scheme
(module app scheme
  (define uart-base (layout-addr uart))
  (define frame-buffer-size (layout-size frame-buffer))
  ...)

(module drv rt
  (define-var (addr uart) (layout-addr uart))
  (define-var (b64 n) (layout-size frame-buffer))
  ...)
```

| 宏 | 结果 |
|---|---|
| `(layout-addr name)` | 地址（scheme: fixnum；rt: 整数常量，可直接用于 `addr`/`b64` 语境） |
| `(layout-end name)` | 结束地址 |
| `(layout-size name)` | 大小 |
| `(layout-align name)` | 对齐 |

实现方式（保持 **S9**）：

- `layout-addr` / `layout-end` / `layout-size` / `layout-align` 是 prelude/库宏，不是新的 `scheme` core form。
- 它们展开为 `#%datum`，其 datum 是一个带 `layout-ref` 标记的向量，例如 `#(layout-ref uart addr)`。
- layout 层在展开后扫描运行期 module 的 syntax，把表达式位置的标记替换为 `#%datum . <integer>`；不进入 `quote` / `quote-syntax`。
- link 后不得残留任何 layout-ref 标记；否则编译错误。
- 布局符号不是 Scheme 绑定：不参与 `resolve`、不受卫生宏捕获；它们只按符号文本在链接符号表中查找。因此 `layout-ref` 不会改变 **S3**。

**rt 的类型**：`layout-addr` 产生整数常量；`addr` 与 `b64` 的检查 core 相同，所以裸地址常量需要显式 `(deref raw S)` 才能访问聚合。`layout-size`/`layout-align` 是普通整数常量，由 `rt` 的类型上下文统一。

`layout-addr` 等只在 phase 0 使用；phase 1 代码不读取布局。需要把布局值用于宏生成时，让宏生成声明，不要在展开期求值。

### 3.7 `layout-bind` 的链接语义

`layout-bind` 的模块语义（只接受当前 module 自己定义的 value/procedure、用 module symbol 标识）见 `12 §6`。本文只定义它在 layout 侧的效果：

```scheme
(layout-bind <id> <layout-symbol>)
;; 模块展开后记录为：
(layout-binding <module-symbol> <layout-symbol>)
```

- `<module-symbol>` 是 `12 §3.3` 的 struct `(labels space kind type)`；`labels` 是 binding label chain。
- `module-symbol.kind = 'procedure` ⇒ 钉 code 入口，布局符号必须是 `kind code`，flags 含 `x`。
- `module-symbol.kind = 'variable` ⇒ 钉存储地址，布局符号必须是 `kind data`/`bss`/`mmio`，可写目标含 `w`。
- `mmio` 只允许无 init、无 `val` 的 `rt` raw 变量；`scheme` 值不能钉到 `mmio`。
- 一个 `module-symbol` 至多一个 `layout-binding`；一个布局符号至多接受一个 `module-symbol`。
- 被钉住的定义不计入 module 的普通 section：procedure 的 code 块不计入 `text`，value 的存储不计入 `data`/`bss`；procedure 的 closure/global 槽仍按普通规则生成，value 的 `global-desc` 指向布局地址。
- `size`/`align` 来自 `module-symbol.type`；布局符号的显式 `size` 是容量，未写 `size` 时在 link 取定义大小。
- link 输出中的 `bind` 项使用完整 `module-symbol`，不只用文本名；这是区分不同 module 同名符号的唯一方式。

---

## 4. 布局算法

layout 层分两个子阶段，但对外是一个逻辑层：

```
elaborate : layout module syntax -> layout-plan
link      : layout-plan × section sizes -> layout
resolve   : runtime module syntax × layout -> 替换标记后的 syntax
```

### 4.1 elaborate（宏展开之后立即执行）

1. 校验声明形状、名字唯一性、option 合法性、flags 合法性。
2. 按声明顺序计算所有**与 section 内容无关**的 region 基址：
   - `(base e)` 求值；
   - `(after r)` 使用 `r` 的显式 `size`，`base = align-up(end(r), align)`；
   - 检查对齐、`u64` 范围、region 不重叠。
3. 按声明顺序处理 `place` / `symbol`：
   - 有显式 `size` 的 placement 立即分配；固定符号立即求值；
   - 无 `size` 的 placement 先记录为 pending，等待 size provider。
4. 所有显式声明处理完后，按运行期 module 源码顺序放置未显式 `place` 的 section；默认放置使用各 region 当时的 cursor。
5. 产生 `layout-plan`；其中已确定的符号可以立即解析，未确定的保留为 `layout-ref`。

这一步是“尽量放在宏展开后”的落点：它只依赖展开后的声明，不依赖 parse。

### 4.2 link（所有需要的 section 大小可知后）

1. 接收 module 系统（`12 §6`）产生的 `layout-binding` 列表：检查布局符号必须是显式 `symbol`、一对一唯一；把被钉住的 code/storage 从 module 的普通 section 大小中排除。
2. 向 size provider 查询每个未被钉住的 `(module, section)` 的 `(size, align)`；显式 `(size n)` 作为容量，检查实际大小 ≤ n。
3. 按声明顺序消费 pending placement：`start = align-up(cursor, max(region-align, place-align, section-align))`，`cursor = start + size`。
4. 处理开放 region：`end = cursor`，`size = end - base`。
5. 生成自动符号；求值所有剩余 `mexpr`；解析所有 `layout-ref` 标记。
6. 把每个 `bind` 的目标定义放到布局符号地址：检查 kind/flags/size/align；`size` 未写的布局符号取定义大小。
7. 检查：region 不溢出、section/symbol 不重叠、地址范围、flags 与 section kind 一致、所有引用已解析。
8. 输出 `layout`（纯数据，§4.4）；layout module 从程序中移除，`layout-binding` 已并入 `layout`。

**执行时机**：link 必须早于任何需要具体地址的消费者。当前管道中：

- `data` / `bss` 的大小在 parse/typecheck 后可知；
- `text` / `rodata` 的大小在 code/常量池布局后可知；
- `scheme` 的 static 展开需要数值，因此 link 在 static 之前；
- `rt` 的 typecheck 只需要类型，不要求数值，可以在 link 之前；若某个 `layout-ref` 出现在 parse/typecheck 必须立即求值的位置（例如数组长度），则该符号必须已在 elaborate 阶段确定，否则报错。
- 编码必须在 link **之后**：`la-pcrel` 与数据项 `(value 8 expr)` 都要等 `bind-labels` 给出地址（**E8**）。

### 4.3 size provider

`size provider` 是编译器提供给 layout 层的只读接口：

```
section-size(module-path, kind) -> (values size align)
```

- `text`：code 块总大小（**指令选择之后、`encode` 之前**可知）；
- `rodata`：常量池、code/layout/type 描述符总大小；
- `data`：有初值的全局槽、运行时状态；
- `bss`：零初始化全局槽、静态缓冲。

具体字节数由 `05`/`08` 决定，layout 不重复类型规则。若某 section 不存在，返回 `0`。`layout-bind` 钉住的函数/变量不计入 `text`/`data`/`bss`；它们的大小由定义本身给出，并在 link 时与布局符号比较。

### 4.4 纯数据表示

`layout` 的**规范形式是纯数据**：只含 symbol、integer、boolean、list，不含 syntax、closure、AST、编译期对象，也不含 `label-index`/hash。内部实现可以用 Racket struct 过渡，但跨阶段传递、测试、`map` 文件与后续分支松弛都使用下面的 datum。后续消费者不读 layout 的原始 syntax，只读 `layout-datum`。原始 `region`/`place`/`symbol` 声明是输入，不是跨阶段契约。`type`/`module-symbol` 必须先用 `type->datum` / `module-symbol->datum` 序列化，不能把 struct 直接放进 `layout`。

```scheme
layout-datum :=
  (layout
    (version 2)
    (path    <path>)
    (entry   <label-chain>)          ; 0 或 1 条
    (region  <name> <base> <end> <size> <align> <flags>)
    (section <module-path> <kind> <region> <base> <end> <size> <align>)
    (symbol  <name> <addr> <end> <size> <align> <kind> <flags>)
    (bind    <module-symbol-datum> <layout-symbol> <addr> <size> <align>)
    ...)
```

- `<module-symbol-datum>` 是 `12 §3.2/§3.3` 的 `module-symbol->datum`：`(module-symbol <labels> <space> <kind> <type-datum>)`，内嵌 `type-datum`（含 kind/size/align/gc/字段/签名）。
- `<flags>` 是符号列表，如 `(r w)`；`<kind>` 是 `code` / `data` / `bss` / `mmio`。
- 所有地址/大小/对齐都是整数；`path`、`module-path`、`layout-symbol` 都是符号；`module-symbol-datum` / `type-datum` 是纯数据列表/点对。
- 顺序固定且确定：
  - `path`：layout module 的 path；
  - `entry`：镜像入口（若有）；
  - `region`：声明顺序；
  - `section`：显式 `place` 声明顺序，然后是默认 placement（module 源码顺序 × `text`/`rodata`/`data`/`bss` 固定顺序）；
  - `symbol`：region 自动符号、placement 自动符号、显式 `symbol`、`layout-bind` 推断符号；各自按创建顺序；
  - `bind`：module 拓扑序，再按 `layout-bind` 源码顺序。
- `layout->datum` / `datum->layout` 必须往返一致；`layout=?` 比较纯数据。
- 可写出 s-expression 调试 listing；该 listing 不是运行期对象，也不参与链接。

例子：

```scheme
(layout
  (version 2)
  (path demo)
  (entry (boot start))
  (region  text   #x40000000 #x40100000 #x100000 4096 (r x))
  (region  data   #x40200000 #x40300000 #x100000 4096 (r w))
  (section app data data #x40200000 #x40200080 #x80 16)
  (symbol  kernel-entry #x40000000 #x40001000 #x1000 16 code (r x))
  (symbol  uart #x10000000 #x10001000 #x1000 1 mmio (r w))
  (bind    (module-symbol (app start) value procedure
                          (type () procedure #f #f #f
                                (procedure () void)))
           kernel-entry #x40000000 #x1000 16)
  (bind    (module-symbol (drv uart-regs) value variable
                          (type (builtin addr) scalar 8 8 raw (addr)))
           uart #x10000000 #x1000 1))
```

`elaborate` 的内部 `layout-plan` 可以用 struct 表示（`region-spec` / `place-spec` / `symbol-spec`），但它不是跨阶段契约；link 的输出必须是上面的纯数据。

### 4.5 与长跳转/分支松弛的接口（待后续细化）

layout 不决定指令序列，但必须给后续的 branch relaxation 提供完整、纯数据的信息：

- 每个 `code` 符号（由 `layout-bind` 钉住或 layout 显式声明）的入口、大小、对齐、所属 section；
- codegen 的 code 块表（entry/size/section）与 `layout` 合并后，可算任意两个 code block 的距离；
- 每个 section 的起止与所属 region；
- 任意两个 `code` 符号/section 的距离可由 `(addr, size)` 直接算出。

约束：

- link 必须**可重入**：如果长跳转展开改变了 code 大小，重新运行 link；直到地址稳定。
- `(place ... (size n))` / `(symbol ... (size n))` 是固定上界，可用于保证迭代收敛或预留长跳转空间。
- 后续讨论只改 codegen/link 的 branch relaxation（B 型 ±4 KiB、JAL ±1 MiB、AUIPC ±2 GiB，以及长跳转序列），不改 layout 的声明语法。
- `layout-datum` 是松弛 pass 的输入；它不依赖任何编译器内部对象。

---

## 5. 管道位置

```
read-program
  -> module graph / topo        ; 12：require 依赖
  -> expand each module         ; 12：安装 imports；处理 provide / layout-bind；宏在此完成
  -> layout elaborate        ; layout module -> layout-plan
  -> parse-program              ; 运行期 module；layout-ref 标记保留为占位
  -> typecheck / size analysis  ; rt 类型检查；收集 section 大小
  -> layout link             ; layout-plan + sizes + binds -> layout
  -> static                     ; scheme：看到已解析的整数字面量
  -> 槽分类 -> lower -> BIR -> emit
```

- layout module **不经过** parse，不产生 `core-expr`。
- `layout-ref` 标记在 link 后消失；`layout-binding` 由模块系统在 link 前记录。parse 之前若需要数值，必须已在 elaborate 确定。
- `expand-program` 的输入/输出从“单 module”扩展为“module 列表”；`compile-forms` 要求：**恰好一个** layout module，至少一个运行期 module。
- 缺少 layout module 是编译错误；编译器不提供隐式默认布局。

---

## 6. 不变量

| ID | 不变量 |
|---|---|
| **L1** | 一个程序**恰好一个** layout module；所有实例共享同一 VA 模板；`data`/`bss` 的 VA 每实例相同、物理页私有；不存在 per-instance 编译期布局 |
| **L2** | layout 是编译期层：不生成运行期 code/data/对象，不进入 `core-expr`/BIR；link 后 layout module 被移除，`layout-ref` 无运行期表示 |
| **L3** | 确定性：相同展开结果 + 相同 section 大小 ⇒ 相同地址；顺序只由源码声明顺序、module 顺序、placement 顺序决定，不依赖 hash 遍历 |
| **L4** | 无重定位：所有布局符号在 link 时解析为绝对常量；不产生运行期重定位；镜像区域（`text`/`rodata`/`data`/`bss`）整体满足 **R2** 的 ±2 GiB 约束；`(at ...)` 符号可在此范围外，但只能通过绝对地址材料访问 |
| **L5** | 区域与对象不重叠：region 范围互不重叠；section/symbol 在所属 region 内且互不重叠；显式 `size` 不被超出 |
| **L6** | 对齐：所有 align 是 2 的幂；region 基址按 region align 对齐；section/symbol 按 `max(声明 align, 自然 align)` 对齐 |
| **L7** | 段归属：每个 `(module, section)` 至多一个 `place`；未显式 place 的 section 在全部显式声明之后按 module 源码顺序进入同名默认 region；`text`/`rodata` 只读共享，`data`/`bss` 每 module 独立 |
| **L8** | 符号封闭：所有 `layout-ref` 在 link 后必须解析；布局符号唯一；`mexpr` 无前向引用；未解析标记不得进入 static/lower；`rt` typecheck 只允许把标记当类型已知的占位符 |
| **L9** | 错误不可回退：越界、重叠、未知符号、size 不足、align 非法、flags 冲突都是编译错误；不得静默截断或退回默认地址 |
| **L10** | 阶段隔离：layout module 只能包含宏定义与 layout 声明；不能定义运行期值、捕获闭包、发射代码；`mexpr` 不执行 Scheme、不分配、不触碰 GC 值 |
| **L11** | 绑定唯一：`layout-bind` 把一个 `module-symbol` 至多绑定到一个布局符号，一个布局符号至多接受一个 `module-symbol`；目标必须是显式 `symbol`；kind/flags/size/align 必须匹配；绑定后的定义不再计入普通 section |
| **L12** | 纯数据：`layout` 的规范形式只含 symbol/integer/boolean/list，不含 syntax/closure/AST/编译期对象；`type`/`module-symbol` 先经 `->datum` 序列化；`layout->datum` 可确定性序列化并往返 |

---

## 7. 错误

除语法错误外，至少覆盖：

| 错误 | 时机 |
|---|---|
| 缺少 layout module / 多个 layout module / 运行期 module path 重复 / layout 内出现运行期定义 | expand / elaborate |
| `layout-bind` 目标不是当前 module 的 value/procedure、目标是宏/局部变量、目标不是显式 `symbol`、重复绑定 | 模块展开 / link |
| `layout-bind` 的 kind/flags/size/align 与目标定义不匹配 | link |
| `layout-bind` 出现在非 module 顶层，或 module 系统未生成 `layout-binding` | 模块展开 / link |
| region / symbol / placement 重名 | elaborate |
| `after` 引用未知或未定长的 region、前向引用 | elaborate |
| align 不是 2 的幂、base 未对齐 | elaborate |
| region 重叠、base/size 溢出 `u64` | elaborate |
| placement 的 region 不存在、section kind 非法 | elaborate |
| section 实际大小超过 `(size n)` 容量 | link |
| section/symbol 越出 region、范围重叠 | link |
| `layout-ref` 未知符号/字段、link 后未解析 | elaborate / link |
| `layout-ref` 在需要早期常量的位置使用但值未定 | parse / typecheck |
| flags 与 section kind 冲突（如可写 `rodata`） | elaborate / link |

所有错误带 layout 声明的 srcloc；宏生成声明时沿用宏展开的 origin 追踪。

---

## 8. 与 `T3` 的关系

本文确定了 `T3` 中：

- **多模块静态链接的布局部分**：每个 module 独立 `data`/`bss`，由 `place` 分配；`text`/`rodata` 共享只读。
- **模块内符号到布局符号的绑定**：`layout-bind` 用 `module-symbol` 区分同名符号（`12 §6`、§3.7），解决了“多个 module 同名”的地址钉住问题。
- **映像组织**：一个 VA 模板、多实例共享 code/rodata、data/bss 每实例私有同 VA。
- **跨 module 的值/函数/类型/宏解析**由 `12` 的 `provide`/`require` 与 module symbol 确定；本文只消费 `layout-binding`，不重复模块导入规则。

本文**不**确定：

- syscall 接口、启动顺序、特权核（`T3 §2`–`§4`）；
- 具体 VA 数值、页表格式、MMIO 映射策略（`T2`/`T4`）。

---

## 9. 拒绝的方向

| 方向 | 理由 |
|---|---|
| 用普通宏在展开期算布局 | 宏看不到 section 大小、跨 module 顺序与全局约束 |
| 没有 layout 时使用隐式默认布局 | 程序必须携带布局；隐式默认会让地址来源不可审计，也违反“布局是程序的一部分” |
| 把 layout 做成运行期 module | 布局是编译期常量；运行期模块会引入初始化顺序和全局槽 |
| 允许运行期重定位 | 违反 **R2**；也破坏多实例共享 code/rodata |
| 用 hash 表顺序或文件系统顺序决定放置 | 违反 **S10/L3** 的确定性 |
| 每个实例一份不同的编译期布局 | 违反 **N1/R2**；实例差异应由页表和运行时策略解决 |
| 在 `mexpr` 里放完整 Scheme | 会重新引入求值、分配、GC 与阶段问题；复杂逻辑用宏生成声明 |
| 前向引用/两遍符号解析 | v1 保持单遍、可预测；需要时用宏重排声明 |
