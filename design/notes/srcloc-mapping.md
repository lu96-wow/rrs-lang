# srcloc / source provenance 全链路映射（当前架构版）

> 状态：**已实现（阶段 1–7）**。
> 实现落点见 §12。
> 目标：从 surface syntax 到最终 native 指令，所有可归因的指令都能定位到源码；
> 一个源码位置对应一条到多条指令；编译器生成的指令允许没有真实 `srcloc`，但保留父来源。

---

## 0. 结论摘要

1. **直接携带不可变 `source` 值**，不引入编译级 source-id + table。
2. 四层表示，逐层只增加一个字段：
   ```text
   syntax      stx-srcloc
   core-expr   src : source | #f        ; parse 写入
   flow        src : source | #f        ; 每条 stmt / term / block
   BIR         src : source | #f        ; 每条 i-* 和 bir-block / bir-code
   machine     src : source | #f        ; minstr
   emit        src : source | #f        ; mark / code-position / asm listing
   ```
3. **1:N 用正向 map 表示**：每条指令自带 `src`；`src -> 多条指令` 是输出时按需派生的反向索引，
   不在 IR 里存“源位置 → 指令列表”。
4. **合成指令不伪造位置**：用 `origin = 'derived | 'synthetic` + `parent` 指回最近的真实来源。
5. 不要求每个 pass 多传一个参数：source 是普通值，随节点走。
6. `source` 只在两处集中盖章：
   - flow 的 `emit!` / `terminate!` 两个漏斗；
   - lower 的 `f-stmt` 边界。
   其余构造点保持原样，避免“每条指令都要记得传 src”的遗漏。

原先讨论的 A/B/C 三方案里，**B（source-id + table）被否决**，原因见 §1。

---

## 1. 为什么不用 source-id + 编译级 table

| 维度 | A：直接 `source` 值（采用） | B：`source-id` + table（原推荐） |
|---|---|---|
| IR 节点重量 | 一个指针 | 一个 fixnum |
| 跨阶段 | 随节点走，不需要 context | 每个 pass 都要把 table 传下去 |
| 确定性 | 无 id 分配顺序问题 | id 分配顺序必须严格定义 |
| 序列化 | 输出端按指令顺序临时建表、去重 | table 天然可输出 |
| 1:N / synthetic | 同一值可被多条指令共享 | 同一 id 可被多条指令共享 |
| 代码改动 | 加字段 + 两个漏斗 | 加字段 + 两个漏斗 **+ 全管线 context** |
| 适合场景 | 单进程编译、无稳定调试 ABI | 需要跨编译稳定 id / 紧凑二进制调试段 |

关键点：

- Racket 的 `source` / `srcloc` 是 boxed 不可变 struct，**共享的是指针**，不存在“每个节点复制一个大对象”。
- `srcloc` 在 reader 后就是不可变值；parse 只是引用它。
- 本项目明确不做完整 DWARF、不做增量重编译，**不存在必须跨进程稳定的 source-id ABI**。
- B 的唯一硬收益（紧凑、稳定 id）可以在**输出端**一次性建表得到，见 §7；不需要把 table 穿过 pipeline。

方案 C（对象身份 side table）继续拒绝：`struct-copy`、typecheck、optimize、lower 都会产生新对象，
side table 跨阶段必断。

---

## 2. 数据模型

新增 `compiler/common/source.rkt`：

```racket
;; loc    : srcloc | #f
;; origin : 'direct | 'derived | 'synthetic
;; parent : source | #f
(struct source (loc origin parent) #:transparent)
```

语义：

| origin | loc | parent | 产生者 | 例子 |
|---|---|---|---|---|
| `direct` | 非 `#f` | 可 `#f` | parse / 逐字对应源码 | `i-call` 对应 `(f x)` |
| `derived` | 可 `#f` | 非 `#f` | 展开 / 参数搬运 / join | 参数 staging、if 的结果 move |
| `synthetic` | `#f` | 可 `#f` | 纯编译器生成 | prologue、label、spill/reload |

辅助函数：

```racket
(define (direct-source loc [parent #f]) ...)   ; loc : srcloc
(define (derived-source parent) ...)           ; parent : source | #f
(define (synthetic-source [parent #f]) ...)
(define (source-loc s) ...)   ; loc 存在则返回；否则沿 parent 递归；否则 #f
(define (source? x) ...)
(define (source->datum s) ...)                 ; 纯数据，用于 map/JSON
```

规则：

- `#f` 表示 **none**，是合法值；不是错误。
- `loc` 只在 `direct` 时保证存在；`derived`/`synthetic` 不伪造 `srcloc`。
- `parent` 是值引用，DAG，深度不超过 2～3 层（parse → flow → lower）。
- 相同源码位置的多个节点可以共享同一个 `source` 值（parse 按 `stx` 取 `stx-srcloc`，天然共享）。
- 比较用 `equal?`；需要 `eq?` 的地方不要依赖，除非同一构造点显式共享。

---

## 3. 每层落点

### 3.1 syntax → core-expr

- `lang/rt/model.rkt`：19 个 core-expr struct 末尾都加 `src` 字段。
- `lang/rt/parse.rkt`：每个构造点写
  ```racket
  (src-of s parent)
  ;; = (and (stx-srcloc s) (direct-source (stx-srcloc s) parent))
  ;; 没有 srcloc 时退化为 (derived-source parent)
  ```
- 编译器自己包的节点（`define-fun` 的 body `begin`、块 form 展开等）用 `(derived-source (src-of s ...))`。
- 新增与 `expr-type` 并列的通用访问器：
  ```racket
  (expr-src e)                 ; dispatch 19 种
  ```
  `set-expr-type` 已经是 `struct-copy`，会自动保留 `src`。

### 3.2 typecheck / optimize

- `struct-copy` 的路径自动保留 `src`（`SRC6`）。
- 新建节点必须显式带上来源：
  ```racket
  (if-expr t test then else (expr-src e))
  (prim-app-expr t prim rs (expr-src e))
  ```
  `check-prim` 里约 20 个构造点、`check-expr` 里约 10 个，逐个补。
- 常量折叠：折叠结果继承被折叠表达式的 `src`
  ```racket
  (literal-expr t v (expr-src e))
  ```
- 不放宽要求：typecheck / optimize 之后，**每个原来有 `src` 的表达式仍必须有 `src`**。

### 3.3 core-expr → flow（1:N 发生的地方）

`lang/rt/flow.rkt`：

- 22 个 `f-*` struct 末尾加 `src : source | #f`。
- `f-block` 加 `src`（块头 label 的来源）。
- builder `fb` 加 `src`（当前来源）：
  ```racket
  (struct fb (id stmts-rev term blocks-rev next src) #:mutable)
  ```
- `flow-expr` / `flow-tail` 进入时设置当前来源、退出时恢复：
  ```racket
  (define (flow-expr b e)
    (define saved (fb-src b))
    (set-fb-src! b (or (expr-src e) saved))
    (begin0 (flow-expr* b e) (set-fb-src! b saved)))
  ```
  `or saved` 保证宏展开产生的无 `srcloc` 节点不会丢掉父来源。
- **两个漏斗统一盖章**：
  ```racket
  (emit! b s)      ; 用 (fb-src b) 填 s.src
  (terminate! b t) ; 同上
  ```
  这样 flow.rkt 里所有构造点（以及将来新增的）都自动拿到来源，不会漏。
- 派生 / 合成用显式变体：
  ```racket
  (emit-derived! b s)      ; src = (derived-source (fb-src b))
  (terminate-synthetic! b t) ; src = (synthetic-source (fb-src b))
  ```
  用在：`if` join 的结果 move / jump、`while` 的回边、隐式 return、块 label。
- `push-current!` 记录 `(fb-src b)` 到 `f-block.src`。

### 3.4 flow → BIR

`compiler/common/bir.rkt`：

- 全部 `i-*` struct 末尾加 `src`；`i-asm` 保留已有 `src`。
- `bir-block` 加 `src`；`bir-code` 加 `src`（函数定义来源，供 prologue/label）。
- `i-label` 也加 `src`；`bir-code-instrs` 用 `(bir-block-src b)` 填。
- 新增 `(i-src i)` 通用访问器（dispatch 25 种），供 machine / emit 使用。

`bir/lower-rt.rkt`：

- `lower-fstmt` / `lower-fterm` 是盖章边界：
  ```racket
  (define (lower-fstmt ctx s)
    (stamp-instrs (lower-fstmt* ctx s) (f-src s)))
  ```
  `stamp-instrs` 只填 `src = #f` 的指令，**不覆盖 helper 显式指定的来源**。
- helper 可以对子指令升级来源：
  - `lower-atoms` 的参数 staging（`i-mov`）→ `derived`；
  - `lower-index-address` 的 `i-binop`/`i-addr` → `derived`；
  - `i-asm` 内部 raw instr → 见 §8。
- 多指令展开（call、tailcall、global get/set、index）：
  - 主体指令继承 `f-stmt` 的 `source`（direct 或 derived）；
  - 其余指令默认同源；需要区分时用 `derived`。
- `slot-regs.rkt`：
  - `(i-spill s)` / `(i-reload s)` 带上触发指令的来源：
    `(i-spill s (derived-source (i-src ins)))`；
  - 其余 `struct-copy` 自动保留。

### 3.5 BIR → machine

`machine/model.rkt` / `linearize.rkt`：

- `minstr` 增加 `src`。
- `linearize-code` 直接从 BIR 复制：
  ```racket
  (make-minstr pos block datum kind uses defs clobbers (i-src datum))
  ```
- `i-label` 不在 `minstr` 里（machine 用 block label 表示），其来源由 block 的 `src` 承担。
- `minstr` 是“指令 → 源码”的稳定索引：`(code-label, minstr-pos)` 唯一，可用于序列化。

### 3.6 machine → emit

`backend/emit.rkt`：

- `b-section.marks` 从 `(code-label bir-instr rel)` 扩为
  `(code-label bir-instr bir-ordinal rel src lines)`。
  `bir-ordinal` 是 `bir-code-instrs` 中的序号（确定性，也是序列化用的稳定 key）；
  `lines` 是 `native-line(rel, datum, src)`，表示该 BIR 指令展开出的每条 native 行。
- `emit-bir-code`：
  - prologue 之前补一条 mark：`(code-label #f 0 0 (synthetic-source (bir-code-src c)))`，
    让 prologue 地址也能归因到函数；
  - 每条 BIR 指令 mark 的 `src = (i-src i)`；
  - emit 内部生成的 label（`i-call` 的 `ret-id`、`i-tailcall-ptr` 的 ret/fallback）
    用 `(synthetic-source (i-src i))`，即“由这条指令产生”；
  - 每条 native 行用 `native-line(rel, datum, src)` 表示；非 asm 行当前继承
    `i-src`，asm 行使用对应 `asm-instr.src`。
- `code-position` 继续带 `src`，现在对**所有** BIR 指令生效（不再只对 `i-asm`）：
  ```racket
  (struct code-position (code instr pos address section-offset image-offset src)
    #:transparent)
  ```
- `code-offset-map` 的 key 保持 `(code-label bir-instr)`（`SRC9` 兼容），
  同时新增 `(code-label ordinal)` 形态供序列化和反向查询；两者都从同一份 marks 生成。

### 3.7 native 指令级 listing（最终 asm 对应）

mark 是 BIR 指令粒度的。要精确到最终 asm 的每一条 native 指令：

- `emit-bir-code` 在遍历 `bir-code-instrs` 时已经拿到该 BIR 指令展开出的 native 列表，
  顺序累加 `instruction-size` 即可得到组内相对偏移；
- mark 的 `lines` 是 `native-line(rel, datum, src)`；
- 输出
  ```racket
  ;; asm-listing : 按 section 顺序 + 地址排序
  (list code-label bir-ordinal address section-offset image-offset
        native-datum native-rel src)
  ```
- `image-result` 增加 `asm-listing`（以及按需的 `code-positions` 有序列表）。
- 一条 `i-asm` 的 native 指令默认继承 `i-asm-src`；若需要精确到 asm 内部单条，
  见 §8 的阶段 7。

---

## 4. 指令生成漏斗（关键机制）

```text
parse        expr.src = stx-srcloc（无则继承父）
                 │
flow         fb.src ──emit!/terminate!──▶ f-stmt.src
                 │        └─ derived!/synthetic! 显式升级
                 ▼
lower        f-stmt.src ──stamp-instrs──▶ i-*.src
                 │        └─ helper 可显式指定 derived
                 ▼
slot-regs    struct-copy 保留；spill/reload = derived(trigger.src)
                 ▼
vasm         struct-copy 保留；i-asm 沿用原 src
                 ▼
emit         mark.src = i-src；内部 label = synthetic(i.src)
                 ▼
code-position.src / asm-listing.src
```

要点：**只在漏斗处盖章，构造点不写 src**。这样：

- 新增一条 flow 语句 / BIR 指令时不需要记得传 src；
- 一个源码表达式展开成多条语句/指令时，它们自动共享同一个 `source` 值（1:N）；
- 需要更细的来源时才显式覆盖。

代价：每个 struct 末尾加一个字段、每个构造点补一个 `#f`（Racket struct 没有默认字段值），
这是主要机械成本；之后新增代码只跟漏斗打交道。

---

## 5. 1:N 与合成规则

### 5.1 一个源表达式 → 多条指令

允许且常见：

```text
(f (g x) y)          ; 一个 call 表达式
  i-call-argmove g x ; derived
  i-call g ...
  i-mov arg ...
  i-call f ...       ; 主体，direct
```

规则：

- 每条指令独立带 `src`；相同 `source` 值即“来自同一个源表达式”；
- 不要求同一 `direct`；参数准备可以是 `derived(parent = call source)`；
- 反向索引只在输出时构造。

### 5.2 一条指令来自多个源表达式

例如 if 的合流值、多参数调用准备、`begin` 的最后值：

- 选**主导**源表达式作为 `src`；
- 不要为了“唯一 srcloc”做交叉引用或合并 loc；
- 需要时用 `derived(parent = 主导来源)`，不要伪造一个“混合位置”。

### 5.3 没有源码的指令

```text
src    = (synthetic-source parent)   ; 或 #f
origin = 'synthetic
```

适用：prologue、epilogue、label、spill/reload、trap 收口、隐式 return。
禁止：把函数入口行号硬塞给 prologue；那会污染 `srcloc` 的可信度。

### 5.4 不允许的做法

- 用对象身份 side table（跨 `struct-copy` 断）；
- 把 `srcloc` 放进 `key` / `slot`；
- 在 IR 节点上存“此源位置对应的指令列表”；
- 给所有 synthetic 指令伪造真实 `loc`；
- 假设一条源表达式只对应一条 BIR 指令。

---

## 6. 输出与确定性

### 6.1 内存

- `code-map : (code-label, bir-instr) -> code-position`（保持现有形态）；
- `code-positions : (listof code-position)`，按 `(section 顺序, address)` 排序，供序列化/listing；
- `source->positions : source -> (listof code-position)` 由 `code-positions` 分组派生，
  分组顺序按首次出现地址，不依赖 hash 遍历。

### 6.2 序列化（`.map` / JSON）

```racket
'((sources
   (0 #f)
   (1 (loc "app.rt" 12 18) direct #f)
   (2 (#f) derived 1)
   ...)
  (positions
   ((m main 0 #x80000000 0 0 1)
    ...)))
```

- `sources` 在**输出时**按 `code-positions` 首次出现顺序建立，parent 用索引；
- 同一 `source` 用 `equal?` 去重，索引确定；
- `positions` 用 `(code-label, bir-ordinal)` 而不是 struct，输出是纯数据；
- 不遍历 hash 生成输出顺序（`S10`/`E2`）。

### 6.3 地址 → 源位置

`code-positions` 已按地址排序，直接二分；或建区间表。
不需要额外的全局反向结构。

---

## 7. 不变量

| ID | 不变量 |
|---|---|
| SRC1 | `src = #f` 或 `source`；`#f` 是合法 none，不是错误 |
| SRC2 | source 是普通不可变值，随节点走；没有全局可变 source 状态 |
| SRC3 | `direct` 的 `loc` 必须来自 syntax；`derived`/`synthetic` 不伪造 `srcloc` |
| SRC4 | 所有 core-expr / f-* / i-* 都有 `src` 字段；允许 `#f` |
| SRC5 | 一个源表达式可映射多条指令；不要求 1:1 |
| SRC6 | typecheck / optimize 不得丢失 direct source |
| SRC7 | prologue / label / spill / reload 等必须有 `synthetic`/`derived` 来源或明确 `#f` |
| SRC8 | 输出顺序只由 section/指令顺序决定，不依赖 hash 遍历 |
| SRC9 | `code-map` 的 key 仍是 `(code-label, BIR instr)`；source 只是值的一部分 |
| SRC10 | asm 内部指令级 src 不要求与 region src 相同 |
| SRC11 | 在同一个 `f-stmt` 内，未显式指定来源的 BIR 指令共享该 stmt 的 source 值 |

---

## 8. asm 内部（阶段 7，已实现）

`asm-expr.instrs` / `f-asm.instrs` / `i-asm.instrs` 现在是 `(listof asm-instr)`：

```racket
(struct asm-instr (datum src) #:transparent)
```

- parse：`(asm-instr (stx->datum ins) (src-of ins))`；宏生成的无 srcloc 指令继承父来源；
- flow / BIR / vasm / asm-region 原样保留；
- `ar-region.instrs` 也是 `(listof asm-instr)`，`ar-instr` 额外保存 `src`；
- `native-fn` 展开一条 raw instr 为多条 native 时，每条 native 继承该 raw instr 的 `src`；
- `emit-asm-lines` 返回 `(values native lines)`，`lines` 的每项是 `native-line(rel, datum, src)`；
- emitter 生成的 region 边界 load/store 继承 `i-asm.src`，不伪造 raw 指令位置。

`i-asm` 的 `code-position.src` 仍是块级来源；native 指令级来源进入 `asm-listing`。

---

## 9. 迁移顺序（每一步可编译、可测试）

1. **基础设施**
   - 新增 `compiler/common/source.rkt`，在 `common/api.rkt` 导出；
   - 测试：构造/解析 parent、`source-loc` 回退、`source->datum` 确定性。
2. **front end**
   - 19 个 core-expr struct 加 `src`；所有构造点补 `#f`；
   - parse 写入 direct/derived；`expr-src`；
   - 测试：parse 后每个节点都有 `src`，loc 与 `stx-srcloc` 一致。
3. **typecheck / optimize**
   - `struct-copy` 路径不动；新建节点补 `(expr-src e)`；
   - 测试：typecheck/optimize 前后有 src 的节点数不减少、loc 不变（折叠除外）。
4. **flow**
   - `f-*` / `f-block` 加 `src`；`fb` 加当前来源；
   - `emit!` / `terminate!` 盖章；`emit-derived!` / `terminate-synthetic!`；
   - 测试：`if`/`while` 的 test、分支体、join move 的来源分别正确；
     一个表达式展开的多条语句共享同一个 `source` 值（`eq?`）。
5. **BIR**
   - `i-*` / `bir-block` / `bir-code` 加 `src`；`i-src` 通用访问器；
   - `lower-fstmt` / `lower-fterm` 的 `stamp-instrs`；
   - `slot-regs` 的 spill/reload；
   - 测试：函数内每条 BIR 指令都有 src；call 主体 = call 表达式；arg move = derived。
6. **machine / emit / code map**
   - `minstr.src`；marks 扩为 6 元组（含 `native-line` lines）；prologue mark；
   - `code-position.src` 全量；`code-positions` / `asm-listing`；
   - `image-result` 增加 listing；
   - 测试：code-map 每个 position 都有 src；listing 地址单调；反向分组正确。
7. **asm 内部**
   - `asm-instr` + `ar-instr.src` + native line src；
   - 测试：同一 asm 块内不同 raw 指令映射到不同 `srcloc`。

---

## 10. 测试清单

| 测试 | 断言 |
|---|---|
| parse | 每个 core-expr 有 src；`loc` 等于对应 `stx-srcloc` |
| 宏生成节点 | 无 `srcloc` 时继承父来源，不产生 `#f` 断链 |
| typecheck | src 不丢失（逐节点比较 loc） |
| optimize | 折叠结果保留原表达式 loc |
| flow | 1:N：一个表达式展开的多条 stmt 共享同一 `source` 值 |
| flow | 控制形式：test/分支/join 各自的来源 |
| lower | 每条 BIR 指令有 src；`i-call` 主体 direct |
| lower | 参数 staging 是 derived，parent 指向 call |
| slot-regs | spill/reload 的 parent 是触发指令 |
| emit | code-map 每个 position 的 src 非 `#f`（除非函数本身无源） |
| emit | prologue/label 是 synthetic，不伪造 loc |
| listing | native 指令偏移连续；组内继承 BIR 指令 src |
| 反向 | `source->positions` 的每条指令都属于该 `source` |
| 确定性 | 两次编译的 `code-positions` / 序列化 map 完全一致 |

---

## 11. 非目标

- 不做完整 DWARF / 行号表压缩；
- 不做增量重编译；
- 不把类型/槽信息放进 source；
- 不让 source 参与寄存器分配或 CFG 决策；
- 不要求每条 synthetic 指令都有真实 `loc`；
- 不引入跨编译稳定的 source-id ABI。

## 12. 实现落点（阶段 1–7）

| 层 | 文件 | 内容 |
|---|---|---|
| source 值 | `common/source.rkt` | `source` / direct / derived / synthetic / `sources->datum` |
| core-expr | `lang/rt/model.rkt` | 19 个 struct 的 `src`、`expr-src` |
| parse | `lang/rt/parse.rkt` | `current-src`、`src-of`，无 srcloc 时继承父来源 |
| typecheck / optimize | `lang/rt/typecheck.rkt`、`optimize.rkt` | 保留 / 继承 source；折叠结果继承 |
| flow | `lang/rt/flow.rkt` | `f-*` / `f-block` 的 `src`、`current-src`、`f-src`、derived/synthetic |
| BIR | `common/bir.rkt`、`bir/lower-rt.rkt` | `i-*` / `bir-block` / `bir-code` 的 `src`、`i-src`、lower 边界盖章；`asm-instr(datum, src)` |
| asm region | `asm-region/model.rkt`、`validate.rkt`、`vasm/elaborate.rkt` | `ar-instr.src`；raw instr 逐条保留；native 继承 raw src |
| spill/reload | `bir/slot-regs.rkt` | `derived(parent = 触发指令)` |
| machine | `machine/model.rkt`、`linearize.rkt` | `minstr.src` |
| emit | `backend/emit.rkt` | marks（ordinal + src + 逐行 native src）、prologue mark、`code-position.pos/src`、`code-positions`、`positions-by-source`、`asm-listing` |
| driver | `driver/image.rkt` | `image-result` 增加 `positions` / `asm-listing` |
| 测试 | `tests/srcloc-test.rkt` | 全链路、1:N、synthetic/derived、确定性 |

`tests/run.rkt` 现在也会把 rackunit 的 `FAILURE` 当作失败（以前只看退出码）。
