# 0034 · struct / array 改为值聚合；place 与 typed pointer

- **状态**：已实现（值聚合、typed pointer、字段级定值、lower/ABI；旧兼容形式已删除）
- **日期**：2026-12-12
- **关联**：`0011`、`0015`、`0017`、`0022`、`0023`、`0033`、`07 §2/§4`、`08 §4/§5/§6`、`03 §1`、`04 §3/§5`、`06 §1.2`、`13`
- **已修改的稳定文档**：`02-values.md`、`03-frames.md`、`04-control.md`、`06-primitives.md`、`07-rt-lang.md`、`08-pipeline.md`、`13-backend.md`、`14-engineering.md`、`design/README.md`
- **已修改的实现**：`types/`、`lang/rt/parse.rkt`、`lang/rt/typecheck.rkt`、`lang/rt/core-expr.rkt`、`lang/rt/flow-core.rkt`、`lang/rt/flow-cfg.rkt`、`lang/rt/lower.rkt`、`core/bir.rkt`、`core/verify.rkt`、`backend/emit.rkt`、`regalloc/`、测试、`runtime/rt/rt.rt` 与 `examples/rt/`

## 0. 一句话

`struct` / `layout-struct` / `array` 都成为**值聚合类型**：聚合值存放在帧槽/全局槽/参数槽/返回槽中，可以整体构造、赋值、按值传参、按值返回；字段、元素和指针解引用统一为 **place**；`get-addr` 返回 **typed pointer**。`layout-struct` 仍然表示“布局由外部规定”，但不再意味着“只能地址访问”。

## 1. 已确认的决策

| 编号 | 决策 |
|---|---|
| Q1 | **B**：`array` 也是值聚合，可整体赋值/传参/返回；没有隐式 array→ptr 退化 |
| Q2 | **B**：具名构造 `(make S (field expr) ...)`；不把位置构造作为主形式 |
| Q3 | **A**：引入 `(ptr S)`；`get-addr` 返回 `(ptr S)`；裸 `addr` 只用于 MMIO/FFI/边界 |
| Q4 | **A**：保留 `layout-struct` 名字，定义为“显式布局的值聚合” |
| Q5 | **B**：struct 做字段级定值；数组作为叶子存储，不参与逐元素定值分析（见 §6） |
| Q6 | **A**：聚合返回使用 hidden sret 指针；标量返回仍走 `a0` |

## 2. 当前状态与问题

当前 `struct` 只有布局身份，没有值语义：

```scheme
(struct Point ((x s64) (y s64)))
(define-var (Point p))
(set! (field-ref (get-addr p) Point x) 1)   ; 必须绕地址
```

`field-ref` 只允许标量/ptr/lambda-ptr 字段；聚合字段必须 `field-addr`。  
`verify` 明确拒绝 aggregate 参数、`i-mov`、`i-load`、`i-store`；`emit-call` 只复制标量；`i-ret` 只走 `a0`。

因此“聚合能落帧槽”在存储层已经成立，缺的是：

1. 聚合整体的值语义；
2. 不依赖地址的字段访问；
3. 聚合参数/返回值 ABI；
4. 构造与初始化；
5. 类型化指针与统一的 place 规则。

## 3. 值类别

```text
scalar    : b8..b64, addr, (ptr S), bool, lambda-ptr, val
aggregate : struct, layout-struct, array
```

- scalar 继续参与寄存器分配（raw 槽）。
- aggregate **只占存储**：帧槽、全局槽、参数槽、返回槽。
- aggregate 不参与寄存器分配。
- aggregate 表达式的结果是 **place**；在值上下文再复制到临时聚合槽。

这与 **R3** 的“静态类型决定槽类别”一致：

| 类型 | 槽类别 | 是否参与 RA |
|---|---|---|
| `val` | `value` | 否 |
| 标量 / `addr` / `(ptr S)` / `lambda-ptr` / `bool` | `raw` | 是（取址槽除外） |
| `struct` / `layout-struct` / `array` | `raw` | 否 |

**R4/R11 不变**：聚合内不得含 `val`；聚合只占 raw 区。

## 4. 类型与布局

### 4.1 `struct`

```scheme
(struct Point ((x s64) (y s64)))
(struct Line  ((a Point) (b Point)))
```

- 编译器按字段顺序自然对齐计算 offset/size/align。
- nominal type：不同 struct 即使布局相同也不相等。
- 是值聚合：可局部变量、参数、返回值、整体赋值、嵌套字段。

### 4.2 `layout-struct`

```scheme
(layout-struct Uart (size 4) (align 4) ((thr b8 0)))
```

- 使用者显式给出 size/align/offset。
- 仍然是值聚合，可以 `define-var`、整体复制、按值传参/返回。
- 主要用途仍是 ABI、MMIO、foreign 内存布局，但**不再强制地址访问**。
- `layout-bind` 仍然把变量存储钉到 layout 符号；`(get-addr x)` 返回 `(ptr S)`，类型不丢。

> `layout-struct` 的定位：**布局来源不同，不是访问模型不同。**

### 4.3 `array`

```scheme
(array τ n)
```

- 值聚合；`stride = align(sizeof(τ), alignof(τ))`，`sizeof = stride * n`。
- 可整体赋值、按值传参、按值返回。
- 元素可以是标量、`addr`、`(ptr S)`、`lambda-ptr`、嵌套 struct/array。
- 无隐式 array→ptr 退化；取地址用 `(get-addr a)`。
- 下标是 `b64`，不做边界检查。

### 4.4 类型取用

```scheme
(define-var (Point p))
(define-var ((ptr Point) pp))
(define-var ((array b8 16) buf))
(define-var ((array Point 4) points))
```

- 命名 struct 在类型位置直接写 `S`。
- 表面类型直接写 `S`；`(struct S)` 写法已删除。

## 5. Place 与 Value

### 5.1 place 语法

```text
place ::= var
        | (field-ref place field)
        | (index-ref place index)
        | (deref pointer)
        | (deref raw-addr S)        ; 裸 addr 的显式逃生口
```

### 5.2 规则

| 用法 | 语义 |
|---|---|
| place 在值上下文 | scalar：load；aggregate：复制到临时聚合槽 |
| place 作为 `set!` 目标 | scalar：store；aggregate：整体字节复制 |
| `(get-addr place)` | 取地址，不读值 |
| `(field-ref place f)` 的 base | place 上下文 |
| `(index-ref place i)` 的 base | place 上下文 |
| `(deref p)` 的 base | 指针值，必须 `(ptr S)` |

`(get-addr place)` 允许未初始化 place，因为不读取存储。

### 5.3 表面语法

```scheme
(field-ref p x)                    ; 读 p.x
(set! (field-ref p x) 3)           ; 写 p.x
(get-addr (field-ref p x))         ; &p.x

(index-ref a i)                    ; 读 a[i]
(set! (index-ref a i) 3)           ; 写 a[i]
(get-addr (index-ref a i))         ; &a[i]

(set! p (make Point (x 1) (y 2)))  ; 整体赋值
(set! a b)                         ; 数组整体复制
```

不存在兼容形式：旧的 3 参 `field-ref` / `index-ref`、`field-addr`、`index-addr`
以及裸 `ptr` 类型别名均已删除。raw 地址必须显式 `(deref raw S)`。统一写法：

```scheme
(field-ref place f)
(index-ref place i)
(get-addr place)
```

### 5.4 `set!`

`set!` 接受任意 place：

```scheme
(set! x v)
(set! (field-ref p f) v)
(set! (index-ref a i) v)
(set! (deref pp) v)                ; 整体写 pp 指向的聚合
```

聚合整体赋值是值复制；v1 使用前向字节复制，源/目标不得部分重叠（整体自赋值除外）。

## 6. 构造、初始化与定值

### 6.1 构造

```scheme
(make S (f e) ...)
(make-zero S)
(array-of τ e ...)
(make-zero (array τ n))
```

- `(make S ...)` 必须恰好覆盖所有字段一次；未知字段、重复字段、缺失字段都是错误。
- 字段按源码书写顺序求值。
- `(make-zero S)` / `(make-zero (array τ n))` 把全部字节（含 padding）清零。
- `(array-of τ e ...)` 的元素个数就是 `n`；类型检查要求 `n` 与上下文一致。
- 嵌套：

```scheme
(make Line
  (a (make Point (x 1) (y 2)))
  (b (make Point (x 3) (y 4))))

(array-of (array b8 2)
  (array-of b8 1 2)
  (array-of b8 3 4))
```

不在本轮引入位置构造 `(S e ...)`；以后可以作为 `make` 的糖。

### 6.2 `define-var`

```scheme
(define-var (Point p))                    ; 未初始化
(define-var (Point p) (make-zero Point))       ; 全零
(define-var (Point p) (make Point ...))   ; 构造
(define-var ((array b8 3) buf)
  (array-of b8 1 2 3))
```

### 6.3 定值

- scalar：沿用现有前向数据流定值。
- struct：**字段级**定值，递归到嵌套 struct。
  - `(make S ...)` / `(make-zero S)` / 整体赋值 → 所有字段已定值。
  - `(set! (field-ref s f) v)` → 只把 `s.f` 标记为已定值。
  - 读整个 `s` → 要求所有字段已定值。
  - 读 `s.f` → 只要求 `s.f` 已定值。
  - `if` 汇合 → 按字段求交集。
- array：作为叶子存储，不参与逐元素定值分析。
  - `index-ref` 的元素读写不做定值拒绝（未初始化读取是未定义行为，和 C 一致）。
  - 整体 array 值复制由 `array-of` / `make-zero` / 整体赋值产生；不额外追踪元素。
- `(get-addr ...)` 不读值，不触发定值检查。

## 7. 指针

### 7.1 类型

```scheme
(ptr S)
(ptr (array τ n))
addr                    ; 裸地址，MMIO/FFI/layout 边界
```

- `(ptr S)` 是 8 字节 raw 标量，但 check core 保留目标类型：`(ptr S)` 与 `(ptr T)` 不相等。
- 裸 `addr` 仍是 64 位无符号检查 core，用于 `layout-addr`、MMIO、外部 ABI。
- `addr` ↔ `(ptr S)` 用 `bitcast`（零成本）；`bitcast` 扩展到指针目标类型。

### 7.2 `get-addr`

```scheme
(get-addr p)                       ; p : Point        → (ptr Point)
(get-addr pp)                      ; pp : (ptr Point)  → (ptr Point)
(get-addr (field-ref p x))         ; p : Point        → (ptr s64)
(get-addr (index-ref a i))         ; a : (array τ n)  → (ptr τ)
```

`get-addr` 对 `(ptr S)` 的变量返回同一指针值；对 `deref` 返回其基指针。

### 7.3 `deref`

```scheme
(deref p)          ; p : (ptr S) → S 的 place
(deref raw S)      ; raw : addr   → S 的 place（显式逃生口）
```

```scheme
(field-ref (deref pp) x)
(set! (field-ref (deref pp) x) 3)
(set! (deref pp) (make Point (x 1) (y 2)))
```

可选糖（以后）：

```scheme
(-> pp x)          ; (field-ref (deref pp) x)
```

### 7.4 指针运算与空指针

- `ptr-add` / `ptr-sub` / `ptr-diff` 保持字节语义；本轮不引入按元素缩放的 typed pointer 算术。
- 需要 typed pointer 算术时，先 `(bitcast addr p)` 进入裸地址域，或后续增加 `ptr-add-elem`。
- typed null 的语法待定；`ptr-null` 目前仍返回裸 `addr`。

## 8. ABI

### 8.1 参数

- 聚合参数按值传递；实参/形参必须是完全相同的聚合类型。
- 调用者把聚合实参 materialize 到自己的临时聚合槽，再按字节复制到被调帧的参数槽。
- 被调方拿到的是独立副本；修改参数不影响调用者。
- 不做 layout-compatible 跨类型赋值；跨聚合类型复制由用户手动逐字段/逐元素实现。
- 参数槽偏移仍由 `layout.param-slot` 给出；聚合参数按 `sizeof` 占位。

### 8.2 返回

- 标量返回不变：`a0`。
- 聚合返回使用 **hidden sret 指针**：
  - hidden 参数追加在源级 formals 之后（推荐；具体位置在实现时由 `bir-code` 元数据记录）。
  - 调用者分配返回聚合临时槽，把 `(get-addr temp)` 作为隐藏实参传入。
  - 被调方把返回值复制到该地址；`i-ret` 不再走 `a0`。
  - 尾调用把当前函数的 hidden sret 指针继续传给目标函数。
- 直接调用、`lambda-ptr` 调用都使用同一约定；目标签名中的返回类型决定是否插入 hidden 参数。

### 8.3 调用者/被调者协议

- 聚合参数与返回都只通过槽复制，不进入参数寄存器。
- v1 使用前向字节复制；源/目标不得部分重叠（整体自赋值除外）。
- 尾调用参数先 stage 到高位临时槽，再写入目标参数槽，避免聚合复制覆盖源。

## 9. BIR 与 lowering

### 9.1 新增指令

```racket
(i-copy-at dst src size)   ; dst/src 是放地址的槽；按字节复制
(i-zero dst type)          ; 聚合槽清零
```

- `i-copy-at` 从 `dst`/`src` 两个地址槽指向的内存逐字节复制 `size` 字节。
- `i-zero` 把整个聚合槽（含 padding）清零。
- 两者都不参与寄存器分配。

### 9.2 字段 / 元素

- scalar 字段：算地址 + `i-load` / `i-store`。
- aggregate 字段：算地址；整体复制时用 `i-copy-at`。
- 数组元素：`base + index * stride`，然后 scalar load/store 或 aggregate copy。
- `i-load` / `i-store` 仍然只用于 scalar；不允许 aggregate。

### 9.3 构造

```text
(make S (f e) ...)
  → temp aggregate slot
  → 逐字段 store / copy
  → 结果 place = temp slot
```

`make-zero` → `i-zero`。  
`array-of` → temp aggregate slot + 逐元素 store/copy。

### 9.4 赋值 / 传参 / 返回

- 整体赋值：只允许完全相同的聚合类型；`i-copy-at` 是内部同类型复制，地址由 place 计算。
- 聚合实参：`emit-call` 按字节复制到被调参数槽。
- 聚合返回：被调方按字节复制到 hidden sret 指向的槽；返回类型必须与目标槽完全一致。
- `i-mov` 仍只用于标量；`verify` 继续拒绝 aggregate 的 `i-mov` / `i-load` / `i-store`。

### 9.5 寄存器分配

- 聚合槽不进入 RA 候选。
- 字段读出的 scalar 临时槽仍可 RA。
- 聚合槽被取地址不需要特殊处理，因为它本来就不参与 RA。
- `i-copy-at` / `i-zero` 只操作存储，不涉及 home 寄存器。

## 10. 对现有代码的影响

| 层 | 变化 |
|---|---|
| `types/type.rkt` | 新增 `(ptr S)` kind/info；`type->check-core` 保留指针目标；struct/array 仍是 raw aggregate |
| `lang/rt/parse.rkt` | `make` / `make-zero` / `array-of`；2 参 `field-ref` / `index-ref`；`deref`；`set!` 接受任意 place |
| `lang/rt/typecheck.rkt` | place 推断、构造检查、聚合赋值/传参/返回、字段级定值 |
| `lang/rt/core-expr.rkt` | place 节点；aggregate 构造/复制；field/index 不再只服务 scalar |
| `lang/rt/flow-core.rkt` | 聚合临时槽；place 求值；整体复制；sret 调用 |
| `lang/rt/lower.rkt` | `i-copy-at` / `i-zero`；聚合参数/返回；字段/元素地址 |
| `core/bir.rkt` | `i-copy-at` / `i-zero`；call/ret 的聚合元数据 |
| `core/verify.rkt` | 允许聚合 slot/参数/返回值；新增 `i-copy-at` / `i-zero` 校验；`i-mov` 仍拒绝聚合 |
| `backend/emit.rkt` | 聚合参数复制、sret 返回、`i-copy-at` / `i-zero` 发射 |
| `regalloc/` | 聚合槽继续排除；scalar 字段临时槽可分配 |
| `examples/rt/` | 改为值聚合写法；MMIO 保留裸地址入口 |

## 11. 迁移

- 旧 3 参 `field-ref` / `index-ref`、`field-addr`、`index-addr`、裸 `ptr` 类型别名、
  `(struct S)` 类型写法、`ptr->b64` / `b64->ptr` 均已删除。
- 统一使用：
  - `(field-ref place f)`
  - `(index-ref place i)`
  - `(get-addr place)`
  - `(deref pointer)`
  - `(make S ...)` / `(make-zero S)` / `(array-of τ ...)`

## 12. 需要新增/修改的不变量

建议在稳定文档中新增或修订：

| ID | 内容 |
|---|---|
| R3 | 修订：scalar / aggregate 分类；aggregate 只占 raw 存储、不参与 RA |
| R10 | 修订：struct 字段级定值；array 作为叶子存储不参与逐元素定值 |
| R11 | 保持：聚合只占 raw 区、按 align 对齐、不得含 `val` |
| R18 | 聚合值语义：赋值/传参/返回复制；无隐式 array→ptr 退化 |
| R19 | 聚合槽不参与 RA；`i-copy-at` / `i-zero` 是聚合整体操作 |
| C13 | 标量返回经 `a0`；聚合返回经 hidden sret 指针 |
| C14 | 聚合参数按值复制到被调参数槽；尾调用转发 sret |

## 13. 待定 / 后续

1. `layout-struct` 是否改名为 `abi-struct` / `extern-struct`（保留别名）。
2. typed pointer 的算术：`ptr-add` 字节语义 vs 后续 `ptr-add-elem`。
3. typed null 语法。
4. ~~`field-addr` / `index-addr` / 3 参 `field-ref` 的弃用时间~~：已删除。
5. array 定值规则是否要从“叶子存储”升级为常量下标逐元素追踪。
6. hidden sret 参数的具体位置与 `code-desc` 元数据格式。
7. ~~聚合复制是否调用 `memmove`~~：不提供 memmove；只保证同聚合类型整体赋值，重叠/跨类型由用户手动实现。
8. `scheme` profile 的 record 与本变更的边界（本变更只作用于 `rt` 的值聚合）。

### 13.1 Step 3–4 已落地（2026-12-12）

已实现并通过全部 compiler 测试：

- `(ptr S)` 类型：`ptr-to-type` / `typed-ptr-target`、datum 往返、
  check core 保留 pointee、`addr`/typed ptr 通过 `bitcast` 显式转换；
- `parse`：`make` / `make-zero` / `array-of` / `deref`、2 参 `field-ref` /
  `index-ref`、`get-addr` 任意 place；
- `typecheck`：构造字段覆盖检查、typed place 推断、`deref`、`addr-of`、
  聚合赋值/参数/返回值、typed pointer 的 `bitcast`；
- `flow-core` / `flow-cfg` / `optimize`：聚合构造、`f-zero`、`f-deref`、
  `f-addr-of`、`f-lderef`；嵌套 place 的赋值保留 place 链；struct 字段级
  定值（数组作为叶子存储豁免）；
- `lower` / BIR：`i-copy-at` / `i-zero`、聚合整体赋值/参数/返回、
  hidden sret 参数与尾调用转发、字段/元素地址复制；
- `backend/emit`：字节级聚合复制/清零、跨帧参数复制、sret 返回；
- `verify` / `liveness`：聚合参数与返回、`i-copy-at` / `i-zero`；
- 新增 `compiler/tests/rt-aggregate-syntax-test.rkt` 与
  `compiler/tests/rt-aggregate-lower-test.rkt`；
- 手工 QEMU 验证：按值传参修改副本、整体赋值、嵌套 struct、array 字段、
  aggregate return / tail return 输出符合预期。

## 14. 验收

新增/修改测试至少覆盖：

- 局部 struct：构造、字段读、字段写、整体赋值。
- 嵌套 struct：`make`、字段访问、`get-addr` 字段。
- struct 内 array 字段：构造、元素读写、整体复制。
- array 值聚合：`array-of`、整体赋值、传参、返回。
- 按值传参：被调方修改参数不影响调用者。
- 按值返回：标量返回 + 聚合返回 + 尾调用聚合返回。
- 指针：`get-addr`、`(ptr S)`、`deref`、字段访问、整体写。
- `layout-struct`：MMIO 地址访问仍可用；局部值复制也可用。
- 定值错误：读未初始化 struct 字段；未初始化整体读；`if` 汇合字段缺失。
- 类型错误：`make` 缺字段/重复字段/未知字段/错误类型；`val` 作为聚合字段；typed pointer 目标不匹配。
- 旧examples迁移后，QEMU e2e 输出不变。

## 15. 文档与示例同步

- 稳定文档已合并：`02`/`03`/`04`/`06`/`07`/`08`/`13`/`14`、`design/README.md`。
- 已删除旧兼容形式：3 参 `field-ref` / `index-ref`、`field-addr` / `index-addr`、
  裸 `ptr` 类型别名、`(struct S)` 类型写法、`ptr->b64` / `b64->ptr`。
  raw 地址只能显式 `(deref raw S)`，pointer/address 转换只能 `bitcast`。
- `examples/rt/*` 已改为 typed place / `deref` / `make-zero` / `array-of` 写法。
- 新增 `examples/rt/value-struct.rt`：覆盖 `make`、`make-zero`、整体赋值、嵌套 struct、
  按值传参、aggregate return、aggregate tail return；QEMU 输出 `ABAB`。
- `compiler/tests/program-test.rkt` 增加 `value-struct.rt` 的编译检查。
