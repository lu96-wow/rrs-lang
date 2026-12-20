# 02 · 值表示与槽分类

> 回答"一个值是什么、放在什么类别的槽里"。帧与段见 `03`，堆与对象见 `05`，控制流见 `04`。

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
- `rt` 的 `(ptr τ)` 是 typed pointer（8 字节 raw）；`struct`/`array` 是值聚合，占 raw 存储但不参与寄存器分配。
- `#f` 是立即数：不存在 null 指针歧义。
- tag 的**来源含义**：`000` = GC 指针（可追踪、可移动），`100` = 外来指针（不可追踪、不可移动）。**M13** 外来指针不是根、不被追踪、不被移动。跨界时用类型而非 tag 判定，见 `06 §2`。

---

## 2. 槽分类（`core-expr → core-expr`，lower 的前置）

### 2.1 三类

| 类 | GC 处理 | 用途 |
|---|---|---|
| `raw` | 永不扫描 | 机器字：返回地址、layout 指针、`rt` 的 `addr`/`(ptr τ)`/标量；`struct`/`array` 的聚合存储 |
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
  rt 的 addr / (ptr τ) / 标量槽            → raw
  rt 的 struct / array 存储                → raw（不参与 RA）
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

理由：只有"闭包"与"另一条写入路径"同时观察同一变量时才需要共享*可变位置*；单纯可变不需要 box，因为槽属于当前帧，延续恢复会复制它（05 §3）。

**M8** 不得扩大 `boxed?`。

---

