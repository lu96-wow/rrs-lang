# 0011 · 控制流、作用域与运行时外置（临时重构）

- **状态**：草案（讨论中；Q1–Q10 已定）
- **日期**：2026-12-10
- **性质**：临时重构记录。先统一问题与边界，再把决定逐步升格进 `stable/`。
- **关联**：`01`（letrec/S5）、`04`（返回/尾调用）、`07`（rt 语法）、`08`（typecheck/BIR）、`12`（provide/require/作用域）、`13`（后端）、`14`（工程边界）、`T1`、`T5`

---

## 0. 一句话

把 `rt` 从“AST 递归 + 平铺 BIR + 编译器内置特殊形式”改成：

> **两层 CFG（core / BIR） + letrec 作用域 + 尾位置返回 + 最小原语 + 运行时库外置链接**

本文件先记录问题、建议决定、迁移顺序和未决问题；未接受的条目标为“待定”。

### 0.1 已定结论（2026-12-10）

| 问题 | 决定 |
|---|---|
| Q1 | 引入 ANF/flow-core，core CFG 建在它上面 |
| Q2 | 支持显式 `return` + 尾位置隐式返回 + 所有路径返回；尾调用本轮完整实现 |
| Q3 | 绑定与初始化分开：名字全量绑定（letrec 语义），初始化严格按源码顺序；模块间按拓扑序 |
| Q4 | `require`/`provide` 只允许 module body 的顶层任意位置 |
| Q5 | `trap` / `memcpy` / `memset` 移出编译器，作为 runtime 库代码参与链接 |
| Q6 | runtime 库显式 `(require rt)`；编译器内部检查直接引用 `rt.trap` |
| Q7 | `load`/`store` 采用 `(load τ p off)` / `(store τ p off v)` |
| Q8 | 本轮实现最小 `asm`；完整功能与架构后补 |
| Q8a | `alloc` 移出编译器：独立库目录 `runtime/alloc/`，用 `asm` + `load/store` 实现；rt 不生成 `i-alloc` |
| Q8b | `asm` 用独立分析层 `compiler/vasm/`；vreg 参与 CFG/寄存器分配；禁止 `b`/`j` 等控制转移，先做静态直线块 |
| Q9 | `return` 后不可达代码保留语义，但不生成 |
| Q10 | 删除裸 `(τ name)` / `(define (τ name) init)`，只保留 `define-var` / `define-fun` |

---

## 1. 问题清单

| # | 问题 | 当前状态 | 为什么必须改 |
|---|---|---|---|
| Q1 | 没有控制流图 | typecheck 用 AST 递归 + `check-da!`；lower 直接平铺 BIR；backend 直接扫指令列表 | 定值、返回路径、尾位置、不可达、safepoint/no-alloc 都缺少统一事实来源 |
| Q2 | 返回语义不完整 | 只有显式 `return` 生效；函数体最后表达式被丢弃；非 `unit` 函数漏 `return` 不报错，静默 `(ret #f)` | 会生成错误代码，且“尾位置返回”无法成立 |
| Q3 | 没有真正的 letrec 作用域 | module 第一遍登记顺序受 struct 顺序影响；局部 `let` 是并行的；`define-var` 初始化不能前向引用 | 用户要求顺序无关、同一局部 |
| Q4 | `require` / `provide` 位置受限 | `12` 要求“可静态识别的顶层形式”；实现能扫任意位置，但没有明确语义 | 用户要求任意位置，且不能破坏依赖图 |
| Q5 | `trap` / `memcpy` / `memset` 是编译器内置或半内置 | `trap` 同时是语言原语、BIR `i-trap`、`rt.trap`；`memcpy/memset` 只登记未实现 | 语言语义与运行时实现耦合；库无法替换/演进 |
| Q6 | 启动与 UART 在 backend 内置 | `_start` 直接写 `0x10000000`，并直接引用 `rt.put-char` / `rt.exit` | boot glue 与运行时库边界不清 |
| Q7 | 声明语法上下文敏感 | 文档有裸 `(τ name)` / `(define (τ name) init)`；实现只认 `define-var`，且裸声明路径会报错 | parser、工具、未来宏都难处理 |
| Q8 | `set!` 的类型被忽略 | `(set! (τ x) e)` 只取 `x`，不校验 `τ` | 静默接受错误类型 |
| Q9 | 聚合 / `val` 限制没有前移 | struct 字段、array 元素、形参、返回值、整体赋值未在声明处拒绝 | 到 lower 才以 8 字节 `mov` 等方式失败 |
| Q10 | `image-size` / `image-align` 实现错误 | parse 接受三种；lower 只取符号，全部当 `image-addr` | 布局常量错误 |
| Q11 | `asm` 是半成品 | parse 能进；typecheck 只取第一个 out；lower/emit 报未实现 | 语法承诺与实现不一致 |
| Q12 | `return` 后的不可达代码 | 仍检查、仍生成，末尾可能再补 `ret #f` | 死代码、误导；与 CFG 冲突 |
| Q13 | 模块类型顺序 | struct 类型按源码顺序进 `type-env`，前向类型引用会失败 | 与“模块 letrec/顺序无关”冲突 |
| Q14 | 错误没有 srcloc | rt parse 大量 `errorf` 不带位置 | 语法重构后更难调试 |

---

## 2. 两层 CFG

### 2.1 层 1：core CFG（高层）

**位置**：parse 之后、typecheck/lower 之前或之中。  
**建议文件**：

```
compiler/common/cfg.rkt        ; 通用 CFG 结构、worklist、可达性、支配/后支配（按需）
compiler/rt/core-cfg.rkt       ; core-expr -> core CFG + 高层分析
```

**输入**：`rt-module` 的 `define-fun-expr` / 块 / 表达式。  
**输出**：每个函数一张 CFG；节点是基本块，边是 `jump` / `branch` / `fallthrough`。

建议节点形状（记录只是草案）：

```racket
(struct cblock (id stmts term) #:transparent)
;; stmts : (listof cstmt)
;; term  : (jump id) | (branch expr id id) | (return expr|#f)
;;       | (trap expr) | (fallthrough) | (tailcall expr)

(struct cstmt (kind ...) #:transparent)
;; kind : define | assign | eval | ...
```

**构造规则**：

- 函数入口是 entry block；函数体最后一个表达式按尾位置规则合成 `return`。
- `begin` / `let` / `letrec`：顺序展开；定义分配槽但不产生运行期指令。
- `if`：`branch` 到 then/else，两个分支汇合到 join。
- `if` 在值位置：两个分支把结果写入同一个临时 key，再 jump join。
- `while`：head、body、exit 三个块；body 末尾回边到 head。
- `return` / `trap`：终止块，无后继。
- `call` / `prim`：简单语句；操作数先求值到临时 key（这一步等价于 ANF）。
- `return` 的值为 call 时，标记为候选尾调用。

**高层分析**：

1. **可达性 / 不可达代码**（Q12）。
2. **定值数据流**：`IN[b] = ⋂ IN[pred]`；`while` 头定点；取代当前 `check-da!`（Q1/Q3）。
3. **所有路径返回**：非 `unit` 函数从 entry 到 exit 的每条路径都必须经过 `return` / `trap` / `never` 调用（Q2）。
4. **尾位置标记**：给 `return` 的 call 或函数尾 call 打 `tail?`（Q2）。
5. **`never` 传播**：返回类型 `never` 的调用是终止块（供 `rt.trap` / `rt.exit` 使用）。
6. 将来可加：`with-no-alloc` 的 core 层检查、借用逃逸检查。

**已定**：先引入一个 ANF/flow-core IR，core CFG 建在它上面。

- flow-core 中每个控制形式只出现在语句位置；值位置的 `if`/`begin`/`let` 先拆成临时 key。
- 这样基本块边界、求值顺序、尾位置、定值分析都有唯一事实来源。
- lower 直接消费 flow-core/core CFG，不再重复做 AST 递归调度。
- ANF 是编译器内部表示，不成为用户可见语法。

### 2.2 层 2：BIR CFG（低层）

**位置**：lower 之后、emit 之前。  
**建议文件**：

```
compiler/bir/bir-cfg.rkt       ; BIR -> BIR CFG + 低层分析
```

**输入**：`bir-code` 的平铺 `instrs`。  
**切块规则**：

- `i-label` 开始新块。
- 终止指令：`i-jump`、`i-brz`、`i-brnz`、`i-ret`、`i-tailcall`、`i-trap`。
- 非终止指令：`i-const`、`i-mov`、`i-binop`、`i-cmp`、`i-load`、`i-store`、`i-addrof`、`i-addr`、`i-global-get`、`i-global-set`、`i-call`、`i-alloc`、`i-asm`。
- `i-brz` / `i-brnz` 有 taken + fallthrough 两条边；普通块有 fallthrough 到下一个 label。

**低层分析**：

1. **结构校验**：label 唯一、目标存在、无 fallthrough 到数据、不可达块。
2. **safepoint / no-alloc**：`with-no-alloc` 区内不得出现 `i-alloc` 或可分配 `i-call`；需要“是否可能分配”的数据流。
3. **活值 / 槽复用**：临时槽 liveness，后续寄存器分配或槽复用。
4. **GC 栈映射**：每个 safepoint 的 value 槽 live 集合（future）。
5. **尾调用合法性**：目标帧大小 ≤ 源帧大小、参数复制安全（`04 §5`）。
6. **块顺序 / fallthrough**：给 backend 的块布局提供稳定顺序。
7. **asm 边界**：`i-asm` 是单个 CFG 节点；`in/out/inout` 贡献边界 use/def，块内 `temp` 不产生 BIR 边；具体摘要由 `vasm/api` 提供。
8. 分支松弛、循环识别（后续）。

**BIR 仍是规范数据**：CFG 是派生分析，不进入 `bir-module` 的序列化契约；需要 dump 时给 `cfg->datum`，但跨层只传 BIR。

### 2.3 为什么必须是两层

- core CFG 有类型、key、作用域、`if`/`while`/`letrec` 语义；
- BIR CFG 有槽、label、call/alloc/asm、safepoint；
- 把两者混成一张图会让“定值”和“活值”共用错误抽象；
- 两层都依赖 `common/cfg.rkt` 的通用算法，但不共享节点类型。

---

## 3. 返回与尾位置

### 3.1 语义决定（已定）

1. **显式 `return` 保留**，类型为 `never`，是终止指令。
2. **尾位置返回**：函数体最后一个表达式（以及 `begin`/`letrec` 的最后一个表达式、`if` 的两个分支）自动成为隐式 `return`。
3. **非 `unit` 函数**：尾位置表达式类型必须等于返回类型，或是 `never`；否则报错。
4. **`unit` 函数**：尾位置表达式按语句求值，值丢弃；隐式 `return` 无值。
5. **`return` 的值位置**：如果值是 call，则该 call 是候选尾调用；`(return (f ...))` 与 `f` 在函数尾位置等价。
6. **`while` 不传播尾位置**：`while` 的结果是 `unit`；非 `unit` 函数若以 `while` 结束且无其他返回路径，报“缺少返回”。
7. **所有路径返回**：由 core CFG 判定；`return` / `trap` / `never` 调用终止路径。
8. **不可达代码**：CFG 标记；保留语义，但**不生成**代码（已定）。

### 3.2 尾位置定义

```text
tail(函数体最后一个表达式)
tail((begin e1 ... en))            -> tail(en)
tail((let e1 ... en))              -> tail(en)      ; 局部定义区同样适用
tail((if c t e))                   -> tail(t) ∧ tail(e)
tail((return e))                   -> e 是 tail-call 位置
tail(其他)                         -> 否
```

`while` body 不是尾位置；body 内可以出现显式 `return`。

### 3.3 例子（修正形参类型后）

```scheme
;; 隐式尾返回
(define-fun wow ((b8 a) (b8 b)) b8
  (+ a b))

;; if 两个分支都是尾位置
(define-fun wow ((bool c) (b8 a) (b8 b)) b8
  (if c a b))

;; 显式 return；后面的代码是 CFG 不可达
(define-fun wow ((b8 a) (b8 b)) b8
  (return a)
  ...)
```

重构后：

- 第一个生成 `return (+ a b)`；
- 第二个在 then/else 各自 `return`；
- 第三个 `return a` 是终止块，`...` 不可达。

### 3.4 尾调用

BIR 已有 `i-tailcall`，但当前 lower 从不生成、emit 未实现。

**已定：本轮完整实现尾调用**。

1. core CFG 标记 `tail?`：函数尾位置的 call、`return` 的值位置 call。
2. lower 对这些 call 生成 `i-tailcall`。
3. backend 按 `04 §5` 实现 `i-tailcall`：覆盖本帧 layout、复制参数、`jmp` 目标入口，`sfp` 不变。
4. BIR CFG 校验尾调用合法性：目标帧大小 ≤ 源帧大小、参数复制不破坏源槽、无 safepoint 夹在建帧与跳转之间。
5. 失败时明确报错，不回退成普通调用（避免静默变慢/爆栈）。

---

## 4. 作用域与 letrec

### 4.1 两个作用域层

| 层 | 内容 | 绑定顺序 |
|---|---|---|
| module scope | 类型、变量、函数、`require` 导入、`provide` 目标 | **顺序无关** |
| local scope | `let` / `begin` / `while` 块里的 `define-var` | **顺序无关** |

局部函数当前不允许；若将来允许，局部定义也按 letrec 绑定语义处理（所有函数名先绑定，再检查 body）。

模块级初始化的**运行期顺序**另见 §9.1；名字解析本身与顺序无关。

### 4.2 module scope

目标：

1. 先收集所有 `struct` / `layout-struct` 的类型名，再解析字段类型；
2. 再收集所有 `define-fun` 签名与 `define-var` 类型；
3. 安装所有 `require` 导入（位置无关）；
4. 最后检查函数体、变量初始化、`provide` / `layout-bind`。

**绑定与初始化是两个阶段**：

- 绑定阶段：所有 module 级名字（类型、变量、函数、导入）一次进入 module scope，顺序无关；
- 初始化阶段：所有 `define-var` 的 initializer 按**源码顺序**执行，不按依赖排序；
- 模块之间：provider 先于 dependent（拓扑序），同一模块内再按源码序；
- 初始化统一进 `rt.__init`（或等价的启动序列），在 `main` 之前完成；
- 直接读取本模块中尚未初始化的全局变量 ⇒ 编译错误；经函数调用间接读取 ⇒ 按 C 语义由程序员负责（编译器不做跨过程初始化分析）。

结果：

```scheme
(define-fun f () s64 (return (g)))
(define-fun g () s64 (return 1))
```

合法，与顺序无关。

```scheme
(struct A ((b (struct B))))
(struct B ((x s64)))
```

是否允许？若所有类型名先收集，可以解析；但 `A` 按值包含 `B` 仍要求 `B` 的布局先完成。建议：

- 允许类型名前向引用；
- 禁止按值递归（`A` 含 `B`，`B` 含 `A`）；
- `ptr` 可以打破递归，但当前 `ptr` 无类型，不存在 `(ptr A)`。

### 4.3 局部 letrec

**已定：局部符号表统一为 letrec 绑定语义，但不新增语言级 `letrec` 形式。**

这是“编译器可见局部符号”的设计，不是用户可见的 letrec 语法：

- 语言表面仍是 `let` / `define-var` / `begin` / `while`；
- 编译器建立局部符号表时，先把该局部定义区的所有名字绑定，再检查 initializer 和 body；
- 所有 initializer 和 body 都能看到全部名字；
- 初始化按源码顺序执行；
- 读取尚未初始化的绑定由 core CFG 的定值分析报错；
- 同名重复定义在同一局部定义区报错；嵌套 scope 可遮蔽外层。

不引入 `letrec` 关键字，也不把语言 `let` 改成 Scheme 的 letrec 宏；变的只是编译器的局部符号绑定规则。

### 4.3.1 局部初始化阶段（与绑定分开）

局部定义区同样分两阶段：

1. **绑定阶段**：该 `let` / `begin` / `while` body 的所有 `define-var` 名字先进入同一局部 scope；
2. **初始化阶段**：所有 initializer 按**源码顺序**执行，slot 在绑定阶段已分配。

因此：

```scheme
(let (((s64 a) b)
      ((s64 b) 1))
  ...)
```

名字都能看到，但 `a` 的 initializer 读取 `b` 时 `b` 尚未初始化；core CFG 的定值分析报错。

初始化顺序**不做依赖排序**，也不做拓扑排序；要改变结果就调整源码顺序。

跨函数间接读取（initializer 调用一个函数，该函数读取尚未初始化的全局变量）不在局部定值分析范围内，按 C 语义由程序员负责。

### 4.4 module 的 `require` / `provide` 任意位置

**已定：只允许 module body 的顶层任意位置。**

- `require` / `provide` 可以出现在 module body 的任意**顶层**位置；
- 它们仍然只影响 module scope，不产生局部绑定；
- module graph 在 parse 之前预扫描整个 body 收集所有 `require`；
- `provide` 在所有定义/导入安装之后统一解析，允许指向后面才出现的定义；
- `require` 冲突、`provide` 未定义名仍然全局报错；
- module 顶层的 `begin` 先展平，再识别 `require` / `provide`。

不允许它们出现在 `letrec` / `while` / 表达式内部；那会引入“局部模块协议”，与 `12` 的静态依赖图冲突。

### 4.5 `12` 需要改的条款

- `12 §2` 的“必须可静态识别的顶层形式”改为“可在 module body 任意顶层位置，依赖图预扫描”；
- 明确 `require` / `provide` 不在局部 scope 生效；
- 明确 `provide` 的前向引用合法；
- 明确 module scope 的 letrec 语义（与 `01 S5` 对齐）。

---

## 5. 运行时外置：最小原语 + 库

### 5.1 原则

编译器只保留**不可再降的机器操作**；其余用 `rt` 写成普通 module，参与链接。

建议的 primitive floor：

| 类 | 保留为原语 | 理由 |
|---|---|---|
| 标量算术/位运算/比较/移位 | 保留 | 直接映射指令；可由后端内联 |
| `load` / `store` | 保留，需明确 `τ`/宽度 | 库实现 `memcpy`/`memset` 的基础 |
| `ptr-add` / `ptr-sub` / `ptr-diff` | 保留 | 地址运算 |
| `&` / `field-addr` / `index-addr` | 保留（语法/降级） | 取地址与布局 |
| `sizeof` / `alignof` / `offsetof` / `array-bytes` | 保留（编译期折叠） | 常量 |
| 转换 | 保留 | 机器语义 |
| `asm` | 保留（最小） | syscall/CSR/trap/固定寄存器的逃生口 |
| `alloc` | 移出 | 独立库 `runtime/alloc/`；用 `asm` + `load/store` 实现；rt 不生成 `i-alloc` |

### 5.2 移出编译器内置

| 名字 | 新位置 | 说明 |
|---|---|---|
| `trap` | `runtime/rt/rt.rt` 的 `define-fun trap ((s64 code)) never` | 用 `asm` 实现 `ebreak`/`ecall`/自旋；语言层不再有 `trap` 特殊形式 |
| `memcpy` | `runtime/rt/mem.rt`（或 `rt.rt`） | 用 `load b8` / `store b8` 循环 |
| `memset` | 同上 | 同上 |
| `put-char` / `exit` / `underflow` | 已在 `runtime/rt/rt.rt` | 保持库实现 |
| `_start` 的 UART | `runtime/rt/boot.rt` 的 `rt.init` / `rt.boot` | backend 只保留最小启动 stub，调用库 |
| 除零/`INT_MIN/-1` 检查 | backend 生成对 `rt.trap` 的调用 | 不再生成语言级 `i-trap` 或只保留内部 `i-trap` 指向库 |

### 5.3 `trap` 作为库函数的影响

- 调用 `trap` 的结果类型是 `never`；
- core CFG 把“返回类型为 `never` 的调用”视为终止路径；
- 因此 `(define-fun f () s64 (trap 7))` 合法，且不需要显式 `return`；
- backend 的除零检查可以直接生成对 `rt.trap` 的调用，或保留内部 `i-trap` 但目标符号是 `rt.trap`。

### 5.4 库的可见性

需要决定：

- 用户 module 是否自动获得 `rt` 库的 `provide`？
- 还是必须显式 `(require rt)`？

**已定：显式 `(require rt)`。**

- 用户源码通过 `(require rt)` 获取 `trap` / `memcpy` / `memset` 等语言可见函数；
- 编译器内部生成的检查直接引用 `rt.trap` 符号，不经过源码导入；
- `_start` 由 backend 生成最小 stub，调用 `rt.init` / `rt.boot`；
- runtime library 的 path `rt` 保留，用户不能定义同名 module。

不把 runtime 库自动导入 module scope；需要时显式 `require`，保持“库不是编译器内置语义”。

### 5.5 `load` / `store` 语法

当前 `06` 的签名是 `(size, ptr, off) → τ`，但 rt 的类型需要显式。建议二选一：

```scheme
(load τ p off)        ; 宽度由 τ 决定
(store τ p off v)
```

或：

```scheme
(load <size> p off : τ)   ; 不推荐，语法更重
```

**已定：采用第一种**；`memcpy` 用 `(load b8 p i)` / `(store b8 p i v)`。

### 5.6 vasm：独立分析层

**位置**：vasm block 在 lower 时嵌入 `i-asm`；vasm 的校验、liveness、寄存器分配在 BIR CFG 与 emit 之间执行。`asm` 不再由 parser/backend 各自解释，而是进入独立的 `vasm` 表示与分析层。

建议目录：

```
compiler/vasm/
  api.rkt          ; 层门面
  model.rkt        ; vreg、指令、effects、bind
  validate.rkt     ; 直线块校验；禁止 b/j/label；vreg 定值；fixed-reg 唯一
  analysis.rkt     ; use/def、边界摘要、线性 liveness、clobber
  regalloc.rkt     ; vreg -> physical reg；fixed-reg 约束
```

依赖方向：

```text
common ← vasm ← bir ← backend
```

- `bir/` 的 `i-asm` 持有一个 vasm block；`bir-cfg` 通过 `vasm/api` 取边界 use/def 与 clobber。
- `backend/` 通过 `vasm/api` 做 asm 块的寄存器分配与物理发射。

**vreg 的作用域与 CFG 参与方式**：

- `in` / `inout`：在块入口读 BIR 槽，参与 BIR CFG 的 use 集；
- `out` / `inout`：在块出口写 BIR 槽，参与 BIR CFG 的 def 集；
- `temp`：只在当前 asm block 内活跃，参与 vasm 的线性 liveness 与寄存器分配；
- **vreg 不跨 BIR 基本块**；需要跨块虚拟寄存器时另做完整的 vreg BIR 层，不在本轮。

**静态块约束（本轮）**：

- 禁止 `b` / `j` / `beq` / `bne` / `jal` / `jr` 等一切控制转移；
- 禁止 label；
- 禁止块内 `call`（先保持纯直线；需要慢路径时后续再定）；
- 允许 `move`、`li`、`la`、算术/位运算/移位、`cmp`、`load`、`store`、`fence`、`ecall`、`ebreak`、`fixed-reg`；
- `effects` 必须覆盖实际内存/trap 效果；
- 每个 vreg 首次使用前必须已定义；`out` / `inout` 在块尾必须已赋值；
- `fixed-reg` 同一物理寄存器不得绑定两个 vreg。

### 5.7 allocator 库：`runtime/alloc/`

`alloc` 不再作为编译器原语，也不由 rt lower 生成 `i-alloc`。

建议目录：

```
runtime/alloc/
  README.md
  alloc.rt        ; module alloc；提供 alloc / alloc-reset 等
  gc.rt           ; 后续 GC
```

- allocator 用 `asm` 读取/更新 `ap` / `lim`（固定寄存器 `s10` / `s9`），用 `load` / `store` 写对象内存；
- 用户显式 `(require alloc)`；
- 启动时由 `_start` / `rt.init` 设置 heap 起止；allocator 从固定寄存器或 image-map 符号读取；
- 本轮只做 bump 分配；慢路径/GC 由后续库扩展；
- `i-alloc` 只保留给 `scheme` 的分配点（若仍需要），rt 不生成。

---

## 6. 语法收口（顺带修）

| 语法 | 决定 |
|---|---|
| 裸 `(τ name)` | 删除；只保留 `define-var` / `define-fun` |
| `(define (τ name) init)` | 删除；变量只走 `define-var` |
| `set! (τ name)` | 改为 `(set! name e)`；`τ` 由声明决定 |
| `let` | 保持表面形式；局部符号表按 letrec 绑定语义处理（§4.3） |
| `if` 语句位置 | 不强制 `join`；避免语句位置的 `if` 因分支类型不同报错 |
| aggregate / `val` | 在声明/形参/返回值/整体赋值处拒绝 |
| `image-size` / `image-align` | 修 lower，按 kind 取布局值 |
| `trap` | 移出语言特殊形式，改库函数 |
| `memcpy` / `memset` | 移出编译器，改库函数 |
| `asm` | 本轮实现最小子集；完整功能/架构后补 |
| 不可达代码 | CFG 标记；保留语义但不生成 |
| srcloc | parse 尽量保留 syntax，错误带位置 |

---

## 7. 迁移顺序

每一步结束都要求现有测试全绿；路径改动与行为改动分开提交。

| 阶段 | 动作 | 验收 |
|---|---|---|
| 1 | 写本文件；补返回/作用域/尾位置的失败测试 | 测试先红，问题可见 |
| 2 | 作用域：module 类型/签名/导入全量预扫描；局部定义区 letrec 绑定；绑定与初始化两阶段；`require`/`provide` 任意顶层位置 | 前向引用、顺序无关测试通过 |
| 3 | core CFG：构造 + 可达性 + 定值；替换 `check-da!` | 定值测试与旧行为一致 |
| 4 | 返回/尾位置：隐式尾返回、所有路径返回、`return` 类型 `never`、不可达 | 三类例子通过 |
| 5 | 尾调用：core 标记 `tail?`；lower 生成 `i-tailcall`；backend 实现 `04 §5` | 递归尾调用栈不增长 |
| 6 | BIR CFG：结构校验 + 不可达 + no-alloc | BIR 测试 + no-alloc 测试 |
| 7 | vasm：独立层、直线块校验、vreg liveness、寄存器分配 | asm 块可发射；非法 b/j/label 报错 |
| 8 | 运行时外置：`trap`/`memcpy`/`memset` 移库；`load`/`store` 原语；boot stub；`runtime/alloc/` | 不依赖编译器内置也能链接；alloc 由库提供 |
| 9 | 语法收口：`set!`、声明糖、`image-*`、aggregate/val 检查 | 语法测试 |
| 10 | 清理 `check-da!`、旧 `trap` 路径、旧 `i-alloc` 路径 | 删除死代码 |

---

## 8. 不变量影响

| ID | 影响 |
|---|---|
| **S5** | 从 scheme 扩展到 rt 的 module/local 作用域 |
| **R9/R10** | typecheck 的定值检查改由 core CFG 驱动；新增“所有路径返回” |
| **R13** | BIR 不变；新增 BIR CFG 作为派生分析 |
| **C3/C5** | 尾调用/建帧的 safepoint 约束由 BIR CFG 检查 |
| **R6** | `with-no-alloc` 从设计条目变成可检查分析 |
| **E8** | 不变：度量 → link → encode |
| **S10/L3** | CFG 遍历与 worklist 必须确定性；不得依赖 hash 顺序 |

---

## 9. 决定状态

### 已定

1. core CFG 建在 **ANF/flow-core** 上。
2. 局部符号表统一 **letrec 绑定语义**，不新增语言级 `letrec` 关键字。
3. `require`/`provide` 只允许 **module body 顶层任意位置**（module 顶层 `begin` 先展平）。
4. 尾调用 **本轮完整实现**：core 标记 `tail?`，lower 生成 `i-tailcall`，backend 实现 `04 §5`。
5. runtime 库 **显式 `(require rt)`**；编译器内部检查直接引用 `rt.trap`。
6. `load`/`store` 采用 `(load τ p off)` / `(store τ p off v)`。
7. **本轮实现最小 `asm`**；完整功能与架构后补。
8. `return` 后不可达代码 **保留语义但不生成**。
9. 删除裸 `(τ name)` / `(define (τ name) init)`，只保留 `define-var` / `define-fun`。
10. `alloc` **移出编译器**，放在独立目录 `runtime/alloc/`，用 `asm` + `load/store` 实现；rt 不生成 `i-alloc`。
11. `asm` 有独立分析层 `compiler/vasm/`；vreg 参与 BIR CFG 边界 use/def 与 vasm 寄存器分配；先做静态直线块，禁止 `b`/`j`/label/call。

### 待定

1. **最小 `asm` 指令集的具体边界**（`ecall` / `ebreak` / CSR / `fixed-reg` 先做哪些）。
2. **vasm 寄存器分配算法**（线性扫描 / 简单图着色 / 固定轮转）及其与现有 scratch 约定的关系。

### 9.1 Q3 的最终语义：绑定与初始化分开

名字解析和运行期初始化是两个独立阶段：

| 阶段 | 顺序 | 范围 |
|---|---|---|
| 绑定 | 顺序无关（letrec 语义） | module scope / local scope |
| 初始化 | **源码顺序** | module 的 `define-var` initializer、局部定义区 initializer |

模块间初始化顺序：

```text
模块拓扑序（provider 先于 dependent） × 模块内源码序
```

例子：

```scheme
(module m rt
  (define-var (s64 a) b)
  (define-var (s64 b) 1)
  (define-fun main () unit (return)))
```

- 绑定阶段：`a`、`b` 都可见；
- 初始化阶段：先 `a = b`，再 `b = 1`；
- `a` 直接读取尚未初始化的 `b` ⇒ 编译错误；
- 若想合法，调整源码顺序：先 `b` 后 `a`。

不做依赖拓扑排序；初始化顺序就是源码顺序。

局部同理：

```scheme
(let (((s64 a) b)
      ((s64 b) 1))
  ...)
```

名字全可见，但 `a` 的 initializer 读取未初始化的 `b` ⇒ 定值错误。

跨函数间接读取（initializer 调用的函数读取尚未初始化的全局变量）不做跨过程分析，按 C 语义由程序员负责。

---

## 10. 讨论记录（待填）

- 2026-12-10：初稿，列出问题与建议。
- 2026-12-10：确认 Q1/Q2/Q4–Q10；局部 letrec 明确为编译器符号表语义，不是语言形式。
- 2026-12-10：确认 Q3——绑定与初始化分开；绑定顺序无关，初始化严格按源码顺序（模块间按拓扑序），不做依赖拓扑排序。
- 2026-12-10：确认 `alloc` 放独立库目录 `runtime/alloc/`；`asm` 建独立分析层 `compiler/vasm/`，vreg 参与 CFG/寄存器分配；先做静态直线块，禁止 b/j/label/call。
