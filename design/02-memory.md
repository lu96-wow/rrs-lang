# 02 · 内存轴：值、槽、帧、段、堆

> 回答"东西怎么放"。控制流（怎么流动）见 `03`。
> 本文的四个输出被两轴共用：帧头、`layout` 描述符、safepoint、段头。

---

## 1. 值表示

低 3 位 tag，64 位字：

| tag | 含义 | 说明 |
|---|---|---|
| `000` | 堆指针 | 指向对象头，8 字节对齐 |
| `001` | fixnum | `(n << 3) \| 1` |
| `010` | char | 码点左移 3 位后置 `010` |
| `011` | 其它立即数 | `#f` `#t` `'()` `eof` `undefined` `unspecified`（各占一个固定编码） |
| `100` | **外来指针** | `addr \| 0b100`，8 字节对齐且非 0；GC 不追踪、不移动 |
| `101`–`111` | 保留 | 出现即堆损坏，`trap` |

- 所有 scheme 值都是 tagged word；`value`/`ptr` 槽里不会出现未标记的机器字（**M2**）。
- 代码地址、layout 指针、返回地址是 raw 机器字，只能出现在 raw 槽。
- `#f` 是立即数：不存在 null 指针歧义。
- tag 的**来源含义**：`000` = GC 指针（可追踪、可移动），`100` = 外来指针（不可追踪、不可移动）。**M13** 外来指针不是根、不被追踪、不被移动。跨界时用类型而非 tag 判定，见 `04 §7`。

---

## 2. 槽分类（`core-expr → core-expr`，lower 的前置）

### 2.1 三类

| 类 | GC 处理 | 用途 |
|---|---|---|
| `raw` | 永不扫描 | 机器字：返回地址、layout 指针、`rt` 的 `ptr`/标量 |
| `ptr` | 无条件扫描 | 可证明只持有堆指针的槽 |
| `value` | 读 tag，仅 `000` 时追踪 | **默认类**：动态类型槽、`val` 槽 |

动态类型的槽**不装箱**：以 `value` 类槽 + tag 检查就地存放。因此不存在"每个中间值一次 `alloc-box`"。

### 2.2 判定

对每个 `code-expr` 独立计算，单向、流不敏感、无推断：

```
c(e) =
  #%datum(number|char|boolean)             → raw
  #%datum(string)                          → ptr     ; 字符串不可变（01 §9.4）
  quote-expr                               → ptr     ; 常量在 rodata
  closure-expr                             → ptr
  box-expr                                 → ptr
  prim-app ∈ {make-foreign, fixnum->value} → raw     ; tag 100 / 001，非 GC 指针
  rt 的 val 槽                             → value   ; tagged word，受扫描
  rt 的 ptr / 标量槽                       → raw
  其它                                     → value

class(key) = join{c(rhs) | rhs ∈ defs(key)}
join: raw+raw→raw, ptr+ptr→ptr, 其余→value; defs 为空→value
```

- `defs(key)`：该 code 内所有直接定义/写入该 key 的 RHS；formals 的 defs 为空 → `value`。
- **M1** 无法证明即 `value`；**不得**为了得到 `ptr`/`raw` 而装箱。
- 实现可用 profile 私有注解把 `value` 升级为 `ptr`/`raw`，但不得改变可观察语义。

### 2.3 装箱（`boxed?`）

```
boxed?(key) = captured?(key) ∧ mutated?(key)
  captured? = key ∈ free(某个内层 code-expr)（传递闭包）
  mutated?  = ∃ set-expr(key) 在该 key 作用域内
```

| 情形 | 处理 |
|---|---|
| 被捕获 + 可变 | 装箱。槽类 `ptr`；读 `box-ref`，写 `box-set!` |
| 被捕获 + 不可变 | 不装箱；`alloc-closure` 时按值拷贝 |
| 可变但未被捕获 | 不装箱；普通槽写 |

理由：只有"闭包"与"另一条写入路径"同时观察同一变量时才需要共享*可变位置*；单纯可变不需要 box，因为槽属于当前帧，延续恢复会复制它（§8）。

**M8** 不得扩大 `boxed?`。

---

## 3. 帧

### 3.1 形状

```
        高地址
        │ value[n-1] … value[0] │   tag 检查扫描          ← val-base
        │ raw[m-1] … raw[0]     │   永不扫描             ← raw-base
        │ ptr[k-1] … ptr[0]     │   无条件扫描           ← ptr-base
        │ SFP[2] 父帧段内偏移   │   raw
        │ SFP[1] layout 指针    │   raw, rodata
        │ SFP[0] 返回地址       │   raw, code
        └────────────────────────┘ ← SFP
        低地址
```

- **M6** 帧头三字固定；`SFP[2] = 0` 表示本段最老帧（唯一哨兵）。
- `frame-size = 24 + 8 * (k + m + n)`，**8 字节对齐**。
- 帧间引用一律**段内偏移**（**C6**）：延续复制整段后帧仍在相同偏移，因此零重定位。

### 3.2 槽分配顺序（确定性）

按 `class` 分入三区；区内顺序：formals 按形参序 → 局部绑定按首次定义序 → 临时值按首次使用序；区内偏移从 `*-base` 递增。相同输入必然产生相同布局（**S10**）。

### 3.3 `layout` 描述符（每个 `code` 一个，驻留 rodata）

```
size              帧总字节数（含 SFP[0..2]）
align             8
ptr-base, ptr-n
raw-base, raw-n
val-base, val-n
n-param
param-slot[i]     第 i 个形参的槽偏移（供调用者建帧写参）
flags             has-box | all-value-init
```

**M3** `layout` 是帧级、静态、与指令点无关的：GC 扫描、capture、resume 都只读它，**不存在 per-safepoint 栈映射**。

### 3.4 value 区初始化

**M5** 默认：prologue 把 value 区填为 `undefined`（`val-n` 次 store），否则 GC 可能读到恰好为 `000` 的垃圾。
- `all-value-init` 为真时跳过（编译器已证明全区在任一 safepoint 前已初始化）。
- 副产品：读未初始化局部变量得到 `undefined`，行为确定。

---

## 4. 堆与对象

### 4.1 对象头（一个 64 位字，位于对象起始处）

```
[63:40] size      24 位，字节
[39:16] type      24 位，类型码
[15:8]  gc        8 位：age / remembered / mark（位分配留给 GC 实现）
[7:3]   flags     5 位：immutable | immobile | forwarded | weak
[2:0]   000       保留恒 0：头字永不呈现为合法立即数 tag
```

**M15** `[2:0] = 000` 不可改。

- `type` 的**取值目录尚未冻结**（pair / string / vector / symbol / closure / box / continuation / prompt / segment / 用户 struct …），见 `05`。
- `immobile`：GC 不搬移（段、持有 raw 块的 owner）。
- `segment` 类型的扫描规则见 §6.2。

### 4.2 闭包

```
closure := { header, desc-ptr (raw), free[0..] }
```

`free` 每项的模式由 `code-expr.free` 的 `free-entry.mode` 决定：`'value` 逐值拷贝、`'box` 拷贝 box 指针。lower 不得自行选择。

### 4.3 全局槽与常量池

- 每个模块级定义分配一个全局槽，`(module-path . sym) → global-desc { sym, offset, size, kind }`，`kind ∈ 'value | 'raw`，写入 data 段。
- 常量池进 rodata，按 §4.1 的对象头布局，`immutable` 置位；同一 datum 可共享。**M16** 常量池永不回收。

### 4.4 GC 接口（本文保证给 GC 的东西）

| 保证 | 出处 |
|---|---|
| safepoint 处活值全在 home slot | **M7**（§5） |
| 每个帧的 ptr/value 分布由 `layout` 给出 | **M3**（§3.3） |
| 根集合封闭 | **M12**（§7.1） |
| 段与 owner 不移动 | **M14**（§6.2） |
| GC 自身不得分配 | `04 §6.3`（无分配区） |

算法本身（拷贝 / 分代 / 标记整理）未定，见 `05`。

---

## 5. safepoint

只有三处：

1. `#%app` 求值完成后、跳转前；
2. 分配点（`box` / `closure` / 新对象）；
3. `resume` 恢复点。

**M7** 在这些点上所有活值都在 home slot，寄存器不承载 GC 根。建帧的"栈检查 → 复制实参 → 推进 `sfp`"之间**没有** safepoint（**C5**），因此 GC 永远不会看到半填好的新帧。

---

## 6. 段

### 6.1 段头（64 字节）

```
seg+0   link          ptr   父段基址；0 = 栈底
seg+8   limit         b64   本段总字节数
seg+16  used          b64   冻结时的活跃字节数
seg+24  flags         b64   bit0 frozen, bit1 bottom
seg+32  owner         ptr   冻结时 = 延续对象；否则 0
seg+40  ur.ret-addr   ptr   underflow 记录：父段中的返回地址
seg+48  ur.parent-sfp b64   underflow 记录：调用者帧的段内偏移
seg+56  reserved      b64
seg+64  第一个帧
```

**M14** 段是 `type = segment`、`flags.immobile` 的 GC 对象：GC **不搬移**，但按段类型扫描。

为什么必须 immobile：`rt.stack.overflow` 分配新段会触发 GC，而它此时持有旧段指针。

### 6.2 GC 对段的处理

| 项 | 规则 |
|---|---|
| 搬移 | 不搬 |
| 扫描 | `link`（父段）、`owner`（延续）按指针追踪；`used` 范围内的帧按各帧 `SFP[1]` 的 `layout` 扫 |
| 生命周期 | 由 GC 统一管理：被延续的 `seg-chain` 保活；不可达即回收 |

因此不需要独立段分配器，也没有"段永不回收"的限制。
段大小、增长与空闲复用策略未定（见 `05`）。

---

## 7. 根与帧遍历

### 7.1 根集合

```
roots = 活跃段链上的全部帧
      ∪ 全局区
      ∪ rodata 常量池
      ∪ prompt 栈（03 §7）
```

**M12** 四项之外不存在根。

### 7.2 遍历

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

## 8. 共享与写时复制

### 8.1 顶层不变量

> **同一块可变存储不得同时被两个活着的执行者观察为可写。若实现导致这种共享，写入前必须复制。**

### 8.2 共享面

| 存储 | 是否共享 | 机制 |
|---|---|---|
| 帧槽 | **否** | capture 分裂 + resume 复制（**M10**） |
| box | **是（按设计）** | 堆不属于被捕获状态；`box-set!` 原地写（**M9**） |
| 段头 | 否 | 冻结段只读；活跃段独占 |
| 全局槽 | 是（单模块、无并发） | 无写者竞争 |
| rodata | 是 | 不可变 |

box 的豁免是**语义要求**：Scheme 的延续只快照栈、不快照堆；`set!` 作用于被闭包捕获的变量时，两个执行者共享同一位置是正确的。若要 box 快照语义，属语义变更（见 `05`）。

### 8.3 帧为何不别名

- **capture**：冻结当前段，把**当前帧**复制到新段后继续（**M11**）。冻结段与继续执行的段不共享任何帧地址。
- **resume**：从冻结链逐段复制进活跃栈，冻结链从不被写，因此天然支持多 shot。
- **M10** 禁止任何"原地 resume"优化，除非同时实现帧级 COW。

---

## 9. 本文的不变量

M1–M16 定义在 `README §5`。本文额外的实现约束：

- prologue 必须初始化 value 区（除 `all-value-init`）。
- 段是唯一允许在 raw 与 GC 之间共享的容器：其帧由 GC 扫描，其头部由 GC 修正。
