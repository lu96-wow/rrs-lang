# 03 · 帧与段

> 回答"栈上的一块内存长什么样"：帧布局、`layout` 描述符、safepoint、段头。
> 建帧/返回/溢出/下溢的**协议**在 `04`；堆与对象在 `05`。

---

## 1. 帧

### 1.1 形状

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
- raw 区按类型真实 `size`/`align` 布局；value 区每槽 8 字节。
- `frame-size = align-up(24 + raw-size + 8 * n, 16)`，**16 字节对齐**。
- 帧间引用一律**段内偏移**（**C6**）：延续复制整段后帧仍在相同偏移，因此零重定位。

### 1.2 槽分配顺序（确定性）

按 `class` 分入三区；区内顺序：formals 按形参序 → 局部绑定按首次定义序 → 临时值按首次使用序；区内偏移从 `*-base` 递增。相同输入必然产生相同布局（**S10**）。

raw 区内每个槽按 `type-size`/`type-align` 放置：`b8` 1 字节、`b32` 4 字节、`addr`/`(ptr τ)`/`b64` 8 字节、`struct`/`array` 用自然布局。BIR 层的标量值仍是 64 位规范值，由 `slot-load`/`slot-store` 做扩展/截断；聚合槽按真实 `size` 占位，不参与寄存器分配，整体复制/清零走 `i-copy-at` / `i-zero`。

### 1.3 `layout` 描述符（每个 `code` 一个，驻留 rodata）

```
size              帧总字节数（含 SFP[0..2]）
align             16
ptr-base, ptr-n
raw-base, raw-n       ; raw-n = ceil(raw-size / 8)，兼容字段；raw 区不扫描
val-base, val-n
n-param
param-slot[i]     第 i 个形参的槽偏移（供调用者建帧写参；间接调用也读它）
                  ; 聚合参数按 sizeof 占位；返回聚合的函数在源级 formals 之后
                  ; 追加一个 hidden sret 指针参数
flags             has-box | all-value-init
```

**M3** `layout` 是帧级、静态、与指令点无关的：GC 扫描、capture、resume 都只读它，**不存在 per-safepoint 栈映射**。

### 1.4 value 区初始化

**M5** 默认：prologue 把 value 区填为 `undefined`（`val-n` 次 store），否则 GC 可能读到恰好为 `000` 的垃圾。
- `all-value-init` 为真时跳过（编译器已证明全区在任一 safepoint 前已初始化）。
- 副产品：读未初始化局部变量得到 `undefined`，行为确定。

---

## 2. safepoint（scheme 侧；rt 编译器不插入）

`rt` 共享帧/layout ABI，但不生成分配、GC 扫描或 safepoint；以下规则只约束 scheme
以及运行时库自己实现的 GC。

只有三处：

1. `#%app` 求值完成后、跳转前；
2. 分配点（`box` / `closure` / 新对象）；
3. `resume` 恢复点。

**M7** 在这些点上所有活值都在 home slot，寄存器不承载 GC 根。建帧的"栈检查 → 复制实参 → 推进 `sfp`"之间**没有** safepoint（**C5**），因此 GC 永远不会看到半填好的新帧。

---

## 3. 段

### 3.1 段头（64 字节）

```
seg+0   link          ptr   父段基址；0 = 栈底          （GC 字段）
seg+8   owner         ptr   冻结时 = 延续对象；否则 0    （GC 字段）
seg+16  limit         b64   本段总字节数
seg+24  used          b64   冻结时的活跃字节数
seg+32  flags         b64   bit0 frozen, bit1 bottom
seg+40  ur.ret-addr   ptr   underflow 记录：父段中的返回地址（raw，代码地址）
seg+48  ur.parent-sfp b64   underflow 记录：调用者帧的段内偏移
seg+56  reserved      b64
seg+64  第一个帧
```

**M14** 段是 `type = segment`、`flags.immobile` 的 GC 对象：GC **不搬移**，但按段类型扫描。

为什么必须 immobile：`rt.stack.overflow` 分配新段会触发 GC，而它此时持有旧段指针。

### 3.2 GC 对段的处理

| 项 | 规则 |
|---|---|
| 搬移 | 不搬 |
| 扫描 | GC 窗口 `(0, 2)` = `link`、`owner`；`used` 范围内的帧按各帧 `SFP[1]` 的 `layout` 扫（`05 §1.3` 的特例） |
| 生命周期 | 由 GC 统一管理：被延续的 `seg-chain` 保活；不可达即回收 |

因此不需要独立段分配器，也没有"段永不回收"的限制。
段大小、增长与空闲复用策略未定（见 `T2`）。

---

