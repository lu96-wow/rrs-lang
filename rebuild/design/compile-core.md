# 编译核心与后端：Core IR、分析与汇编

共享 Core IR 和后端引擎是语言无关基础设施。语言层输出 core 记录；后端通过 profile 提供 op schema、ABI/frame policy、emit/metadata 等扩展点。

## 1. Core IR 实体与 facet

### 1.1 Module / Function / Global

```racket
(struct label
  (parts           ; (listof symbol | string | exact-integer | label)，规范化为链
   ) ...)           ; 代码/数据/链接符号统一 label 身份，跨 world 比较前规范化

(struct core-module-index
  (path            ; module-id 或合成 program 模块路径
   global-ids      ; (listof global-id)，按源码/声明顺序
   function-ids    ; (listof function-id)，按声明/模块顺序
   entry-label     ; 入口 code label
   image-init-label) ; #f | image-init code label
  ...)

(struct core-function
  (id              ; function-id
   label           ; label，链接身份
   name            ; 显示名
   params          ; (listof core-param)
   ret-type        ; core-type
   vregs           ; (listof core-vreg)
   slots           ; (listof core-slot)
   entry-block     ; block label
   blocks          ; (listof core-block)，按 block 顺序
   srcloc           ; 函数声明/定义位置
   meta)           ; #f | profile metadata（不可解释、可打印）
  ...)

(struct core-param
  (slot-id         ; 参数所在 frame slot
   ) ...)

(struct core-global
  (id              ; global-id
   label           ; label
   type            ; core-type
   init            ; #f | core-init 变体
   srcloc)
  ...)

(struct core-type
  (kind            ; bnum | bool | void | never | addr | val | char | string |
                   ; bytes | ptr | lambda-ptr | struct | array | vector
   fields)         ; 各 kind 的强类型字段；struct 必须自带 size/align，
                   ; 使 backend 不依赖语言层类型库
  ...)

(struct init-imm (value) ...)
(struct init-global-ref (label) ...)
(struct init-code-ref (label) ...)
(struct init-bytes (bytes) ...)
```

Core 类型是语言类型的**已投影**结果：char -> bnum32、string/bytes -> ptr b8、
vector -> array；struct 的 core-type 必须携带 `type-id + size + align`（或等价
布局记录），否则共享 backend 无法独立计算 frame/g load offset。

对应 facet：

| Facet | Value |
|---|---|
| `(module, module/core)` | `core-module-index` |
| `(function, function/core)` | `core-function` |
| `(global, global/core)` | `core-global` |

### 1.2 VReg / Slot / Block / Instruction

```racket
(struct core-vreg
  (id              ; 非负整数，函数内 dense
   type            ; core-type
   kind            ; param | local | temp
   name            ; 显示名
   key)            ; 上游 ref（local-id / symbol-ref），用于溯源
  ...)

(struct core-slot
  (id              ; 非负整数，函数内 dense
   type
   kind            ; param | local | aggregate | sret
   name
   key)
  ...)

(struct core-block
  (label           ; block label（label）
   instrs          ; (listof core-instr)
   term            ; #f | core-term
   srcloc)
  ...)

(struct core-instr
  (op              ; symbol：见 op 列表
   origin          ; origin（内含 srcloc 或合成父级；用户源指令必须有 srcloc）
   operands        ; (listof core-operand)
   ...)
  ...)

(struct core-term
  (op              ; jump | brz | brnz | ret | tailcall | tailcall-ptr |
                   ; tailcall-app | tailcall-app-list | trap
   origin          ; 同 core-instr
   operands
   ...)
  ...)
```

Operand 使用强类型 variant，而不是 `(v id)` s-exp：

```racket
(struct vreg-operand (id) ...)
(struct slot-operand (id) ...)
(struct global-operand (label) ...)
(struct code-operand (label) ...)
(struct imm-operand (value) ...)
(struct preg-operand (preg) ...)       ; 仅 final IR
```

### 1.3 rt profile 的 op 集合

```text
const mov binop cmp norm lea load store copy-bytes zero-bytes
global-get global-set brz brnz jump
call call-ptr tailcall tailcall-ptr ret
asm
```

核心 terminator 集合：

```text
jump brz brnz ret tailcall tailcall-ptr tailcall-app tailcall-app-list trap
```

各 op 的 schema/role/arity/purity/barrier/point 由 `backend-profile` 的 op-spec 声明；共享引擎按 schema 做 verify/liveness/emit 调度。

### 1.4 Inline Asm 记录

pre-RA：

```racket
(struct inline-asm
  (bindings        ; (listof asm-bind)，把 asm 名绑定到 vreg id
   fixed           ; (listof (cons id preg))
   effects         ; (listof effect)
   reads           ; (listof vreg-id)
   writes          ; (listof vreg-id)
   instrs          ; (listof asm-raw-instr)，datum + srcloc
   ...)

(struct asm-bind
  (name            ; symbol
   id              ; vreg-id
   mode            ; in | out | inout | temp
   ...)
  ...)
```

final RA 后：

```racket
(struct final-inline-asm
  (effects         ; (listof effect)
   instrs)         ; (listof (cons datum srcloc))
  ...)
```

`core-instr` 通过 op=`asm` 携带 `inline-asm` 或 `final-inline-asm`；最终 IR 只保留 effects/instrs。

## 2. Backend 分析 facet

分析结果都是函数实体上的 facet，不要求再用 `backend-result` 大对象汇总。

| Facet | Value 记录 | 主要内容 |
|---|---|---|
| `(function, function/verified)` | `verify-result` | 验证诊断引用/状态 |
| `(function, function/reduced)` | `core-function` | DCE 后 IR |
| `(function, function/cfg)` | `cfg` | entry/labels/blocks/rpo/positions |
| `(function, function/live-info)` | `live-info` | nvregs/live-in/live-out/call-live/barrier-sites/dead-pure |
| `(function, function/weights)` | `weights` | ref/save/moves 权重 |
| `(function, function/ra-problem)` | `ra-problem` | nvregs/k/candidates/adj/fixed/forbidden/forced/spillable/unspillable/cost/moves |
| `(function, function/allocation)` | `allocation` | colors/spilled/forced/stats |
| `(function, function/spill-map)` | `spill-map` | slots/homes/remat |
| `(function, function/spill-plan)` | `spill-plan` | segments/stats |
| `(function, function/final)` | `core-function`（含 `preg-operand` / final asm） | 最终 IR |
| `(function, function/frame)` | `frame-layout` | size/align/header/params/slots |
| `(module, module/asm)` | `asm-program` | label/insn/raw items |
| `(module, module/data)` | `data-program` | align/label/value/reserve/bytes 等 data item |
| `(module, module/metadata)` | `metadata-program` | profile 生成的 metadata data items（如 call-desc） |

### 2.1 关键分析记录

```racket
(struct cfg
  (entry           ; block-id
   labels          ; ((label . id) ...) 或有序记录
   blocks          ; (listof cfg-block)
   rpo             ; (listof block-id)
   positions       ; (listof (list id first end))，end exclusive
   ...)

(struct cfg-block
  (id label succs preds depth)
  ...)

(struct live-info
  (nvregs
   live-in         ; index = block id，bitset 记录
   live-out
   call-live       ; (listof vreg-id)
   barrier-sites   ; (listof barrier-site(pos kind vregs))
   dead-pure       ; (listof pos)
   ...)

(struct weights
  (ref             ; ((vreg-id . weight) ...) 有序记录
   save
   moves)          ; (listof move-weight)
  ...)

(struct ra-problem
  (nvregs
   k
   candidates      ; (listof preg)
   adj             ; (listof (listof vreg-id))，索引即 id
   fixed
   forbidden       ; (listof (listof preg))
   forced
   spillable       ; bitset
   unspillable     ; bitset
   cost            ; 向量/记录
   moves)          ; (listof (v1 v2 weight))
  ...)

(struct allocation
  (colors          ; ((vreg-id . preg) ...)
   spilled         ; (listof vreg-id)
   forced
   stats)          ; stats 记录
  ...)

(struct spill-map
  (slots           ; (listof core-slot)
   homes           ; ((vreg-id . slot-id) ...)
   remat)          ; ((vreg-id . const-operand) ...)
  ...)

(struct spill-plan
  (segments        ; (listof spill-segment)
   stats)
  ...)

(struct frame-layout
  (size
   align
   header
   params          ; (listof (list index offset kind width align))
   slots)          ; (listof (list slot-id offset))
  ...)
```

### 2.2 CFG / liveness 约束

- block id 按 core block 顺序 dense 分配；
- `cfg.positions` 与 `core-block` 的指令+terminator 数量一致；
- `live-info` 的 `bitset` 是纯数据记录（bit 列表/整数），不依赖可变位向量跨层；
- `barrier-sites` 位置与 block position 对齐；
- 分析 facet 的 deps 指向其输入的 core/reduced IR。

## 3. Profile 与后端配置

Profile 是配置对象，不属于语义数据：

```racket
(struct backend-profile
  (name
   abi-version
   roles           ; role-spec 列表：operand 类别与读写语义
   ops             ; op-spec 列表：schema/arity/purity/barrier/point/emit
   abi             ; frame header size / frame-layout builder / helpers / scratch regs
   pipeline        ; fun/module flow 扩展阶段与 emit stage
   metadata        ; module metadata emitter
   artifact)       ; world artifact builder
  ...)
```

约束：

- profile 是显式传入 translator 的不可变配置；
- profile 本身不进 `compile-store` 的语义 facet；可在配置命名空间里保存一份，仅用于查询；
- 共享 engine 不得检查 `name = 'rt/scheme` 来走不同分支；差异通过 profile 的字段/回调表达；
- profile 的 `profile-summary` 是可打印配置摘要，不是 backend 数据。

## 4. 汇编与数据项

```racket
(struct asm-program
  (items           ; (listof asm-item)，按代码顺序
   ...)

(struct asm-label-item
  (name            ; label
   ...)

(struct asm-insn-item
  (mnemonic        ; symbol
   operands)       ; (listof asm-operand)
  ...)

(struct asm-raw-item
  (datum           ; 原生 RISC-V instruction datum
   srcloc)         ; inline asm 源位置
  ...)

(struct asm-operand-reg (preg) ...) ; 物理寄存器 symbol
(struct asm-operand-imm (value) ...) ; 立即数
(struct asm-operand-sym (label) ...) ; 符号/标签引用
```

数据项：

```racket
(struct align-item (value) ...)
(struct label-item (name) ...)
(struct value-item (size value) ...)
(struct reserve-item (size) ...)
(struct bytes-item (bytes) ...)
```

规则：

- `asm-raw-item` 和所有带用户 asm 的指令保留 `srcloc`；
- label/符号在 asm 层使用统一 `label` 身份，最终链接到 world symbol；
- 数据项只描述物理布局，不携带语言语义；
- 后端 emitter 只接受 profile op-spec 中声明的 op；遇到未知 op 是诊断。

## 5. 下一层需要什么

World / Link / Image 层需要：

1. 每个模块的 `(module, module/core)` 索引与每个函数的 `(function, function/final)` 信息（用于生成 raw code ABI 和导出数据 size/align）；
2. `(function, function/frame)`：frame size/header/param offsets，用于导出 code-abi；
3. `(module, module/asm)`、`(module, module/data)`、`(module, module/metadata)`；
4. 模块声明的 exports/imports 身份投影（哪些符号对外导出）；
5. profile 提供的 artifact builder 配置。

## 6. 可打印视图

- `function/cfg`：按 block 打印 entry/labels/succs/preds/rpo/positions；
- `function/live-info`：按 block 打印 live-in/out bitset（转 ID 列表）；按 barrier-sites 打印位置/kind/vregs；
- `function/ra-problem`：打印 candidates、adj、cost、moves；
- `function/allocation`：打印 colors/spilled/forced/stats；
- `function/spill-map` / `spill-plan`：打印 slots/homes/remat/segments；
- `function/frame`：打印 header/size/align/params/slots offset；
- `module/asm`：按 asm item 顺序打印；
- 所有视图可从 store 沿 deps 展开查看上游 core/AST/srcloc。

## 7. 不变量

| ID | 不变量 |
|---|---|
| CC1 | Core IR 是语言无关记录；不携带语言 AST/语法/宏对象 |
| CC2 | 跨实体只引用 ID；operand 使用强类型 variant 而非 s-exp tag |
| CC3 | 每个指令/asm/分析记录保留 srcloc 或可追踪 origin |
| CC4 | 分析 facet 以 function-id 索引，按需计算；不确定顺序的 hash 表必须排序输出 |
| CC5 | profile 是只读配置；共享 engine 不按语言名分支 |
| CC6 | 后端 emit 接受 declared op-spec；未知 op/缺 emit handler 为诊断 |
| CC7 | frame/ABI 是显式记录，数值布局有单一来源和校验 |
