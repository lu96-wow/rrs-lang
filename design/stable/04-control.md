# 04 · 控制轴：调用、返回、跨段、延续

> 回答"东西怎么流动"。帧与段的**布局**见 `03`；堆与对象见 `05`。
> 模型来自 **Chez Scheme**：分段栈 + caller 建帧 + 跳转代替 `call`/`ret` + 栈上传参 + 段底 underflow。

---

## 1. 寄存器

| 寄存器 | 名 | 含义 | 热路径 |
|---|---|---|---|
| `s11` | `sfp` | 当前帧基址（绝对地址） | ✔ |
| `s10` | `ap` | GC 分配指针 | ✔ |
| `s9` | `lim` | 分配上限（`ap < lim`） | ✔ |
| `s8` | `slim` | 段上限（`sfp + frame-size <= slim`） | ✔ |
| `s7` | `seg` | 当前段基址 | ✔（返回、遍历） |

- **C2** 其余全部是 scratch（`t0`–`t6`、`a0`–`a7`、`s0`–`s6`）；**没有 callee-saved 的 scratch**。与 `03 §2` 一致：活值只在两次 safepoint 之间占寄存器。
- 这五个寄存器由 `scheme` 与 `rt` 共同维护（**R1**）；`asm` 块接触它们必须用 `(fixed-reg vreg preg)` 显式声明（`07 §5`）。
- **C1** 机器栈 `sp` 与 `ra` 在 v1 **不使用**：boot 只建立 `s7`–`s11` 固定寄存器，`sp` 保留给将来 FFI / 中断；当前静态 boot 不依赖 `sp`。

两 profile 共用本节到 §6 的整套 ABI；`rt` 与 `scheme` 的差别只在调用点如何得到目标（`00 §3.4`），设计理由见 `00 §4`。

---

## 2. 描述符

### 2.1 帧头

见 `03 §1.1`：`SFP[0]` 返回地址、`SFP[1]` layout 指针、`SFP[2]` 父帧段内偏移（`0` = 段内最老帧）。

### 2.2 `code` 描述符（rodata）

```
entry        ptr   代码入口
frame-size   b64   等于 layout.size
layout-ptr   ptr
n-param      b64
flags        b64   bit0 = variadic（v1 恒 0）
name         ptr   调试
```

### 2.3 闭包

见 `05 §1.4`：`{ header, desc-ptr, free... }`。

---

## 3. 非尾调用

调用 `(rator rand ...)`，`N` 个实参：

```
 1. 求值各 rand，结果放调用者自己的 temp 槽
 2. 取被调描述符：rdesc = mem[rator+8]（变量 rator）
    rsize = mem[rdesc+8]; rlay = mem[rdesc+16]; rentry = mem[rdesc+0]; rn = mem[rdesc+24]
 3. arity 检查：N == rn，否则 trap          ; v1 无变参、无 apply
 4. 栈检查：cmp(sfp + mysize + rsize, slim)  ; 1 条；不满足 → §6.3
 5. 建帧：
    new    = sfp + mysize                   ; mysize 是本帧 frame-size（编译期常量）
    new[0] = 返回地址（调用点）
    new[1] = rlay
    new[2] = sfp - seg                      ; 父帧段内偏移
    new 的参数槽 ← 从 temp 槽按 param-slot 复制（聚合按字节复制）
 6. sfp = new; jmp rentry
```

**C3** 只有调用者/overflow helper 推进 `sfp`，被调不在入口调整。
**C5** 第 4 步之后到 `sfp = new` 之前**没有 safepoint、没有分配**。实参必须先落在调用者自己的槽里、最后一次复制进去；否则期间的 GC 会看到 `sfp` 之上的一块未登记内存。

**C8** 实参只经被调帧的参数槽传递，**无个数上限**（没有参数寄存器、没有溢出区）。

聚合参数按值复制到被调参数槽；被调方修改参数不影响调用者。返回聚合的函数在源级
formals 之后追加一个 **hidden sret 指针**参数：调用者分配返回聚合临时槽，把它的
地址作为最后一个实参传入；被调方把返回值复制到该地址。这个隐藏参数是 ABI 约定，
不进入源码签名。

`rt` 的 `define-fun` / `lambda-ptr` 调用在编译期已经确定目标，因此跳过第 2–3 步的
运行时描述符查找和 arity 检查：调用者直接引用被调的 `layout` label 与 code label。
建帧、参数槽、返回序列和聚合 sret 规则与上面完全相同。

---

## 4. 返回

```
  r   = mem[sfp+0]
  p   = mem[sfp+16]
  sfp = seg + p          ; p = 0 ⇒ sfp = seg，交给 underflow 入口修正
  jr  r
```

**C4** 标量返回是四条指令；`seg` 是永不 spill 的固定寄存器，`add` 无依赖停顿。**调用者不做任何恢复**。

聚合返回先把返回值按字节复制到 hidden sret 指针指向的槽，再执行同样的四条返回指令。
sret 指针从被调帧的隐藏参数槽读取，不使用 `a0`。

这 1 条 `add` 是段内偏移编码的固定开销，换来 resume 的零重定位（§7.3）。绝对帧指针方案已否决（`rejected`）。

---

## 5. 尾调用

```
  ; rsize/rlay/rentry/rn 同 §3 第 2–3 步
  ; 栈检查：sfp + rsize <= slim（目标帧就地重建）
  mem[sfp+8] = rlay                       ; 覆盖本帧 layout
  mem[sfp+0] / mem[sfp+16] 不变            ; 本帧返回地址与父帧偏移属于目标帧
  参数槽 ← 从 temp 槽/已有槽升序复制       ; 目标 ≤ 源，允许重叠（memmove 升序）
  ; 聚合参数按字节复制；返回聚合时，把当前函数的 sret 指针
  ; 继续作为目标函数的隐藏实参
  jmp rentry                              ; sfp 不变
```

参数槽偏移恒 ≥ 24，因此不会覆盖 `[0]`/`[1]`/`[2]`。尾调用栈占用 O(1)。

聚合尾调用先 stage 参数副本，再写入目标参数槽；sret 指针直接转发，确保尾返回仍然写入
调用者提供的返回槽。

---

## 6. 栈溢出与跨段返回

### 6.1 段头

见 `03 §3.1`（64 字节，含内嵌 underflow 记录），首帧在 `seg + 64`。

### 6.2 段底

**C7** 每段第一个帧必有 `SFP[2] = 0` 且 `SFP[0] = underflow_entry`。

### 6.3 栈溢出

第 §3 步 4 或 §5 的检查失败时：

1. `rt.stack.overflow`（普通 rt 函数，同一 ABI，**C12** 要求它在段末保留区内可执行）分配新段 `S'`，大小 ≥ `64 + rsize`；
2. 写 `S'` 头：`link = seg`、`limit`、`flags = 0`、`ur.ret-addr` = 本次调用本应写入的返回地址、`ur.parent-sfp = sfp - seg`；
3. `seg = S'`；`slim = S' + limit`；
4. 建帧：`new = S' + 64`；`new[0] = underflow_entry`；`new[1] = rlay`；`new[2] = 0`；复制参数；`sfp = new`；
5. `jmp rentry`。

分配新段可能触发 GC：此时调用者实参都在自己的槽里（§3 第 1 步），满足 **M7**。

### 6.4 underflow

`underflow_entry` 在 `sfp == seg + 64` 时执行：

```
  h    = seg
  p    = mem[h+48]      ; 调用者帧段内偏移
  r    = mem[h+40]      ; 返回地址
  n    = mem[h+0]       ; 父段基址
  seg  = n
  slim = n + mem[n+16]
  sfp  = n + p
  jr   r
```

与 §4 的"被调恢复 `sfp`"协议一致：返回后 `sfp` 恰为调用者帧基址，调用者无需恢复。`n = 0` 表示栈底，进入退出路径。

---

## 7. 延续与 prompt

### 7.1 物化形式

```
continuation := { header, prompt-mark, seg-chain, top-off, resume-addr }
```

- `prompt-mark`：GC 指针，边界匹配用 `eq?`。
- `seg-chain`：GC 指针，冻结段链（最老 → 最新）。
- `top-off`：**段内偏移**（冻结前当前帧的 `sfp - seg`）。
- `resume-addr`：**`code-desc.entry + offset`，链接期常量**（**C10**）。

不存 `layout`：被复制的帧自带 `SFP[1]`。

### 7.2 capture

1. 新建段 `S'`，把**当前帧**（大小由 `SFP[1]` 得）整帧复制到 `S' + 64`；
2. **副本的 `SFP[2]` 置 0**（它成为 `S'` 的最老帧；真实父帧由段头承载）；
3. `S'` 头：`link = seg`、`ur.ret-addr = mem[sfp+0]`、`ur.parent-sfp = mem[sfp+16]`；
4. 原段：`flags |= frozen`、`owner = 延续对象`、`used = (sfp - seg) + frame-size`；
5. `seg = S'`、`slim = S'+limit`、`sfp = S'+64`，控制继续。

必须复制当前帧，否则继续执行会丢失它的槽（那些槽留在被冻结的段里）。除此之外不复制任何帧（**M11**）。

语义精确：捕获点可以在帧内任意指令位置；`resume-addr` 只编码控制点，**不描述**该点的栈形态。

### 7.3 resume

按 `05 §3.3` 把冻结链从最老到最新逐段复制进活跃栈，`mem[new+0] = new_base_{i-1}`（`link` 改成父段新基址），然后 `sfp = new_top + top-off`，`jr resume-addr`。

**C10** 纯字节拷贝、零重定位、不遍历帧。多 shot：每次从冻结链复制，冻结链不变。

`resume` 不走任何帧的返回路径——普通返回与延续调用在此完全分离。

### 7.4 prompt 栈

```
prompt := { header, id, handler, parent, seg, sfp }
```

- 物化为链（`parent`），根在全局槽 `d.prompt-stack`，不占帧槽。
- `call-with-prompt`：压入记录 → 调用 thunk → 正常返回时弹出。
- `abort-to-prompt`：找到匹配记录，把栈截断到 `(seg, sfp)`，调用 `handler`。
- `capture` 记录的 `prompt-mark` 是当前栈顶记录；`resume` 复制到该记录的 `(seg, sfp)` 为止。

prompt 是独立记录，不是段边界：边界是 `(段, sfp)` 对，两者可以相同但不要求。

### 7.5 trap

`trap` 不返回：

- 截断到最近 prompt，把 code 交给 handler（**C11**）；无 prompt → 退出。
- 不重置 `sp`、不丢弃任何栈（两世界的帧都在分段栈上，被截断时同等对待）。
- 策略（转成 `raise` / abort / 退出）见 `T1`。

---

## 8. 与 GC 的接缝

| 接缝 | 内容 |
|---|---|
| safepoint | `#%app` 求值后、分配点、`resume`（`03 §2`）；此处活值全在槽 |
| roots | 活跃段链 + 全局区 + rodata + prompt 栈（`05 §2.1`） |
| GC 入口 | 普通 rt 函数，**直接读 `sfp`/`seg`/`ap`/`lim`/`slim`**，无参数 |
| 段 | GC 不搬移、按段类型扫描（`03 §3.2`） |

GC **不得分配**（`06 §1.4`）：拷贝式 GC 必须用 Cheney 的 scan/alloc 指针。

---

## 9. 本文的不变量

C1–C14 定义在 `README §5`。
