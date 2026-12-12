# 05 · 堆与对象

> 回答"堆上有什么、GC 怎么扫"：对象头、类型目录、扫描窗口、闭包布局、全局与常量池、根集合、共享/COW。
> 值表示见 `02`，帧与段见 `03`，GC **算法**见 `T2`。

---

## 1. 堆与对象

### 1.1 对象头（一个 64 位字，位于对象起始处）

```
[63:40] size      24 位，字节
[39:16] type      24 位，类型码（→ §1.2 的类型描述符）
[15:8]  gc        8 位：age / remembered / mark（位分配留给 GC 实现）
[7:3]   flags     5 位：immutable | immobile | forwarded | weak
[2:0]   000       保留恒 0：头字永不呈现为合法立即数 tag
```

**M15** `[2:0] = 000` 不可改。`immobile` 表示 GC 不搬移（段、持有 raw 块的 owner）。

### 1.2 类型目录

> 本节 `type-desc` 是**运行期**对象头描述符；`12` 的 `type` struct 是**编译期**类型描述。两者不是同一个对象，lowering 负责把编译期 `type` 落到运行期布局/描述符。

**M18** 类型码 `1`–`31` 保留给内置类型（下表固定），`32` 起按声明顺序分配给用户 `define-struct`。

每个类型码对应 rodata 中一个**类型描述符**：

```
type-desc :=
  kind       ; pair | string | symbol | vector | bytevector | closure
             ; | box | continuation | prompt | segment | record
  ptr-off    ; GC 指针窗口的起始字（对象字段序号，0 = 紧跟头字）
  n-ptr      ; 窗口内的字数；`record` 为字段数，`vector` 为动态值
  name       ; 调试
```

**内置类型的布局**（字段均从偏移 8 开始，编号 0 起；`raw` = 不扫描）：

| code | kind | 字段布局 | GC 窗口 | 可变 |
|---|---|---|---|---|
| 1 | `pair` | `car, cdr` | `(0, 2)` | ✔ |
| 2 | `utf-string` | `len`（**b32 = 字节数**）+ `bytes…` | `(0, 0)` | ✘ immutable |
| 3 | `utf-string-zero` | `bytes…` + 结尾 `0` | `(0, 0)` | ✘ immutable |
| 4 | `symbol` | `name`（`utf-string`） | `(0, 1)` | ✘ immutable |
| 5 | `vector` | `elems…`（个数 = `(size - 8) / 8`） | `(0, n)` | ✔（`immutable` 位可拒绝） |
| 6 | `bytevector` | `bytes…` | `(0, 0)` | ✔ |
| 7 | `closure` | `desc-ptr`（raw）, `free…` | `(1, n-free)` | ✘ |
| 8 | `box` | `v` | `(0, 1)` | ✔ |
| 9 | `continuation` | `prompt-mark, seg-chain, top-off`（raw）, `resume-addr`（raw） | `(0, 2)` | ✘ |
| 10 | `prompt` | `id`（raw）, `handler, parent, seg, sfp`（raw） | `(1, 3)` | ✔（仅 handler） |
| 11 | `segment` | 见 03 §3.1（`link, owner` 是 GC 字段，其余 raw） | `(0, 2)` + 帧区 | ✔（受 frozen 约束） |
| 12 | `record` | `fields…`（用户 `define-struct`） | `(0, n-field)` | ✔ |

- `record` 每个用户 struct 占一个独立类型码，`n-ptr` = 字段数，字段全部是 tagged word（不允许 raw 字段）。
- **v1 没有 `flonum`**：数值域只有 fixnum（`001`）；带小数点或指数的字面量是读入错误。
- 两种字符串与 `symbol` 不可变；`vector`/`bytevector`/`record`/`box` 可变，但 `immutable` 位可拒绝写入（rodata 常量走这条路）。

#### 两种字符串

**M19** 字符串有两种形态，都是不可变堆对象，`string?` 对两者皆真。

| | `utf-string`（code 2） | `utf-string-zero`（code 3） |
|---|---|---|
| 布局 | `+8 : len`（b32 字节数）、`+12 : bytes…` | `+8 : bytes…`、结尾一个 `0` |
| 总大小 | `align8(12 + n)` | `align8(9 + n)` |
| 字节数 | **O(1)**（读 `+8`） | O(n)（`strlen`） |
| 字符数 | O(n) | O(n) |
| 内嵌 NUL | 允许 | 不允许 |
| 主要用途 | 一般表示；reader 产生的字面量 | 交给系统调用 / 外部约定的裸 C 字符串 |

- **b32 记的是字节数**。理由：它要解决的正是"零结尾需要 `strlen`"这个问题；`rt` 侧用一条 `load 4, +8` 就能拿到长度，不必解析对象头的 `size` 位域。
- **字符数不在对象里**：`string-ref` 在 UTF-8 上本来就是 O(n)，因此 `string-length`（字符数）O(n) 不构成新的瓶颈。
- 若将来需要 O(1) 字符数：在 `+8` 再放一个 b32（字节数已可由对象头 `size` 免费得到），这是**显式可逆的局部改动**，不影响其他类型。
- 两者都是 `string?`；`string->utf-string` / `string->utf-string-zero` 互转（分配）。含 NUL 的串转成零结尾时**报错**，不截断。
- 零结尾串只在边界使用；Scheme 代码不应把它当作首选表示。

### 1.3 GC 扫描规则

**M17** 对任意对象：`for i in ptr-off .. ptr-off + n-ptr-1: scan(field[i])`，其中 `scan` 按 §2.2 的槽规则（`000` 追踪，`001/010/011/100` 跳过，`101…111` trap）。

唯一特例是 `segment`：先按窗口扫头两个字，再按 `used` 与各帧 `SFP[1]` 扫描帧区（03 §3.2）。

因为 `val` 不得作为 `struct` 字段或 array 元素（**R4**），`rt` 的 raw struct 永远不出现在堆上，GC 不需要处理"半 tagged"的对象。

### 1.4 闭包

```
closure := { header, desc-ptr (raw), free[0..] }
```

`free` 每项的模式由 `code-expr.free` 的 `free-entry.mode` 决定：`'value` 逐值拷贝、`'box` 拷贝 box 指针。lower 不得自行选择。两种模式在 GC 看来都是"追踪一个 tagged word"，因此 closure 的窗口是 `(1, n-free)`。

### 1.5 全局槽与常量池

- 每个模块级定义分配一个全局槽，键是 `module-symbol` struct `(labels space kind type)`（`12 §3`）；`global-desc { symbol : module-symbol, offset, size, kind }`，`size`/`align`/`kind` 从 `type` 读取，`kind ∈ 'value | 'raw`；有初值写入 `data`，零初始化写入 `bss`（`09 §1`）。
- 被 `(layout-bind id layout-symbol)` 钉住的定义按 `module-symbol.type.kind` 处理：非 procedure 的存储不进入模块 `data`/`bss`，`global-desc` 地址指向布局符号；procedure 的 code 块不进入 `text`，closure/global 槽仍按普通规则生成（`11 §3.7`、`12 §6`）。该定义仍按 `type.gc` 参与 GC 根扫描。
- 常量池进 rodata，按 §1.1 的对象头布局，`immutable` 置位；同一 datum 可共享。**M16** 常量池永不回收。

### 1.6 GC 接口（本文保证给 GC 的东西）

| 保证 | 出处 |
|---|---|
| safepoint 处活值全在 home slot | **M7**（03 §2） |
| 每个帧的 ptr/value 分布由 `layout` 给出 | **M3**（§3.3） |
| 每个堆对象的扫描窗口由类型描述符给出 | **M17**（§1.3） |
| 根集合封闭 | **M12**（§2.1） |
| 段与 owner 不移动 | **M14**（03 §3.2） |
| GC 自身不得分配 | `06 §1.4`（无分配区） |

算法本身（拷贝 / 分代 / 标记整理）未定，见 `T2`。

---

## 2. 根与帧遍历

### 2.1 根集合

```
roots = 活跃段链上的全部帧
      ∪ 全局区
      ∪ rodata 常量池
      ∪ prompt 栈（04 §7）
```

**M12** 四项之外不存在根。

### 2.2 遍历

```
scan-frame(SFP):
  L = layout(SFP[1])
  scan ptr 区 [SFP+L.ptr-base, +8*L.ptr-n)      无条件
  scan value 区 [SFP+L.val-base, +8*L.val-n)    读 tag，仅 000 追踪；101..111 → trap   ; **M4**
  parent = seg + SFP[2]                          段内偏移
```

`SFP[2] = 0` 时改走段头：`link` 给出父段基址，`ur.parent-sfp` 给出父段内活跃帧的偏移，从 `link + ur.parent-sfp` 继续。

因为帧间引用是偏移，**resume 的段复制是纯字节拷贝，无需遍历、无需 fixup**（**C10**）。

---

## 3. 共享与写时复制

### 3.1 顶层不变量

> **同一块可变存储不得同时被两个活着的执行者观察为可写。若实现导致这种共享，写入前必须复制。**

### 3.2 共享面

| 存储 | 是否共享 | 机制 |
|---|---|---|
| 帧槽 | **否** | capture 分裂 + resume 复制（**M10**） |
| box | **是（按设计）** | 堆不属于被捕获状态；`box-set!` 原地写（**M9**） |
| 段头 | 否 | 冻结段只读；活跃段独占 |
| 全局槽 | 是（单模块、无并发） | 无写者竞争 |
| rodata | 是 | 不可变 |

box 的豁免是**语义要求**：Scheme 的延续只快照栈、不快照堆；`set!` 作用于被闭包捕获的变量时，两个执行者共享同一位置是正确的。若要 box 快照语义，属语义变更（见 `T2`）。

### 3.3 帧为何不别名

- **capture**：冻结当前段，把**当前帧**复制到新段后继续（**M11**）。冻结段与继续执行的段不共享任何帧地址。
- **resume**：从冻结链逐段复制进活跃栈，冻结链从不被写，因此天然支持多 shot。
- **M10** 禁止任何"原地 resume"优化，除非同时实现帧级 COW。

---

