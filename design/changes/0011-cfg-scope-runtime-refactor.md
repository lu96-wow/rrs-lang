# 0011 · 控制流、作用域与运行时外置（临时重构）

- **状态**：已落地（保留为变更记录；当前实现状态见 §0.2）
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
| Q8b | `asm` 用独立分析层 `compiler/vasm/`；vreg 是函数级的，参与全局 liveness/寄存器分配；asm 本身不参与基本块分析（BIR CFG 视为单节点）；禁止 `b`/`j` 等控制转移 |
| Q9 | `return` 后不可达代码保留语义，但不生成 |
| Q10 | 删除裸 `(τ name)` / `(define (τ name) init)`，只保留 `define-var` / `define-fun` |

> 2026-12-10 追加：`0017` 在 core 之上恢复了表面 `define` 归一；Q10 的 core 结论不变
> （`define-var` / `define-fun` 仍是唯一 core 声明形式）。

### 0.2 当前落地状态（2026-12-10）

| 项 | 状态 |
|---|---|
| `modules/scan`：顶层任意位置协议 + `begin` 展平 | ✔ |
| `rt/scope`：module/local letrec 绑定、类型前向引用、初始化源码序 | ✔ |
| `rt/flow` + `rt/core-cfg`：ANF、可达性、定值、全路径返回、尾位置、`never` | ✔ |
| 尾调用：`i-tailcall` + backend `04 §5` | ✔ |
| BIR 显式 blocks + `bir-cfg` | ✔ |
| 全函数 BIR 槽寄存器分配：CFG liveness/干涉图/着色 | ✔ |
| call spill/reload、参数 prologue home | ✔ |
| vasm：函数级 vreg、图着色、`fixed-reg`、asm 无 `la` | ✔ |
| 运行时外置：`trap` / `memcpy` / `memset` / `alloc` | ✔ v1 |
| `runtime/rt/boot.rt` / `rt.init` / 模块 `__init` | ✘ |
| GC、真实段溢出/下溢、syscall | ✘ |
| `scheme` 后端（槽分类/lower） | ✘ |

当前测试：`compiler/tests/run.rkt` 的 unit/integration/arch 535 项，QEMU e2e 11 项。

---

## 1. 问题清单

| # | 问题 | 当前状态 | 为什么必须改 |
|---|---|---|---|
| Q1 | 没有控制流图 | typecheck 用 AST 递归 + `check-da!`；lower 直接平铺 BIR；backend 直接扫指令列表 | 定值、返回路径、尾位置、不可达、safepoint/no-alloc 都缺少统一事实来源 |
| Q2 | 返回语义不完整 | 只有显式 `return` 生效；函数体最后表达式被丢弃；非 `void` 函数漏 `return` 不报错，静默 `(ret #f)` | 会生成错误代码，且“尾位置返回”无法成立 |
| Q3 | 没有真正的 letrec 作用域 | module 第一遍登记顺序受 struct 顺序影响；局部 `let` 是并行的；`define-var` 初始化不能前向引用 | 用户要求顺序无关、同一局部 |
| Q4 | `require` / `provide` 位置受限 | `12` 要求“可静态识别的顶层形式”；实现能扫任意位置，但没有明确语义 | 用户要求任意位置，且不能破坏依赖图 |
| Q5 | `trap` / `memcpy` / `memset` 是编译器内置或半内置 | `trap` 同时是语言原语、BIR `i-trap`、`rt.trap`；`memcpy/memset` 只登记未实现 | 语言语义与运行时实现耦合；库无法替换/演进 |
| Q6 | 启动与 UART 在 backend 内置 | `_start` 直接写 `0x10000000`，并直接引用 `rt.put-char` / `rt.exit` | boot glue 与运行时库边界不清 |
| Q7 | 声明语法上下文敏感 | 文档有裸 `(τ name)` / `(define (τ name) init)`；实现只认 `define-var`，且裸声明路径会报错 | parser、工具、未来宏都难处理 |
| Q8 | `set!` 的类型被忽略 | `(set! (τ x) e)` 只取 `x`，不校验 `τ` | 静默接受错误类型 |
| Q9 | 聚合 / `val` 限制没有前移 | struct 字段、array 元素、形参、返回值、整体赋值未在声明处拒绝 | 到 lower 才以 8 字节 `mov` 等方式失败 |
| Q10 | `layout-size` / `layout-align` 实现错误 | parse 接受三种；lower 只取符号，全部当 `layout-addr` | 布局常量错误 |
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
;;       | (trap expr) | (tailcall expr)
;; 注：当前实现 flow-core 不产生 fallthrough term；BIR 的 fallthrough 由块顺序表达。

(struct cstmt (kind ...) #:transparent)
;; kind : define | assign | eval | ...
```

**构造规则**：

- 函数入口是 entry block；函数体最后一个表达式按尾位置规则合成 `return`。
- `begin` / `let` / `letrec`：顺序展开；定义分配槽但不产生运行期指令。
- `if`：`branch` 到 then/else，两个分支汇合到 join。
- `if` 在值位置：两个分支把结果写入同一个临时 key，再 jump join。
- `when`：单分支；`branch` 到 body/exit，body 末尾 jump exit，不需要 join 临时量。
- `while`：head、body、exit 三个块；body 末尾回边到 head。
- `return` / `trap`：终止块，无后继。
- `call` / `prim`：简单语句；操作数先求值到临时 key（这一步等价于 ANF）。
- `return` 的值为 call 时，标记为候选尾调用。

**高层分析**：

1. **可达性 / 不可达代码**（Q12）。
2. **定值数据流**：`IN[b] = ⋂ IN[pred]`；`while` 头定点；取代当前 `check-da!`（Q1/Q3）。
3. **所有路径返回**：非 `void` 函数从 entry 到 exit 的每条路径都必须经过 `return` / `trap` / `never` 调用（Q2）。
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
7. **asm 边界**：BIR CFG 把 `i-asm` 当成单个节点；asm 内不建基本块、不产生 CFG 边。`in/out/inout` 贡献边界 use/def；`vasm` 在 BIR CFG 上叠加函数级 vreg liveness/regalloc，`temp` 可跨 BIR 块。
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
3. **非 `void` 函数**：尾位置表达式类型必须等于返回类型，或是 `never`；否则报错。
4. **`void` 函数**：尾位置表达式按语句求值，值丢弃；隐式 `return` 无值。
5. **`return` 的值位置**：如果值是 call，则该 call 是候选尾调用；`(return (f ...))` 与 `f` 在函数尾位置等价。
6. **`while` 不传播尾位置**：`while` 的结果是 `void`；非 `void` 函数若以 `while` 结束且无其他返回路径，报“缺少返回”。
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
2. **初始化阶段**：所有 initializer 按**源码顺序**在声明位置执行，slot 在绑定阶段已分配。

声明前允许 `set!`（写未初始化的槽是合法的）；读取尚未初始化的绑定仍由 core CFG 的定值分析报错。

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

### 5.6 vasm：独立的全局分析层

**位置**：BIR 之后、emit 之前。`i-asm` 在 BIR 里只是持有原始 asm block；`vasm` 在 BIR CFG 之上叠加 vreg 的全局 liveness 与寄存器分配。

建议目录：

```
compiler/vasm/
  api.rkt          ; 层门面
  model.rkt        ; vreg、指令、effects、bind
  validate.rkt     ; 直线块校验；禁止 b/j/label；vreg 定值；fixed-reg 唯一
  analysis.rkt     ; 全局 use/def、边界摘要、liveness、clobber
  regalloc.rkt     ; 函数级全局寄存器分配；fixed-reg 约束
```

依赖方向：

```text
common ← bir ← vasm ← backend
```

- `bir/` 的 `i-asm` 持有原始 asm block；BIR CFG 把它当成单个节点，边界 use/def 来自 `bind`。
- `vasm/` 复用 BIR CFG 的块和边，建立函数级 vreg liveness，并做全局寄存器分配。
- `backend/` 通过 `vasm/api` 取已分配物理寄存器的 asm block，再负责物理发射。

**asm 与基本块分析的关系**：

- asm 内禁止 `b`/`j`/label/call ⇒ asm **不参与基本块分析**，不产生内部 CFG 节点或边；
- BIR CFG 把整个 `i-asm` 当成一个节点；
- asm 内部按直线指令序列做 vreg 定值/使用检查；
- “全局分配”使用 BIR CFG 的边和跨节点 liveness，但不需要在 asm 内部建 CFG；
- 如果 `temp` 跨 BIR 块，它的 liveness 由 BIR CFG 计算，asm 自身仍然只是直线块。

**vreg 的作用域与全局分配**：

- vreg 是**函数级**的，不按 asm block 各自独立分配；
- `in` / `inout`：在块入口读 BIR 槽，参与 BIR CFG 的 use 集；
- `out` / `inout`：在块出口写 BIR 槽，参与 BIR CFG 的 def 集；
- `temp`：函数级 vreg，进入全局 liveness/干涉图；它的 live range 由 BIR CFG 决定，可以跨 BIR 基本块；
- asm 块内部仍然是**静态直线块**：没有 `b`/`j`/label/call，不引入块内控制流；控制流只来自 BIR CFG；
- `vasm` 的全局分配必须与 backend 现有固定寄存器/scratch 约定协同；asm 边界之外的 BIR 代码对寄存器的 clobber 由 `instruction-effects` 提供。

**静态块约束（本轮）**：

- 禁止 `b` / `j` / `beq` / `bne` / `jal` / `jr` 等一切控制转移；
- 禁止 label；
- 禁止块内 `call`（先保持纯直线；需要慢路径时后续再定）；
- 允许 `move`、`li`、算术/位运算/移位、`cmp`、`load`、`store`、`fence`、`ecall`、`ebreak`、`fixed-reg`；
- `effects` 必须覆盖实际内存/trap 效果；
- 每个 vreg 首次使用前必须已定义；`out` / `inout` 在块尾必须已赋值；
- `fixed-reg` 同一物理寄存器不得绑定两个 vreg；
- asm 属于一个 BIR 基本块；同一基本块内多个 asm 块可共享 `temp`，跨 BIR 块明确报错。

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
- 启动时由 `_start` / `rt.init` 设置 heap 起止；allocator 从固定寄存器或 layout 符号读取；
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
| `layout-size` / `layout-align` | 修 lower，按 kind 取布局值 |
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
| 7 | vasm：独立层、直线块校验、函数级 vreg liveness、图着色全局分配 | asm 块可发射；非法 b/j/label 报错 |
| 8 | 运行时外置：`trap`/`memcpy`/`memset` 移库；`load`/`store` 原语；boot stub；`runtime/alloc/` | 不依赖编译器内置也能链接；alloc 由库提供 |
| 9 | 语法收口：`set!`、声明糖、`layout-*`、aggregate/val 检查 | 语法测试 |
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
7. 最小 `asm` 已落地；后续只扩展 rt 做不到的机器操作（CSR、块内 call 等）。
8. `return` 后不可达代码 **保留语义但不生成**。
9. 删除裸 `(τ name)` / `(define (τ name) init)`，只保留 `define-var` / `define-fun`。
10. `alloc` **移出编译器**，放在独立目录 `runtime/alloc/`，用 `asm` + `load/store` 实现；rt 不生成 `i-alloc`。
11. `asm` 有独立分析层 `compiler/vasm/`；vreg 是函数级的，参与 BIR CFG 的全局 liveness 与全局寄存器分配；asm 本身不参与基本块分析（BIR CFG 视为单节点）；asm block 内部仍是静态直线块，禁止 `b`/`j`/label/call。
12. 最小 asm 指令集先定为 `move/li`、整数算术/位运算/移位、`cmp`、`load/store`、`fence`、`ecall`、`ebreak`、`fixed-reg`；CSR、块内 call 后补。asm 不提供 `la`。
13. vasm 采用函数级图着色，不做 spill，寄存器不足报错；BIR 槽分配采用图着色，未着色即整段留在帧槽，跨 call 用 `i-spill`/`i-reload`。
14. BIR 改成**显式 blocks**；typecheck 保持在 ANF 之前；`rt/scope` 独立成 pass。

### 已收口（原待定）

1. **跨 asm 块 temp**：asm 属于一个 BIR 基本块；同一基本块内多个 asm 块可以共享
   `temp`，使用保留寄存器 `s2`–`s6`，块内禁止 call/tailcall；跨 BIR 块明确报错。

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
  (define-fun main () void (return)))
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

## 10. 目标架构

### 10.1 管道

```text
text
  │ reader
  ▼
syntax（含 srcloc）
  │ modules/scan      顶层任意位置的 require/provide/layout-bind；module graph
  ▼
module protocol + body
  │ rt/scope          类型名 → 函数签名 → 变量/导入；module/local letrec 绑定
  ▼
scope tables（名字全部可见；初始化顺序单独记录）
  │ rt/parse          syntax + scope → core-expr
  ▼
core-expr
  │ rt/typecheck      填类型；不做定值/返回分析
  ▼
typed core-expr
  │ rt/flow           core-expr → flow-core（ANF；控制形式显式化）
  ▼
flow-core
  │ rt/core-cfg       flow-core → core CFG + 可达性/定值/返回/尾位置
  ▼
core CFG（带分析结果）
  │ bir/lower-rt      槽分配 + BIR blocks；模块初始化代码
  ▼
BIR（显式 blocks）
  │ bir/bir-cfg       BIR CFG + 结构/不可达/no-alloc/safepoint/liveness
  ▼
BIR CFG
  │ vasm              asm 校验；函数级 vreg liveness/全局寄存器分配
  ▼
BIR + 已分配 asm blocks
  │ backend           选择/度量/link/编码
  ▼
image
```

### 10.2 目录与依赖

```text
compiler/
  common/
    cfg.rkt             通用 CFG 结构/算法（worklist、可达性、支配）
  modules/
    scan.rkt            顶层协议预扫描；module graph 输入
  rt/
    scope.rkt           module/local 作用域；letrec 绑定；初始化顺序表
    parse.rkt           syntax + scope → core-expr
    typecheck.rkt       类型检查；不做定值/返回
    flow.rkt            core-expr → flow-core（ANF）
    core-cfg.rkt        flow-core → core CFG + 高层分析
  bir/
    bir.rkt             BIR 数据（显式 blocks）
    lower-rt.rkt        core/flow → BIR + 槽/帧
    bir-cfg.rkt         BIR → CFG + 低层分析
  vasm/
    model.rkt           vreg、指令、effects、bind
    validate.rkt        直线块校验；禁止 b/j/label/call
    analysis.rkt        函数级 use/def、liveness、clobber
    regalloc.rkt        全局寄存器分配；fixed-reg 约束
  backend/
    emit.rkt            物理发射；消费已分配的 asm blocks
runtime/
  rt/
    rt.rt               trap / put-char / exit / underflow
    mem.rt              memcpy / memset
    boot.rt             rt.init / rt.boot
  alloc/
    alloc.rt            module alloc；bump allocator
    gc.rt               后续 GC
```

依赖方向：

```text
common ← syntax ← rt ← modules ← driver
common ← rt ← bir ← vasm ← backend ← driver
common ← layout ← driver
```

- `vasm/` 只依赖 `common/` + `bir/`（读 BIR CFG）；不依赖 `backend/`。
- `backend/` 是唯一依赖 `riscv-compiler` 的层；vasm 的 effects/clobber 通过自己的指令表或 `backend` 提供的接口校验。
- 如果 vasm 需要 `instruction-effects`，由 `backend/` 注入摘要，不在 vasm 里直接 require `riscv-compiler`。

### 10.3 数据契约

| 层 | 产出 | 消费者 | 约束 |
|---|---|---|---|
| `modules/scan` | `module-protocol` + body | `driver`、`rt/scope` | 纯 datum；不展开宏 |
| `rt/scope` | `module-scope` / `local-scope` | `rt/parse` | key 已分配；初始化顺序单独列表 |
| `rt/parse` | core-expr | `rt/typecheck` | 无 scope；引用已是 key |
| `rt/typecheck` | typed core-expr | `rt/flow` | 每个节点有 type；不做 DA |
| `rt/flow` | flow-core | `rt/core-cfg` | ANF；控制形式只在语句/终结位置 |
| `rt/core-cfg` | core CFG + 分析 | `bir/lower-rt` | 可达性、DA、全路径返回、tail?、never |
| `bir/lower-rt` | BIR（显式 blocks） | `bir/bir-cfg`、`backend` | 槽级；无 vreg；含 `rt.__init` code |
| `bir/bir-cfg` | BIR CFG + 分析 | `vasm`、`backend` | 结构、no-alloc、safepoint、槽 liveness |
| `vasm` | 已分配 asm blocks | `backend` | vreg→preg；fixed-reg；clobber |
| `backend` | 段字节 + image | `driver` | 度量 → link → encode |

### 10.4 作用域与初始化

module scope 的建立顺序：

1. `modules/scan` 收集所有 `require` / `provide` / `layout-bind`；
2. `rt/scope` 收集所有类型名（struct/layout-struct）；
3. 解析所有 struct 布局（禁止按值递归）；
4. 收集所有 `define-fun` 签名与 `define-var` 类型；
5. 安装 `require` 导入；
6. 建立 module scope；
7. 记录模块级 initializer 的**源码顺序**；
8. 解析 `provide` / `layout-bind`（允许前向引用）。

local scope 的建立：

1. 进入 `let` / `begin` / `while` body；
2. 先扫描该定义区所有 `define-var` 名字并绑定；
3. 再解析所有 initializer 和 body；
4. initializer 的执行顺序 = 源码顺序；
5. 读取尚未初始化的绑定由 core CFG 的 DA 报错。

模块初始化：

- 每个模块可生成一个 `__init` code，按源码顺序执行 `define-var` initializer；
- 模块之间按拓扑序调用；同一模块内按源码序；
- 所有 `__init` 在 `main` 之前完成；
- 函数体不参与初始化顺序；函数可在初始化期间被调用，跨函数读取未初始化全局按 C 语义由程序员负责。

### 10.5 返回与尾位置

- `rt/flow` 把函数体最后一个表达式转成隐式 `return`；
- `return` 在 flow-core 中是终结语句，类型 `never`；
- `rt/core-cfg` 检查：
  - 非 `void` 函数的每条路径都经过 `return` / `trap` / `never` 调用；
  - `if` 两分支继承尾位置；
  - `begin` / `let` / 局部定义区最后一个表达式继承尾位置；
  - `while` 不传播尾位置；
  - 不可达块标记后不生成；
- 尾位置 call 标记 `tail?`；
- `bir/lower-rt` 对 `tail?` call 生成 `i-tailcall`；
- `backend` 按 `04 §5` 实现：覆盖本帧 layout、复制参数、`jmp` 目标入口，`sfp` 不变；
- `bir/bir-cfg` 校验目标帧大小 ≤ 源帧大小、参数复制安全、无 safepoint 夹在建帧与跳转之间。

### 10.6 两层 CFG 的边界

**core CFG**：

- 输入是 flow-core（ANF），不是原始 core-expr；
- 节点是基本块，边是 `jump` / `branch` / `fallthrough`；
- 用于 DA、全路径返回、尾位置、可达性、`never` 传播；
- 不涉及槽、寄存器、asm。

**BIR CFG**：

- 输入是显式 blocks 的 BIR；
- 节点是基本块，边是 label/条件分支/fallthrough；
- 用于结构校验、不可达、safepoint/no-alloc、槽 liveness、尾调用合法性；
- 不涉及 vreg；asm 是单个节点。

**vasm 不是第三层 CFG**：

- 它复用 BIR CFG；
- asm 内部是静态直线块，不建基本块、不产生边；
- vreg 的全局 liveness/regalloc 使用 BIR CFG 的边与 asm 边界 use/def；
- 因此仍是“两层 CFG + 一个寄存器分配分析层”。

### 10.7 BIR 形状调整

**已定：BIR 从“平铺 instrs + label”改成显式 blocks。**

```racket
(struct bir-code (label sym params layout entry blocks regs) #:transparent)
(struct bir-block (label instrs term) #:transparent)
```

- `term`：`jump` / `branch` / `return` / `tailcall` / `trap` / `fallthrough`；
- CFG 不再从平铺列表重建；backend 直接按 blocks 顺序与 `falls` 发射；
- BIR 仍是纯数据/可序列化；
- `i-asm` 持有一个静态 vasm block；
- rt 不再生成 `i-alloc`；allocator 用 `runtime/alloc/` 的 asm 实现。

### 10.8 vasm 全局分配

- vreg 函数级；
- `in/out/inout` 映射 BIR 槽，贡献边界 use/def；
- `temp` 是函数级 vreg，live range 由 BIR CFG 计算，可跨块；
- asm 内部无 CFG；只在直线序列内做 vreg 定值/使用检查；
- `fixed-reg` 是硬约束；
- 全局分配先不 spill：寄存器不足直接报错；
- 采用函数级图着色；先不 spill，寄存器不足直接报错；
- `effects` / clobber 由 backend 注入的指令效果摘要校验。

### 10.9 运行时库

- `runtime/rt/rt.rt`：`trap` / `put-char` / `exit` / `underflow`；
- `runtime/rt/mem.rt`：`memcpy` / `memset`；
- `runtime/rt/boot.rt`：`rt.init` / `rt.boot`；
- `runtime/alloc/alloc.rt`：module `alloc`，bump allocator；
- `runtime/alloc/gc.rt`：后续；
- 用户显式 `(require rt)` / `(require alloc)`；
- 编译器内部检查直接引用 `rt.trap` 符号；
- `_start` 只保留最小 stub：建初始帧、设置 `seg/sfp/ap/lim`、调用 `rt.init`，再按拓扑序调用模块 `__init`，最后调用 `main`。

---

## 11. 讨论记录（待填）

- 2026-12-10：初稿，列出问题与建议。
- 2026-12-10：确认 Q1/Q2/Q4–Q10；局部 letrec 明确为编译器符号表语义，不是语言形式。
- 2026-12-10：确认 Q3——绑定与初始化分开；绑定顺序无关，初始化严格按源码顺序（模块间按拓扑序），不做依赖拓扑排序。
- 2026-12-10：确认 `alloc` 放独立库目录 `runtime/alloc/`；`asm` 建独立分析层 `compiler/vasm/`；vreg 参与函数级全局 liveness/寄存器分配；asm 本身不参与基本块分析（BIR CFG 视为单节点），asm block 内部禁止 b/j/label/call。
- 2026-12-10：确认 BIR 改显式 blocks；typecheck 保持在 ANF 之前；`rt/scope` 独立；全局寄存器分配用图着色。
- 2026-12-10：落地第一阶段切片：`modules/scan.rkt`（协议任意顶层位置/展平 begin）并接入 graph/program；`rt/parse.rkt` 的 block/let 改为先绑定全部名字（letrec 绑定语义），新增 `scan-test` / `scope-test`。
- 2026-12-10：抽出 `rt/scope.rkt`：module 类型/签名/变量/导入的独立收集；类型前向引用按依赖解析；module-scope 记录 init 源码序；parse 只消费 scope。
- 2026-12-10：`rt/scope.rkt` 增加 local-scope API，parse 改用 local-scope 链。
- 2026-12-10：新增 `rt/flow.rkt`（core-expr → ANF + 基本块）与 `rt/core-cfg.rkt`（可达性、定值、全路径返回、return 类型），并加入 `rt/api.rkt`。新增 `flow-test` / `core-cfg-test`。
- 2026-12-10：typecheck 删除旧 `check-da!`，改为在填完类型后调用 `core-check!`；lower-rt 改为消费 flow-core，不再重新遍历 core-expr。修复 flow block id 与 call 返回 label 共用计数器导致的 label 冲突。
- 2026-12-10：实现尾位置返回与尾调用：flow-tail 标记尾位置，`f-tailcall` 进入 flow-core；lower 生成 `i-tailcall`，backend 按 `04 §5` 覆盖 layout、复制参数、跳转；新增 `examples/rt/tail.rt` 的 QEMU 尾递归测试。
- 2026-12-10：BIR 改成显式 blocks：`bir-code` 带 `entry`/`blocks`，`bir-block` 带 `instrs`/`term`；lower 直接产出 blocks；backend/测试通过 `bir-code-instrs` 展平。
- 2026-12-10：新增 `bir/bir-cfg.rkt`：block/目标/fallthrough 校验、successors、可达性/不可达；新增 `bir-cfg-test`。
- 2026-12-10：新增 `backend/effects.rkt`：vasm 指令 → native → `instruction-read/write-registers`；新增 `compiler/vasm/`（model/validate/analysis/regalloc/elaborate）与 `vasm-test`。
- 2026-12-10：asm 接入主编译链：lower 生成 raw `i-asm`；driver 在 lower 后调用 `elaborate-vasm` 做校验/图着色/native 化；backend 发射已分配的 asm block（in/out 绑定自动 load/store）。新增 `examples/rt/asm.rt` 的 QEMU 测试。
- 2026-12-10：asm bind 收口：S-表达式、操作在前：`(in in-var asm-var)` / `(out out-var asm-var)` / `(inout io-var asm-var)`；类型从 rt 变量声明推断。`temp` 为 `(temp asm-var (τ))`。`in`/`out` 是操作数约束，复用 vreg 的物理寄存器；asm 视为所在基本块的一部分。`la` 的操作数走 rt module 作用域，lower 成 label chain。
- 2026-12-10：`load`/`store` 落地；`trap`/`memcpy`/`memset` 从编译器内置移出，`runtime/rt/mem.rt` 用 `load/store` 实现；`trap` 改为 `never` 库函数。
- 2026-12-10：`runtime/alloc/alloc.rt` 用 `asm` + `fixed-reg s10` 实现 bump allocator；`(require alloc)` 时才链接。
- 2026-12-10：vasm 函数级收口：同名 vreg 跨 asm 块共享颜色，干涉图/clobber/fixed 约束函数级合并；`temp` 跨块暂明确报错。`li`/`cmp`/`la` 的 native 映射修正（`li` 用原生 `li`，`cmp` 按 cc 展开，`la` 用 `la-pcrel`）。
- 2026-12-10：asm bind 支持全局/导入/`layout-bind` 变量；全局访问在 lower 时落成 asm 前 load / asm 后 store。`la` 到 `layout-bind` 变量改用 image 地址常量槽。
- 2026-12-10：支持同一 BIR 基本块内跨 asm 块的 `temp`（保留寄存器 s2–s6，块内禁止 call/tailcall）；跨 BIR 块仍报错。
- 2026-12-10：删除 asm 的 `la`。设计原则：asm 只补 rt 做不到的机器操作；地址/全局访问用 `&` / `layout-addr` / `layout-bind`。asm 属于 BIR 基本块；parse 只解析 bind/effects，指令保持原样。
- 2026-12-10：新增 `bir/slot-regs.rkt`：全函数 BIR 槽寄存器分配。所有 raw 8B 非取址槽/参数参与 CFG liveness + 干涉图 + 图着色；可分配 s0/s1/a1-a7/t4/t5；跨 call 的已分配槽用 `i-spill`/`i-reload`；参数在 prologue 从帧槽装入。vasm 把 asm bind 的 vreg 固定到槽 home，backend slot-load/store 支持寄存器 home，emit-asm 省略边界 move。
- 2026-12-10：`lower-rt` 只消费 flow-core，删除回退到 core-expr 的 `simple->core`/`atom->core` 与旧控制流 lowering；统一 local/global 绑定解析、field/index 地址计算与 asm 结果槽（第一个 out/inout）。
- 2026-12-10：`frame-layout` 拆成 `slot-map`（只含 keyed 槽）与 `slots`（全部槽，含 temp）；修复 temp 同名覆盖导致的 RA/`undefined` prologue 漏槽。
- 2026-12-10：flow-core 取消 `f-fallthrough`，块必须显式终止；`core-check!` 增加结构校验（重复 id、目标存在、branch then 必须紧跟），并检查 tailcall 返回类型。
- 2026-12-10：新增 `core-prune-unreachable`：不可达块在 lower 前裁剪（0011 Q9）；可达块相对顺序不变，branch 的 then 仍是 fallthrough。
- 2026-12-10：`backend/emit` 收口：`emit-image` / `emit-program` 共用 `build-program`；ordered sections 只算一次并传入 `make-final-spec`；`ordered-sections` 双向校验 layout 与 collected section（E7）；section 头插入、data section 构造、boot/start 去重。
- 2026-12-10：`vasm/elaborate` 收口：引入 `asm-entry(block raw vblock)` 显式状态；`collect-asm-entries` / `validate-entries` / `entry-by-raw` 分开；`coalesced-vregs` 用冲突哨兵，不再维护独立的 bad 表。
- 2026-12-10：`driver/flow` 收口：stage 表明确定位为前端产物查看器，rt 停在 `lower`；完整 emit 只走 `compile-program`；`run-flow` 校验 `requires/provides`；`rt-compilation` 增加 `forms`，`module/checked` 在完整多模块编译时不再伪装成单模块。
- 2026-12-10：`vasm/validate` + `analysis` 收口：`fixed-reg` 从伪指令变成 `vblock.fixed` 显式状态；`binds`/`instrs` 反序累加；`liveness.interference` 直接保存 `graph`，删除 graph↔hash 往返。
- 2026-12-10：`layout` 状态收口：`mexpr` env 改用 `mexpr-value`；`auto-symbol-name(s-for)` 统一自动符号名；`datum->layout` 反序累加；`elaborate` 的 `sections`/`explicit-order` 反序定稿；开放 region 自动符号收尾不再静默覆盖显式符号。
- 2026-12-10：`modules` 状态收口：`require-spec` 改成 tagged union；新增 `require-group`；`signature-export-list` 提供确定性导出序；`graph` 每个 module 只 scan/解析一次并缓存 deps；scan/layout-bind/graph 的反序累加。
- 2026-12-10：`rt/scope` + `parse` 收口：`module-scope.decls` 用 `module-var-decl` / `module-fun-decl` 保留源码交错序；删除冗余 `init-forms` 与两段式 global/fun 输出；`auto-layout-struct` 反序累加；provide 的 `all-defined` / `all-from` 导出序确定。
- 2026-12-10：`provide` AST 收口：`provide-names` / `provide-all-defined` / `provide-all-from` / `provide-prefix` / `provide-except` tagged union；`build-exports` 按 struct match，`all-from-out` 路径比较改用 `member`。
- 2026-12-10：`parse-block` / `parse-let` 收口：新增 `local-decl(name, binding, init-form)`；绑定阶段与 initializer 阶段共用同一状态；删除并行 `bindings` 列表与 `(cons binding init)` 位置对。
- 2026-12-10：`parse-assign` / `parse-asm` 收口：抽出 `parse-assign-target`；asm bind 在 parse 内部用 `asm-bind-spec`，对外仍输出 `(vreg mode key type)` 列表，不改 lower/vasm 契约。
- 2026-12-10：`scheme/parse` + `static` 收口：`annotate-boxing` 改用统一 `map-core-expr` 重建；删除重复 require；`make-static-env` 用 hash set 替代 list `member`；`static-eval`/`static-expand` 用 `last`。
- 2026-12-10：`scheme` 分析状态收口：新增 `core-facts(captured, mutated, mutated-globals, boxed)`，一次遍历供 boxing 与 static 使用；free keys 仍按词法上下文单独计算；旧 `collect-*` 保留为薄包装。
