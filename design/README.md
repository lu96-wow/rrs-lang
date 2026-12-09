# 设计文档集

实现一份 Scheme：**分段栈 + 一等有界延续 + 精确 GC**，以及为它自己写运行时的 `rt` 方言。

本文档集是**实现依据**。任何偏离须在 `changes/` 下新增编号记录（动机 / 影响范围 / 受影响的不变量）。

---

## 1. 文档结构

| 文件 | 内容 |
|---|---|
| `01-syntax.md` | 前端：文本 → core-expr（reader、scope、绑定、卫生宏、13 core form、module、静态展开、parse） |
| `02-memory.md` | **内存轴**：值表示、槽分类、帧、段、对象、堆、根、GC 扫描 |
| `03-control.md` | **控制轴**：寄存器、调用/返回、尾调用、溢出/下溢、延续、prompt、trap |
| `04-runtime.md` | `rt` 方言（类型、基础形式、struct/array、asm）+ 宿主（符号链接、镜像、boot、跨界、原语） |
| `05-open.md` | 未决项（唯一清单） |
| `06-rejected.md` | 已否决方向（防止重开讨论） |

## 2. 两个轴，以及它们的接缝

设计按两个正交方向组织：

```
内存轴  值 → 槽 → 帧 → 段 → 堆  （东西怎么放）
控制轴  建帧 → 返回 → 跨段 → 捕获/恢复 → trap  （东西怎么流动）
```

两条轴只在四个接缝上相接，接缝的定义是两轴共有的 **唯一契约**：

| 接缝 | 定义在 | 被谁消费 |
|---|---|---|
| 帧头 `SFP[0..2]` | `02-memory §3` | `03-control §4/§5`（返回、遍历） |
| `layout` 描述符 | `02-memory §4` | GC 扫描、槽分类结果落地 |
| **safepoint**（活值全在槽） | `02-memory §5` | 控制轴的所有调用点、GC 入口 |
| 段头 64 字节 | `02-memory §6` | `03-control §6`（溢出/下溢/捕获） |

## 3. 管道

```
文本 → syntax → core-expr → core-expr → core-expr → Core IR → 机器码
      reader   expander   parse      static     槽分类     lower
                 (01)      (01)       (01)       (02)      (03)
```

| 阶段 | 输入 → 输出 | scope | key | 槽类别 |
|---|---|---|---|---|
| reader | 文本 → syntax | 空集 | — | — |
| expander | syntax → syntax | 有 | — | — |
| parse | syntax → core-expr | **消失** | 有 | — |
| static | core-expr → core-expr | — | 有 | — |
| 槽分类 | core-expr → core-expr（填 `layout`） | — | 有 | **有** |
| lower | core-expr → Core IR | — | 有 | 有（槽偏移） |

两条硬边界：**scope 在 parse 后消失**（之后只有 `key`），**语法在 lower 后消失**（之后只有槽与偏移）。

## 4. 术语

| 词 | 含义 |
|---|---|
| `key` | 绑定的身份（唯一 fixnum/gensym），取代符号文本 |
| 槽类别 | `raw`（不扫）/ `ptr`（无条件扫）/ `value`（按 tag 扫） |
| 帧 | 段内一段连续内存，`SFP` 指向其最低地址 |
| 段 | 堆上的 immobile 对象，装若干帧 |
| 延续 | 被冻结的段链 + `{prompt-mark, seg-chain, top-off, resume-addr}` |
| prompt | 堆记录，`{id, handler, parent, seg, sfp}` 链 |
| `val` | `rt` 侧的 tagged word 类型（受 GC 扫描） |
| 外来指针 | tag `100` 的裸地址（不追踪、不移动） |

## 5. 不变量总表

编号是全局唯一的；各文档只引用编号，不重复定义。

### 语法（`01`）

| ID | 不变量 |
|---|---|
| S1 | 语法树完整性：`car`/`cdr`/vector 每个位置都是 syntax |
| S2 | scope id 单调递增不复用；scope set 不可变 |
| S3 | 绑定只写入 `max(scopes)` 的表；`initial-env` 独立，且仅在 scope 表无候选时查询 |
| S4 | 双重 flip 律：输入 flip 上、输出 flip 回 |
| S5 | 定义的 letrec 序：绑定先于 RHS 展开 |
| S6 | core form 展开器只返回 syntax，不构造 AST |
| S7 | parse 不展开、不改 scope |
| S8 | 阶段隔离：phase 0 代码不在展开期执行，phase 1 代码不进入输出 |
| S9 | 语法糖不在编译器内：`scheme` 的 core form 固定 13 个，运行期能力走 P1 原语 |
| S10 | 确定性：相同输入 → 相同输出（含 scope id、槽类别、`layout`） |

### 内存（`02`）

| ID | 不变量 |
|---|---|
| M1 | 三分类完备：每个 `key` 恰属 `raw`/`ptr`/`value`；判定只用局部规则；不得为让槽静态化而装箱 |
| M2 | 值槽全标记：`value`/`ptr` 槽只存 tagged word；raw 机器字只出现在 raw 区 |
| M3 | `layout` 帧级静态：与指令点无关；**禁止** per-safepoint 栈映射 |
| M4 | 扫描规则：ptr 区无条件扫、value 区按 tag 扫、raw 区不扫 |
| M5 | value 区初始化：除 `all-value-init` 外，prologue 填 `undefined` |
| M6 | 帧链：`SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧**段内偏移**；`0` 是唯一哨兵 |
| M7 | safepoint 处所有活值都在 home slot；寄存器不承载 GC 根 |
| M8 | `boxed?` = 被内层 lambda 捕获 ∧ 被 `set!`；不得扩大 |
| M9 | box 原地写（`box-set!` 不 COW）；改为快照语义属语义变更 |
| M10 | 帧不别名：capture-split + resume-copy；**禁止**原地 resume |
| M11 | capture 只冻结段并复制**当前帧**（一帧） |
| M12 | 根集合封闭：活跃段链 + 全局区 + rodata + prompt 栈 |
| M13 | 外来指针：tag `100`、8 字节对齐非 0；不追踪、不移动、不是根 |
| M14 | 段 immobile；段头 `link`/`owner` 是 GC 指针，由 GC 按段类型修正 |
| M15 | 对象头低 3 位恒为 `000` |
| M16 | 常量池在 rodata、`immutable`、永不回收；全局区参与 GC 根 |

### 控制（`03`）

| ID | 不变量 |
|---|---|
| C1 | `scheme` 与 `rt` 的帧都在分段栈上；机器栈 `sp` 为预留，v1 双方都不用 |
| C2 | 固定寄存器 5 个（`s7`–`s11`）；其余全 scratch，无 callee-saved |
| C3 | 建帧者是调用者；被调不在入口调整 `sfp` |
| C4 | 返回序列 = 读 `SFP[0]` / 读 `SFP[2]` / `sfp = seg + p` / `jr`；调用者不做恢复 |
| C5 | 建帧的"检查 → 复制 → 推进 `sfp`"之间无 safepoint、无分配 |
| C6 | 帧间引用一律段内偏移；帧与延续中**不得**出现 raw 绝对栈地址 |
| C7 | 每段首帧必有 `SFP[2] = 0` 且 `SFP[0] = underflow_entry` |
| C8 | 实参只经被调帧的参数槽；无参数个数上限 |
| C9 | v1 返回值只在 `a0`（单值） |
| C10 | resume 是纯字节拷贝、零重定位；`resume-addr` 是链接期常量 |
| C11 | `trap` 截断到最近 prompt，不重置 `sp` |
| C12 | 段末保留区必须容纳 `stack-overflow` 的帧与段头 |

### 运行时（`04`）

| ID | 不变量 |
|---|---|
| R1 | `rt` 采用 scheme ABI、共用分段栈；全项目一套后端 |
| R2 | `rt` 是符号库：无模块系统、无重定位、镜像 ≤ ±2 GiB |
| R3 | 静态类型决定槽类别：`value`/`val` → `value`；`ptr`/标量 → `raw`；禁止隐式降级 |
| R4 | `val` 封闭：不参与算术/比较/字段访问；不得作为 struct 字段或 array 元素 |
| R5 | 原语即 `code` 块 + `closure`；不存在 stub 层 |
| R6 | 无分配区：块内不得出现 safepoint（编译期检查） |
| R7 | 初始化顺序：`rt.init` → `scheme.init` → 模块体 → `rt.exit` |
| R8 | `rt` 帧由 `layout` 描述符描述，GC 按与 scheme 帧相同的规则扫描 |

## 6. 变更流程

- 冻结内容：`01`–`04` 的数据形状、函数签名、算法、数值（偏移/位域/寄存器）、不变量。
- 偏离须在 `changes/` 新增记录，并更新本表的对应行；被推翻的方向写入 `06-rejected.md`。
- 实现自由度（不违反上表即可）：哈希算法、缓存、错误文案、section 对齐、寄存器分配策略。
