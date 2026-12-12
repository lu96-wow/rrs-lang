# scheme moving GC：设计前提与约束

> 本文修正一个错误前提：当前工作树的编译器是 **rt 编译器**，当前 `rodata`/
> `segment`/`layout` 都是 rt 世界的结构，不是 scheme 的内存模型。
> scheme 尚未设计，因此 scheme 的堆、栈、常量、GC 必须从零定，而不是继承
> rt 编译器的 immobile 假设。
>
> 结论：**scheme heap 从第一天就按 moving GC 设计。**

---

## 1. 两个世界

```text
rt 世界
  ├─ rt 编译器 / rt 栈 / rt rodata / rt 对象头
  └─ 用来实现 scheme runtime 和 GC

scheme 世界
  ├─ scheme 栈
  ├─ scheme heap（moving）
  ├─ scheme 常量图
  └─ scheme 对象/闭包/box/continuation
```

当前编译器只编译 rt；它产出的 `rodata`/段/描述符不是 scheme 对象的存放规则。
scheme 编译器以后可以复用 BIR/backend，但 **scheme 的内存模型要单独定义**。

---

## 2. 目标

v1：

```text
精确
stop-the-world
单线程
semispace copying（Cheney）
所有 scheme heap 对象可移动
scheme 栈段是 runtime 容器，不移动
```

不是：

- 非移动 mark-sweep；
- mark-compact；
- 分代；
- 增量/并发；
- 弱引用/finalizer。

---

## 3. 堆

```text
scheme heap
  ├─ from-space
  └─ to-space

ap/lim 指向当前分配 semispace
```

分配：

```text
alloc:
  p = ap
  ap += align(size)
  if ap <= lim: return p
  gc-collect()
  retry
```

GC 后：

```text
from-space → to-space
交换两个 semispace
ap/lim 指向新的 to-space
```

### forwarding

旧对象头在复制后改成 forwarding 记录：

```text
old.header = forward(new-address)
```

具体编码在 scheme 对象头设计时固定；要求：

- 只在 GC 期间出现；
- GC 结束后旧 semispace 不再被访问；
- 新对象保留正常 size/type/gc/flags。

---

## 4. 栈

### 4.1 建议：scheme 栈段是 immobile runtime 容器

```text
scheme 栈段：不移动
段内帧的 value/ptr 槽：GC 更新
```

理由：

- 栈段是运行时容器，不是用户可见 Scheme 值；
- `SFP`/`SFP[2]`/continuation 的 `top-off` 依赖段内偏移，移动段收益低；
- 只需更新帧槽里的 heap 指针，不需要更新段地址。

如果以后要求栈段也移动，必须同步更新：

- 当前 `seg`/`sfp`；
- continuation 的 `seg-chain`；
- segment 的 `link`；
- 所有保存段地址的 root。

v1 不做。

### 4.2 栈扫描

```text
scheme seg chain
  → frame
    → SFP[1] layout
      → ptr 区：无条件
      → value 区：tag 检查
      → raw 区：跳过
```

只扫描 **scheme 栈**；rt 栈不是根。

---

## 5. 常量

scheme 不使用当前 rt 的 rodata 常量池来保存可移动对象指针。

选择：

1. **常量图在初始化时分配到 scheme heap，并登记为 root**；
2. 或只把不含指针的静态描述放 rt/rodata，scheme 值仍由 root 表引用。

不允许：

- 编译期把 scheme 对象地址写进只读 data；
- rodata 中保存指向可移动 scheme heap 的指针。

---

## 6. roots

```text
scheme roots
  ├─ scheme 段链 + 当前 sfp
  ├─ scheme globals
  ├─ scheme 常量 roots
  ├─ prompt 栈
  ├─ continuation 的 seg-chain
  └─ 显式 root table
```

rt 栈：

```text
不扫描
不持有 scheme 值
```

scheme → rt 调用时，roots 通过边界参数/root block 传入；
GC 运行在 rt 栈上，只使用 raw 地址 + forward 表/工作栈，返回后不保留 scheme 指针。

---

## 7. 对象扫描

每个 scheme 对象有 type-desc：

```text
type-desc:
  kind
  ptr-off
  n-ptr        ; 或 dynamic
```

复制时：

```text
new = copy-bytes(obj)
for each ptr field:
  *field = forward(*field)
```

非指针字段原样复制。

动态窗口：

```text
closure: n-free = (size - 16) / 8
vector : n      = (size - 8) / 8
```

---

## 8. continuation / prompt

- continuation 对象本身可移动；
- 它指向的 scheme 栈段 immobile；
- prompt 对象可移动；
- `handler` 是 tagged value，需要 forward；
- `seg`/`sfp` 是段/栈位置，不是 scheme heap 指针，不 forward。

---

## 9. 编译设计约束

从第一天就按 moving 设计：

1. **任何 scheme 值引用必须在 tracked 位置**
   - scheme 栈的 `ptr`/`value` 槽；
   - 堆对象的 tagged 字段；
   - globals / root table / prompt / continuation。

2. **raw 区不得保存可移动 scheme 堆指针**。

3. **不稳定的地址假设禁止**
   - 不缓存对象地址到 static data；
   - 不在 raw 字段里放 scheme 指针；
   - `unsafe-borrow` 只在 no-alloc 区使用。

4. **对象地址不进入代码常量**
   - 代码只引用 code/layout/type-desc 等静态 rt 结构；
   - scheme 对象通过 root/slot 间接访问。

5. **type-desc 必须精确**
   - 否则 copying 会漏更新/错更新。

6. **所有 allocation 可触发 GC**
   - 分配点之后不能假设旧指针仍有效，除非它在 tracked slot 中被更新。

7. **rt 不持有 scheme 值**
   - 边界复制；
   - GC 工作栈只放 raw 地址，不是长期 root。

---

## 10. 实施顺序

### M0 · scheme heap ABI

- semispace 布局；
- 对象头/forwarding 编码；
- type-desc；
- root table。

### M1 · GC 原语（rt 实现）

- `gc-copy`
- `gc-forward`
- `gc-scan-object`
- `gc-scan-frame`
- `gc-scan-segment`
- `gc-collect`

### M2 · 分配器

- bump from/to semispace；
- `alloc` 慢路径 → `gc-collect`；
- 翻转 `ap/lim`。

### M3 · roots

- scheme 段链/帧；
- globals；
- 常量 roots；
- prompt/continuation；
- 显式 root table。

### M4 · 编译器约束

- scheme lower 只把引用放 tracked 槽；
- 常量图 root 化；
- 禁止 static scheme 指针；
- `unsafe-borrow` 限制。

### M5 · 测试

- 移动后 `eq?` 保持；
- 闭包/free 变量；
- box/vector/string；
- continuation；
- 多次 GC；
- rt 栈不保活；
- raw 槽不扫描；
- 旧地址失效检测。

---

## 11. 待定

- semispace 大小/扩展；
- 大对象区；
- forward 编码；
- 栈段是否永远 immobile；
- 常量图是否全 heap；
- 分代/write barrier 以后是否加。
