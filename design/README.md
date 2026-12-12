# 设计文档集

**目标**：一个 RISC-V 编译器，两个语言 profile —— `rt`（无 GC 的系统语言，用于实现 Scheme 运行时）与 `scheme`（完整语言）—— 用于内核实现；另有 `asm` 与 `layout` 两个非运行期 profile。
未确定的设计见 `todo/`；实现说明见 `notes/`。

---

## 1. 文档按成熟度分两区

| 区 | 含义 | 规则 |
|---|---|---|
| `stable/` | **已确定的设计**。实现按它进行 | 改动须同步 §5 不变量表 |
| `todo/` | **讨论中，先记录**。有些只能由实现逼出形状 | 不阻塞开工；定下后移入 `stable/`，或改写对应条款 |

两区之间是**成熟度**关系，不是领域关系：`stable/` 里有内核与地址空间的内容（`10`），`todo/` 里也有纯语言问题（`T1`）。
**"目标"通常是稳定的**（模型已定），**"实现细节"通常是待定的**（等实现来定）。

入口文档是 `stable/00-overview.md`：先建立架构主干与 profile/ABI，再按需查专文。
旧设计文档已整体归档到项目根 `history-log/`，只用于历史对比，不再作为规范。

---

## 2. 文档结构

### 稳定（`stable/`）

| 文件 | 内容 |
|---|---|
| `00-overview.md` | 入口总览：架构主干（五种表示、主流程、局部边界）、`rt` / `scheme` 定位与差异、共用 ABI 及设计原因 |
| `01-syntax.md` | 前端：reader、scope/绑定、卫生宏、13 core form、`module`、静态展开、parse |
| `02-values.md` | 值表示与 tag、槽三分类（`raw`/`ptr`/`value`）、`boxed?` 判定 |
| `03-frames.md` | 帧布局、`layout` 描述符、safepoint、段头 |
| `04-control.md` | 寄存器、建帧/返回/尾调用、溢出/下溢、延续与 prompt、trap |
| `05-objects.md` | 对象头、类型目录、GC 扫描窗口、闭包、全局与常量池、根、共享/COW |
| `06-primitives.md` | 原语分类与签名、`scheme` 侧目录、无分配区、`scheme ↔ rt` 类型映射 |
| `07-rt-lang.md` | `rt` 方言：类型、基础形式、struct/array、vasm |
| `08-pipeline.md` | `rt` 的 core-expr、类型检查、槽分类、**BIR**、lowering |
| `09-host.md` | 镜像、静态 boot 数据、`bind-rt-entry`、首帧、arena/heap、运行时状态 |
| `10-multi-runtime.md` | **多运行时模型**：一实例一地址空间、实例内单线程、GC 每实例独立、实例可终止 |
| `11-layout.md` | **映像布局模块**：`region`/`place`/`symbol`、`layout-bind`、静态地址常量、纯数据 link 层 |
| `12-modules.md` | **模块系统**：type struct、label chain、module symbol、provide/require、value/type/macro 命名空间、`layout-bind`、`bind-rt-entry`、asm profile |
| `13-backend.md` | **后端**：分工（前端自布局）、固定寄存器、帧寻址、BIR→native、代码/数据布局、与 `riscv-compiler` 的度量→link→编码顺序、当前实现选择 |
| `14-engineering.md` | **工程结构**：目录边界（表示消失的边界）、层间契约、依赖 DAG 与架构测试、测试分层、迁移顺序 |
| `15-architecture-map.md` | **架构重整**：8 个功能域（reader/expand/types/typecheck/core/liveness/regalloc/backend）的主干与局部设计图、代码落点、`scheme` 接入契约与实施顺序 |

### 待定（`todo/`）

| 文件 | 记录的内容 |
|---|---|
| `T1-language.md` | 多值/`apply`/变参、异常模型、动态绑定、`define-struct`、`let-syntax`、启动细节 |
| `T2-runtime.md` | GC 算法、分配慢路径、VA 布局、堆上限与 OOM、段生命周期、pending、延续一次性优化、优化项 |
| `T3-host.md` | syscall 接口、启动顺序、少量映像边界（布局/映像组织已移入 `11`；模块符号与 provide/require 已移入 `12`） |
| `T4-kernel.md` | 实例分解粒度、IPC 值域与阻塞语义、抢占与上下文切换、共享内存 VA 约定 |
| `T5-backend.md` | 跳转形式与松弛、镜像产物、描述符编码正式化、`gp`/`sp`/FFI、多实例共享 `text`、非阻塞优化项、向量 V |

### 其他

| 文件 | 内容 |
|---|---|
| `rejected.md` | 已否决方向（防止重开讨论） |
| `notes/` | 当前实现说明与本次重建检查；索引见 `notes/README.md` |

阅读顺序：`00`（总览）→ `01`–`07`（语言与运行时）→ `08`（管道/BIR）→ `09`–`12`（宿主、多实例、布局、模块）→ `13`–`15`（后端、工程与架构重整）；未定项查 `todo/`，否决项查 `rejected.md`，实现现状查 `notes/`。

---

## 3. 两个轴

语言层按两个正交方向组织：

```
内存轴  值 → 槽 → 帧 → 段 → 堆        （02 → 03 → 05）
控制轴  建帧 → 返回 → 跨段 → 捕获/恢复 → trap   （04）
```

两轴只在四个接缝上相接，接缝是两轴共有的**唯一契约**：

| 接缝 | 定义在 | 被谁消费 |
|---|---|---|
| 帧头 `SFP[0..2]` | `03 §1.1` | `04 §4`/`§5`（返回、遍历） |
| `layout` 描述符 | `03 §1.3` | GC 扫描、槽分类结果落地 |
| **safepoint**（活值全在槽） | `03 §2` | 控制轴所有调用点、GC 入口 |
| 段头 64 字节 | `03 §3.1` | `04 §6`（溢出/下溢/捕获） |

---

## 4. 管道与术语

阶段顺序与当前代码落点见 `00 §1`；目录边界与依赖规则见 `14`。下面是设计层的表示与术语。

```
        ┌ scheme ─ syntax → core-expr → core-expr ─┐
        │          expander  parse      static     │
        │            01       01         01        │
        │                                          ├→ 槽分类 → lower → BIR → 机器码
        └ rt ───── syntax → core-expr → typecheck ─┘   02/08    08     08     13
                   expander  parse       08
```

BIR 之后（`13`）：指令选择 → 度量（`instruction-size`）→ layout link → `bind-labels` → `encode` → 镜像。
**度量先于 link，编码晚于 link**（**E8**）。

| 阶段 | 输入 → 输出 | scope | key | 类型 | 槽类别 |
|---|---|---|---|---|---|
| reader | 文本 → syntax | 空集 | — | — | — |
| module graph | module syntax → 依赖图 / topo 序 | — | — | — | — |
| module expand | syntax + imports → module（含 exports/layout-bind） | 有 | module symbol | — | — |
| expander | syntax → syntax | 有 | — | — | — |
| layout elaborate | module syntax → layout-plan | — | 布局符号 | — | — |
| parse | syntax → core-expr | **消失** | 有（module symbol / local key） | — | — |
| layout link | layout-plan × section 大小 × layout-bindings → layout | — | 布局符号 | — | — |
| static / typecheck | core-expr → core-expr | — | 有 | `rt` 有 | — |
| 槽分类 | core-expr → core-expr（填 `layout`） | — | 有 | — | **有** |
| lower | core-expr → BIR | — | 有 | — | 有（槽偏移） |
| 指令选择 | BIR → code + data-items | — | 有（label chain） | — | 有（槽偏移） |
| 度量 / bind-labels / encode | code × data × layout-spec → 段字节 | — | 地址 | — | — |

当前实现中，`rt` 的槽/帧布局在 `lang/rt/lower` 内完成，`backend/emit` 直接把 BIR 发成
native；表中 `槽分类` / `指令选择` 是设计阶段划分，`scheme` 路径仍待落地。

`layout` 的 `elaborate` 只依赖展开后的声明，与 `parse`/lower 并行推进；`link` 要等
section 度量结果，当前由 `driver/compile-image` 在 `measure-sections` 之后调用。

两条硬边界：**scope 在 parse 后消失**，**语法在 lower 后消失**。

模块系统（`12`）在 expander 之前/周围运行：`require` 建立依赖图并安装导入，`provide` 生成导出签名；`layout-bind` 记录到 layout link。`module symbol` 是模块级 key，`label chain` 是链接器键。

`layout` 是 expander 之后的独立层（`11`）：它消费展开后的声明，不进入 parse，不产生运行期 code/data。`layout-ref` 常量在 link 后以字面量进入后续阶段。

| 词 | 含义 |
|---|---|
| `key` | 绑定的身份：局部为唯一 fixnum/gensym；模块级为 module symbol |
| module symbol | struct `(module-symbol labels space kind type)`；`labels` 是 binding label chain，`kind` 是 variable/procedure/type/macro，`type` 是 type struct（`12 §3`） |
| type | struct `(type labels kind size align gc info)`；携带 nominal label chain、布局、GC 类别与 kind-specific 信息（`12 §3.2`） |
| label chain | `(path name)` / `(path Type)` / `(builtin s64)` 等；绑定/类型身份，rename/prefix 不改它（`12 §3.1`） |
| label index | 按 label 分层的嵌套 hash/trie + `label-chain-id` hash；叶子存 bindings/type；仅查询，不参与输出顺序（`12 §3.1`） |
| 槽类别 | `raw`（不扫）/ `ptr`（无条件扫）/ `value`（按 tag 扫） |
| 帧 | 段内一段连续内存，`SFP` 指向其最低地址 |
| 段 | 堆上的 immobile 对象，装若干帧 |
| 实例 | 一个地址空间 + 一条段链 + 一个堆 + 一个 prompt 栈（`10 §1`） |
| 延续 | 冻结的段链 + `{prompt-mark, seg-chain, top-off, resume-addr}` |
| prompt | 堆记录，`{id, handler, parent, seg, sfp}` 链 |
| `val` | `rt` 侧的 tagged word 类型（受 GC 扫描） |
| 外来指针 | tag `100` 的裸地址（不追踪、不移动） |

---

## 5. 不变量总表

编号全局唯一；各文档只引用编号，不重复定义。

### 语法（`01`）

| ID | 不变量 |
|---|---|
| S1 | 语法树完整性：`car`/`cdr`/vector 每个位置都是 syntax |
| S2 | scope id 单调递增不复用；scope set 不可变 |
| S3 | 绑定只写入 `max(scopes)` 的表；表按 `phase × space × sym` 索引；`initial-env` 独立，且仅在 scope 表无候选时查询 |
| S4 | 双重 flip 律：输入 flip 上、输出 flip 回 |
| S5 | 定义的 letrec 序：绑定先于 RHS 展开 |
| S6 | core form 展开器只返回 syntax，不构造 AST |
| S7 | parse 不展开、不改 scope |
| S8 | 阶段隔离：phase 0 代码不在展开期执行，phase 1 代码不进入输出 |
| S9 | 语法糖不在编译器内：`scheme` 的表达式 core form 固定 13 个，运行期能力走 P1 原语；`provide`/`require`/`layout-bind`/`bind-rt-entry` 是模块协议形式，不属于表达式 core form |
| S10 | 确定性：相同输入 → 相同输出（含 scope id、槽类别、`layout`） |

### 内存（`02` / `03` / `05`）

| ID | 不变量 |
|---|---|
| M1 | 三分类完备：每个 `key` 恰属 `raw`/`ptr`/`value`；判定只用局部规则；不得为让槽静态化而装箱 |
| M2 | 值槽全标记：`value`/`ptr` 槽只存 tagged word；raw 机器字只出现在 raw 区 |
| M3 | `layout` 帧级静态：与指令点无关；禁止 per-safepoint 栈映射 |
| M4 | 扫描规则：ptr 区无条件扫、value 区按 tag 扫、raw 区不扫 |
| M5 | value 区初始化：除 `all-value-init` 外，prologue 填 `undefined` |
| M6 | 帧链：`SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧**段内偏移**；`0` 是唯一哨兵 |
| M7 | safepoint 处所有活值都在 home slot；寄存器不承载 GC 根 |
| M8 | `boxed?` = 被内层 lambda 捕获 ∧ 被 `set!`；不得扩大 |
| M9 | box 原地写（`box-set!` 不 COW）；改为快照语义属语义变更 |
| M10 | 帧不别名：capture-split + resume-copy；禁止原地 resume |
| M11 | capture 只冻结段并复制**当前帧**（一帧） |
| M12 | 根集合封闭：活跃段链 + 全局区 + rodata + prompt 栈 |
| M13 | 外来指针：tag `100`、8 字节对齐非 0；不追踪、不移动、不是根 |
| M14 | 段 immobile；段头 `link`/`owner` 是 GC 指针，由 GC 按段类型修正 |
| M15 | 对象头低 3 位恒为 `000` |
| M16 | 常量池在 rodata、`immutable`、永不回收；全局区参与 GC 根 |
| M17 | 堆对象按类型描述符给出的 `(ptr-off, n-ptr)` 连续窗口扫描；`segment` 是唯一特例 |
| M18 | 类型码 `1`–`31` 固定给内置类型，`32` 起按声明顺序分配给用户 `define-struct` |
| M19 | 字符串有两种形态：`utf-string`（`+8` 为 b32 字节数）与 `utf-string-zero`（NUL 结尾） |

### 控制（`04`）

| ID | 不变量 |
|---|---|
| C1 | `scheme` 与 `rt` 的帧都在分段栈上；机器栈 `sp` 为预留 |
| C2 | 固定寄存器 5 个（`s7`–`s11`）；其余全 scratch，无 callee-saved |
| C3 | 建帧者是调用者；被调不在入口调整 `sfp` |
| C4 | 返回序列 = 读 `SFP[0]` / 读 `SFP[2]` / `sfp = seg + p` / `jr`；调用者不做恢复 |
| C5 | 建帧的"检查 → 复制 → 推进 `sfp`"之间无 safepoint、无分配 |
| C6 | 帧间引用一律段内偏移；帧与延续中不得出现 raw 绝对栈地址 |
| C7 | 每段首帧必有 `SFP[2] = 0` 且 `SFP[0] = underflow_entry` |
| C8 | 实参只经被调帧的参数槽；无参数个数上限 |
| C9 | 标量返回值在 `a0`（单值）；聚合返回经 hidden sret 指针 |
| C10 | resume 是纯字节拷贝、零重定位；`resume-addr` 是链接期常量 |
| C11 | `trap` 截断到最近 prompt，不重置 `sp` |
| C12 | 段末保留区必须容纳 `stack-overflow` 的帧与段头 |
| C13 | 聚合参数按值复制到被调参数槽；聚合返回复制到调用者提供的 hidden sret 槽 |
| C14 | 聚合尾调用转发当前函数的 sret 指针；参数副本先 stage 再写入目标参数槽 |

### 运行时与宿主（`06` / `07` / `08` / `09`）

| ID | 不变量 |
|---|---|
| R1 | `rt` 采用 scheme ABI、共用分段栈；全项目一套后端 |
| R2 | `rt` 无运行期模块系统、无重定位、镜像 ≤ ±2 GiB；模块是编译期 provide/require（`12`） |
| R3 | 静态类型决定槽类别：`val` → `value`；`addr`/`(ptr τ)`/标量 → `raw`；`struct`/`array` → raw 存储、不参与 RA；禁止隐式降级 |
| R4 | `val` 封闭：不参与算术/比较/字段访问；不得作为 struct 字段或 array 元素 |
| R5 | 原语即 `code` 块 + `closure`；不存在 stub 层 |
| R6 | 无分配区：块内不得出现 safepoint（编译期检查） |
| R7 | 启动顺序：`rt.boot.start` 设置固定寄存器后跳到 `bind-rt-entry`；非字面量模块初值与模块 `__init` 顺序待定（`T3`） |
| R8 | `rt` 帧由 `layout` 描述符描述，GC 按与 scheme 帧相同的规则扫描 |
| R9 | 类型检查在 parse 之后、槽分类之前；每个表达式有确定静态类型；除 `IntVar` 统一外不做推断 |
| R10 | 局部定值按前向数据流精确检查（含 `while` 定点）；struct 按字段路径，array 作为叶子存储；模块级定值只做顺序检查、不跨函数 |
| R11 | 聚合类型（struct/array）只占 raw 区、按 `align` 对齐；内含 `val` 为类型错误 |
| R12 | `rt` 的 `code` 与 `scheme` 的 `code` 同构（同一 `code-desc` / `layout` / 帧约定） |
| R13 | BIR 是两 profile 的唯一共同目标（槽级 + label/branch，无虚拟寄存器） |
| R14 | `rt` 编译器不生成 safepoint；`asm` 不参与 GC |
| R15 | 每个原语都有 `code` 块实现（boot 层），因此天然一等；内联是优化，不得改变语义 |
| R16 | `scheme` 数值域只有 fixnum；算术溢出与除零一律 `trap`；`rt` 标量按机器语义、不做运行时检查；无 bignum / flonum |
| R17 | `rt` 编译器不生成 GC/safepoint/root map，也不生成语言级 trap；`rt` 只共享 scheme 的帧/调用 ABI；GC 由运行时库自行实现 |
| R18 | 聚合值语义：赋值/传参/返回复制；无隐式 array→ptr 退化 |
| R19 | 聚合槽不参与 RA；`i-copy-at` / `i-zero` 是聚合整体操作 |

### 多运行时（`10`）

| ID | 不变量 |
|---|---|
| N1 | 一个运行时实例恰好占用一个地址空间；实例内有且只有一条段链、一个堆、一个 prompt 栈 |
| N2 | 实例内单线程；运行时不提供线程、锁、原子原语 |
| N3 | 实例之间无 GC 可达性；GC 每实例独立、只停本实例，停顿时长 ∝ 活集 |
| N4 | 大对象（缓冲、共享内存、DMA）在 GC 堆外，走 `owner-tied` immobile 块 |
| N5 | 实例终止即回收其全部内存，无需清理跨实例引用；状态必须可外置重建 |

### 模块（`12`）

| ID | 不变量 |
|---|---|
| MO1 | module symbol 是 struct `(module-symbol labels space kind type)`；`labels` 是 binding label chain（`(path name)`），`kind` 区分 variable/procedure/type/macro，`type` 是 type struct；space/kind 必须一致；可序列化为纯数据；label chain 全局唯一；module path 唯一 |
| MO2 | type 是 struct `(type labels kind size align gc info)`，携带 nominal label chain、结构、尺寸、对齐、GC 类别；不是裸标签；跨模块引用使用原 type struct |
| MO3 | `value` / `type` / `macro` 三个命名空间分开；同名可跨空间共存；`resolve` 必须带 space；宏在 phase 1，类型在 phase 0 |
| MO4 | **用户 module** 没有隐式导出；只有 `provide` 的名字可被 `require`；import 是原始 module symbol 的别名；rename/prefix 只改名字，不改身份。boot-0/boot-1/prelude 属于 initial-env，不参与 provide/require（`01 §7`、`12 §1.1`） |
| MO5 | 依赖图无环；provider 先于 dependent 展开与初始化；同层按源码顺序，结果确定 |
| MO6 | 同一本地名 + 同一 space 导入自不同 module symbol，或导入与本地定义同名同 space ⇒ 错误；不同 space 可同名；导出名在同一 space 冲突 ⇒ 错误。冲突只能由 `override` 显式替换，不得静默 last-wins |
| MO7 | `layout-bind` 只接受当前 module 自己定义的 value/procedure；目标必须是显式布局符号；一对一；kind/flags/size/align 必须匹配；不参与 provide/require |
| MO8 | `provide`/`require`/`layout-bind`/type/macro 绑定都是编译期擦除；不生成运行期模块表、动态加载或重定位 |
| MO9 | v1 的 `require` 只允许同 profile；`asm` 例外：可导入 rt code entry 或 asm label；layout 不参与 require；跨 profile 调用需要显式包装，不得靠类型文本兼容 |
| MO10 | `label-index` 是嵌套 hash/trie，仅用于查询；规范身份是 `label-chain`；不得遍历 hash 生成输出；hash 不进入 `type`/`module-symbol`/`layout`，可从声明重建 |
| MO11 | 显式覆盖：只有 `(override <binding-form>)` 可以替换同 phase/space/local name/scope set 的冲突项；不得隐式 last-wins；override 不影响 S3 的词法遮蔽与跨 space 共存 |

### 布局（`11`）

| ID | 不变量 |
|---|---|
| L1 | 一个程序**恰好一个** layout module；所有实例共享同一 VA 模板；`data`/`bss` 的 VA 每实例相同、物理页私有；不存在 per-instance 编译期布局 |
| L2 | layout 是编译期层：不生成运行期 code/data/对象，不进入 `core-expr`/BIR；link 后 layout module 被移除，`layout-ref` 无运行期表示 |
| L3 | 确定性：相同展开结果 + 相同 section 大小 ⇒ 相同地址；顺序只看源码声明/module/placement 顺序，不看 hash 遍历 |
| L4 | 无重定位：所有布局符号在 link 时解析为绝对常量；不产生运行期重定位；镜像区域（`text`/`rodata`/`data`/`bss`）整体满足 **R2** 的 ±2 GiB 约束；`(at ...)` 符号可在此范围外，但只能通过绝对地址材料访问 |
| L5 | 区域与对象不重叠：region 范围互不重叠；section/symbol 在所属 region 内且互不重叠；显式 `size` 不被超出 |
| L6 | 对齐：所有 align 是 2 的幂；region 基址按 region align 对齐；section/symbol 按 `max(声明 align, 自然 align)` 对齐 |
| L7 | 段归属：每个 `(module, section)` 至多一个 `place`；未显式 place 的 section 在全部显式声明之后按 module 源码顺序进入同名默认 region；`text`/`rodata` 只读共享，`data`/`bss` 每 module 独立 |
| L8 | 符号封闭：所有 `layout-ref` 在 link 后必须解析；布局符号唯一；`mexpr` 无前向引用；未解析标记不得进入 static/lower；`rt` typecheck 只允许把标记当类型已知的占位符 |
| L9 | 错误不可回退：越界、重叠、未知符号、size 不足、align 非法、flags 冲突都是编译错误；不得静默截断或退回默认地址 |
| L10 | 阶段隔离：layout module 只能包含宏定义与布局声明；不能定义运行期值、捕获闭包、发射代码；`mexpr` 不执行 Scheme、不分配、不触碰 GC 值 |
| L11 | 绑定唯一：`layout-bind` 把一个 `module-symbol` 至多绑定到一个布局符号，一个布局符号至多接受一个 `module-symbol`；目标必须是显式 `symbol`；kind/flags/size/align 必须匹配；绑定后的定义不再计入普通 section |
| L12 | 纯数据：`layout` 的规范形式只含 symbol/integer/boolean/list，不含 syntax/closure/AST/编译期对象；`type`/`module-symbol` 先经 `->datum` 序列化；`layout->datum` 可确定性序列化并往返 |

### 后端与发射（`13`）

| ID | 不变量 |
|---|---|
| E1 | 两个 profile 共用同一条 BIR→native 与 code 发射路径，不按 profile 分叉 |
| E2 | 相同 BIR + 相同 `layout` ⇒ 相同指令序列、label 表与字节；顺序只看模块拓扑序 × 源码序 × 区内首次使用序 |
| E3 | 选择器不分配 `s7`–`s11`/`sp`/`ra`；`asm` 的 `fixed-reg` 与固定寄存器表一致，冲突即编译错误 |
| E4 | 帧访问只经 `sfp`（`s11`）+ `la-frame`，不经 `sp` |
| E5 | 绝对地址只以 `li`、`la-pcrel` 结果、数据项 `(value 8 …)` 出现；无运行期重定位 |
| E6 | 需要代码内位置的地址一律给该位置一个 label，用 `la-pcrel` 取；`resume-addr` 与 label 同源（等价于 `code-desc.entry + offset`） |
| E7 | `layout` 是段与地址的唯一真值来源；`layout-spec` 只是它的投影 |
| E8 | 度量先于 link、编码晚于 link；`bind-labels` 之后 code/data 尺寸冻结 |
| E9 | 镜像只由段字节 + `link` 表 + 入口地址组成，不存在第三种真值来源 |

---

## 6. 修订规则

- `stable/` 是设计规范；未实现的设计仍保留在 `stable/`。
- `todo/` 的条目定下来后：写成 `stable/` 的新条款（或改写既有条款），并从 `todo/` 删除该条。
- 被推翻的方向写入 `rejected.md`，不再保留开发过程记录。
- 实现自由度（不违反 §5 即可）：哈希算法、缓存、错误文案、section 对齐、寄存器分配策略、GC 的具体数据结构。
