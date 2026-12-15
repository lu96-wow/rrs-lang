# 05 · compiler 数据形状（s-exp 参考）

> 范围：`compiler/` 当前实现的所有主要阶段数据，重点是
> `lang/rt` typed AST / storage-plan → core IR → 后端中间数据 → asm / image，
> 以及刚落地的 inline asm 切片。
>
> 这是一份“按当前代码抄下来”的参考，不是新设计。字段顺序就是代码里的位置顺序。
> 设计意图以 `design/` 为准；实现状态以本文和源码为准。

---

## 0. 通用约定

- 所有跨阶段数据都是 s-exp：tagged list、symbol、integer、boolean、string、
  proper list、bytes、`#f`。
- `src` 是显式字段：当前测试里基本都是 `#f`。设计目标是 `(src file start end)`；
  lower / 后端只透传，不解释。
- label 可以是 symbol / integer / string / 嵌套 list；lower 生成：
  ```scheme
  (block 0)        ; entry 与后续 block
  (ret 0)          ; call 返回 label
  ```
- vreg / slot id 是函数内 dense 整数 `0..n-1`。
- 类型 s-exp：
  ```scheme
  (bnum 8|16|32|64 signed?)     ; signed? 是 #t 或 #f
  (ptr τ)
  (lambda-ptr target)
  (struct label)
  (array τ n)
  bool | void | never | addr | val
  ```

流水线边界：

```text
text
 -> macro frontend
 -> macro-program
 -> rt declare/parse/check/storage   ; current frontend flow
 -> typed-fun + storage-plan + rt-declarations
 -> lower
 -> core IR
 -> cfg / liveness / interference / allocate / spill
 -> materialize
 -> final core IR
 -> frame / emit
 -> asm
 -> image
```

---

## 1. 宏前端数据（顶层形状）

语法对象本身不是 s-exp；只有 `stx->datum` 之后是普通 datum。
`macro-program` 的 printable 形状：

```scheme
(macro-program
  (source-order (path ...))
  (expansion-order (path ...))
  (modules ((path . macro-module) ...))
  (module-graph module-graph)
  (macro-graph macro-graph)
  (phase-store phase-store))
```

`source-order` 是 `(listof module-path)`。各子数据：

```scheme
(macro-module
  (path path) (lang lang) (scope (scope-id ...))
  (syntax (datum ...)) (definitions (macro-def ...))
  (bindings (macro-binding ...)) (protocol macro-protocol)
  (interface macro-interface) (source-form datum))
;; syntax     : (listof stx->datum)
;; definitions: (listof macro-def)
;; bindings   : (listof macro-binding)

(macro-def     kind phase hname name scope-ids form-index origin)
(macro-binding kind phase hname name scope-ids form-index origin source-path)
(macro-import  name kind hname phase source-path)
(macro-export  name kind hname phase origin)
(macro-require form paths origin replace? imports)
(macro-provide form origin replace? exports)
(macro-protocol requires provides)
(macro-interface path lang exports imports)

(module-graph
  (source-order (path ...))
  (nodes ((path module-node) ...))
  (require-edges (require-edge ...)))
;; ->datum view uses the same keyed shape, with node/edge datum forms
(module-node path lang require-forms provide-forms)
(require-edge from to form spec phase origin replace? form-index)
;; spec is now printable `(req-path ...)` / `(only-in ...)` tagged data

(macro-graph ((macro-edge from to phase form-index) ...))

(phase-store ((hname-datum (opaque procedure|phase-value|...)) ...))
```

`hname->datum`：

```scheme
(module-ref path phase defined-sym)
(local-ref name key-id)
```

`stx->datum` 会丢掉 scope / srcloc / props，只保留 datum；空表在 syntax 里是
`'nil`，转 datum 后也保留为 `'nil`。

细节见 `01`–`04` 与 `design/macro-frontend.md`。

---

## 2. rt 前端数据（`lang/rt/datum.rkt`）

### 2.1 typed fun / formal

```scheme
(typed-fun label name formals ret body src)
(typed-formal key type name)
```

### 2.2 typed AST

统一形状 `(ast tag src type field ...)`：

```scheme
(ast literal  src type datum)
(ast var      src type key)
(ast set      src type place value)
(ast if       src type test then else)
(ast when     src type test body)            ; body : (listof ast)
(ast while    src type test body)            ; body : (listof ast)
(ast return   src type value)                ; value = #f 表示 void return
(ast begin    src type exprs)                ; exprs : (listof ast)
(ast let      src type bindings body)        ; bindings : (listof binding)
(ast call     src type callee rands)         ; callee = function key
(ast lambda-ptr src type target)             ; target = function label
(ast call-ptr src type target rands)
(ast prim     src type name rands)           ; name = '+, 'band, ...
(ast void     src type)
```

`binding`：

```scheme
(binding key type init src)
```

### 2.3 place

```scheme
(place var   src type key)
(place field src type base field-key)
(place index src type base index)
(place deref src type ptr)
```

### 2.4 typed asm

```scheme
(ast asm src type
     (bind   ((asm-name mode source-key source-type) ...))
     (fixed  ((asm-name preg) ...))
     (effects (effect ...))
     (instrs ((datum src) ...)))
```

其中：

```scheme
mode        = in | out | inout | temp
source-key  = rt 变量 key；temp 为 #f
source-type = rt 变量类型；temp 为显式类型
preg        = x3 .. x31
effect      = :memory-read | :memory-write
datum       = native RISC-V 指令 s-exp
```

`datum` 使用 **native operand order**，例如 store 是 `(sb 0 base src)`；
操作数里可以出现 asm-name、立即数、CSR 名称等。

### 2.5 storage-plan

```scheme
(storage-plan
  (vregs  ((plan-vreg id key type kind name) ...))
  (slots  ((plan-slot id key kind type name) ...))
  (params ((plan-param index key slot) ...))
  (sret   (slot-id ...)))
```

注意 `plan-slot` 的顺序是 `id key kind type name`；
core `slot` 的顺序是 `id type kind name`。

kind：

```text
vreg kind : param | local | temp | asm | fixed
slot kind : param | local | aggregate | sret | spill
```

### 2.6 declarations

```scheme
(rt-declarations
  (path m)
  (types   ((type-decl key name type) ...))
  (funs    ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type) ...))
  (structs ((struct-decl key size align fields) ...))
  (exports ((export name space key) ...))
  (imports ((import name space key) ...)))
```

`struct-decl.fields`：

```scheme
((field-key offset type) ...)
```

---

## 3. core IR（`core/ir.rkt`）

### 3.1 module / global / fun

```scheme
(module path globals funs)

(global label type init)
;; init 目前是声明数据透传；设计意图：(zero) | (imm n) | (addr label) | (code label)

(fun label name params ret vregs slots entry blocks src)

(param slot-id)
(vreg  id type kind name key)
(slot  id type kind name)
(block label instrs term src)
```

### 3.2 操作数

```scheme
(v id)      ; vreg
(s id)      ; frame slot
(g label)   ; global
(c label)   ; code
(i n)       ; integer immediate
(p preg)    ; physical register（仅 materialize 之后 / final IR）
```

### 3.3 指令

统一形状：

```scheme
(op src arg ...)
```

非 terminator 指令表（`core/schema.rkt` 的角色表）：

```scheme
(const      src dst const)
(mov        src dst value)
(binop      src op dst a b)
(cmp        src cc dst a b)
(norm       src dst value type)
(lea        src dst base off)
(load       src type dst base off)
(store      src type base off value)
(copy-bytes src dst-addr src-addr n)
(zero-bytes src dst-addr n)
(global-get src dst global)
(global-set src global value)
(call       src dst code arg ... ret-label)    ; dst 可以是 #f
(asm        src ...见 3.4...)
```

`binop.op`：

```text
add sub mul div rem divu remu and or xor shl shr sar
```

`cmp.cc`：

```text
eq ne lt le gt ge ltu leu gtu geu
```

terminator（每个 block 恰好一个，且不出现在 `instrs` 里）：

```scheme
(jump src label)
(brz  src value zero-label nonzero-label)
(brnz src value nonzero-label zero-label)
(ret  src value)        ; value = #f 表示 void return
```

操作数角色：

```text
dst       寄存器目标
dst-mem   vreg 或 slot 目标
value     vreg / imm / global / code
mem-value vreg / slot / imm / global / code / #f
addr      vreg / slot
```

`load` / `store` 的 `off` 只允许立即数 `(i n)`。

### 3.4 inline asm：pre-RA 形状

```scheme
(asm src
     (bind    ((asm-name vreg-id mode) ...))
     (fixed   ((vreg-id preg) ...))
     (effects (effect ...))
     (reads   (vreg-id ...))
     (writes  (vreg-id ...))
     (instrs  ((datum src) ...)))
```

要点：

- `in/out/inout` 的 `vreg-id` 直接复用变量已有 vreg；`temp` 是 lower 新建的
  `kind=asm` vreg。
- `fixed` 只引用 temp 的 vreg id。
- `reads` 是排序后的 **upward-exposed read**：asm 内第一次写之前的读。
  asm 自己 `li` 定义再读的 temp 不会出现在 `reads` 里。
- `writes` 是排序后的全部写 id；fixed vreg 也加入 `writes`。
- `datum` 里仍然使用 asm-name，尚未替换成 preg。

### 3.5 inline asm：final 形状

materialize 之后：

```scheme
(asm src
     (effects (effect ...))
     (instrs  ((datum src) ...)))
```

此时没有 `bind` / `fixed` / `reads` / `writes`，`datum` 里的 asm-name 已替换为
物理寄存器 symbol（如 `x31`、`x8`）。

---

## 4. 后端中间数据

### 4.1 cfg（`core/cfg.rkt`）

```scheme
(cfg
  (entry id)
  (labels ((label id) ...))
  (blocks ((id label succs preds depth) ...))
  (rpo (id ...))
  (positions ((id first end) ...)))     ; end exclusive
```

block id 按 core block 顺序 dense 编号。

### 4.2 bitset（`core/bitset.rkt`）

```scheme
(bits n (word ...))
```

`word` 是 32-bit mask；`n` 是位数。公开数据里活集用 bitset，查询时转成排序 id 列表。

### 4.3 live-info（`core/liveness.rkt`）

```scheme
(live-info
  (nvregs n)
  (live-in  ((bits n (word ...)) ...))   ; index = block id
  (live-out ((bits n (word ...)) ...))
  (call-live (vreg-id ...))
  (barrier-sites ((pos kind (vreg-id ...)) ...))
  (dead-pure (pos ...)))
```

没有逐位置 `live-before/after` 字段；需要时通过 `fold-block-live` 反向扫描 core IR
派生。

### 4.4 ra-problem（`core/interference.rkt`）

```scheme
(ra-problem
  (nvregs n)
  (k 16)
  (candidates (x8 x9 x10 x11 x12 x13 x14 x15 x16 x17 x18 x19 x20 x21 x22 x28))
  (adj ((neighbor-id ...) ...))          ; index = vreg id
  (fixed ((vreg-id preg) ...))
  (forbidden ((vreg-id (preg ...)) ...))
  (forced (vreg-id ...))                 ; call-live，已离图
  (spillable (vreg-id ...))
  (unspillable (vreg-id ...))            ; fixed vreg
  (cost (weight ...))                    ; index = vreg id
  (moves ((dst-vreg src-vreg) ...)))     ; 来自 mov 的软 coalescing hint
```

普通指令干涉：

```text
defs × (live-after ∪ defs)
```

asm 干涉事件：

```text
all-asm-vregs = bind 里的 vreg ∪ fixed vreg
all-asm-vregs × (live-after ∪ all-asm-vregs)
```

### 4.5 allocation（`core/allocate.rkt`）

```scheme
(allocation
  (colors ((vreg-id preg) ...))
  (spilled (vreg-id ...))
  (forced (vreg-id ...))
  (stats ((k n) (nodes n) (colored n) (spilled n))))
```

`fixed` 预着色直接出现在 `colors` 中，preg 不要求是候选寄存器。

### 4.6 spill-map（`core/spill.rkt`）

```scheme
(spill-map
  (slots ((slot id type kind name) ...))    ; newly created home slots
  (homes ((vreg-id slot-id) ...))           ; vreg -> home slot id
  (remat ((vreg-id const-operand) ...)))
```

- `slots`：每个槽型 spilled vreg 一个 entry；同一类型、不干涉的 spilled vreg
  可以共享同一个 slot（`spill-slots` 传入 live-info 时启用）。
- `remat`：唯一 def 是纯 `const` 的 spilled vreg 不占槽；materialize 会丢弃该
  const 定义，并在每个 use 处重新生成操作数（`value/addr` 用 scratch，
  `mem-value` 直接替换成 `(i ...) / (g ...) / (c ...)`）。
- 被 inline asm `bind` 引用的 vreg 不参与 remat。
- slot 本体就是 core slot；追加进 core fun 的 slots 时按 slot id 去重。

### 4.7 frame-layout / frame-map（`core/frame.rkt`）

当前按 `rt-abi.md` RA1 收口：低地址到高地址是
`header 24 | ptr 区 | raw 区 | value 区`；`align >= 8`，不再是固定 16；
`val` 类型槽进 value 区，`kind = ptr` 的槽进 ptr 区，其余进 raw 区。

```scheme
(frame-layout
  (size n)
  (align n)                              ; >= 8，按 raw 字段最大自然对齐
  (header 24)
  (params ((param-index offset kind width align) ...))
  ;; kind = raw | value | ptr | sret；sret 在源级参数之后
  (slots  ((slot-id offset) ...))
  (ptr (base count))                     ; rt 源语言默认 count = 0
  (raw (base size count))                ; count = ceil(size / 8)
  (val (base count)))                    ; 8 字节 / 槽

(frame-map ((fun-label frame-layout) ...))
```

编译期 frame-layout 到运行时/GC `layout` 描述符的投影：

```scheme
(frame-layout->layout fl)
=>
(layout
  (size n)
  (align n)
  (ptr (base count))
  (raw (base size count))
  (val (base count))
  (n-param <源级形参数>)
  (params ((i offset kind width align) ...))
  (flags (sret? <bool>)
         (all-value-init? <bool>)
         (has-raw? <bool>)))
```

槽分类/类型约束：

```scheme
type-value?                  ; val
type-raw-scalar?             ; bnum / bool / addr / (ptr τ) / lambda-ptr
type-register-allocatable?   ; = type-raw-scalar?；val 与聚合不能进 vreg
```

`verify-core` 会拒绝 type 不是 `type-register-allocatable?` 的 vreg；
`lower` 也会对 `storage-plan` 里的非法 vreg 类型产生 diagnostic。

### 4.8 pipeline 结果

单函数（`core/pipeline.rkt`）：

```scheme
(backend-result
  (final fun|#f)
  (cfg cfg|#f)
  (live live-info|#f)
  (ra-problem ra-problem|#f)
  (allocation allocation|#f)
  (spill-map spill-map|#f)
  (diagnostics (diagnostic-datum ...)))
```

整模块：

```scheme
(module-backend-result
  (final module|#f)
  (frame-map frame-map|#f)
  (asm asm|#f)
  (diagnostics (diagnostic-datum ...)))
```

---

## 5. asm / image

### 5.1 asm s-exp（`core/asm.rkt`）

```scheme
(asm (item ...))

(label name)
(insn mnemonic operand ...)
(raw datum src)
```

`insn` operand：

```scheme
preg symbol      ; x8, x27, ...
integer          ; immediate
(sym label)      ; code/data/layout label
```

`raw` 是 inline asm 的 native 指令，image 直接透传给 upstream，不再做 operand 重排。

### 5.2 image（`core/image.rkt`）

```scheme
(image
  (base n)
  (entry n)
  (segments ((name kind start size bytes) ...))
  (symbols  ((label addr) ...))
  (bytes flat-bytes))
```

---

## 6. 诊断

```scheme
(diagnostic who msg form)     ; diagnostic->datum，丢弃 srcloc
```

纯 pass 只返回诊断数据；只有 driver 边界把非空诊断变成异常。

---

## 7. 全链路样例：inline asm

输入 typed asm（向 UART 写 `A`）：

```scheme
(typed-fun main "main" () void
  (ast asm #f void
       (bind ((uart temp #f (ptr (bnum 8 #f)))
              (ch   temp #f (bnum 8 #f))))
       (fixed ((uart x31)))
       (effects (:memory-write))
       (instrs (((li uart 268435456) #f)
                ((li ch 65) #f)
                ((sb 0 uart ch) #f))))
  #f)
```

lower 后的 core fun：

```scheme
(fun main "main" () void
  ((vreg 0 (ptr (bnum 8 #f)) asm uart #f)
   (vreg 1 (bnum 8 #f)      asm ch   #f))
  ()
  (block 0)
  ((block (block 0)
          ((asm #f
                (bind ((uart 0 temp) (ch 1 temp)))
                (fixed ((0 x31)))
                (effects (:memory-write))
                (reads ())
                (writes (0 1))
                (instrs (((li uart 268435456) #f)
                         ((li ch 65) #f)
                         ((sb 0 uart ch) #f)))))
          (ret #f #f)
          #f))
  #f)
```

cfg / live-info：

```scheme
(cfg (entry 0)
     (labels (((block 0) 0)))
     (blocks ((0 (block 0) () () 0)))
     (rpo (0))
     (positions ((0 0 2))))

(live-info
  (cfg (cfg ...))
  (nvregs 2)
  (live-in  ((bits 2 (0))))
  (live-out ((bits 2 (0))))
  (call-live ()))
```

ra-problem：

```scheme
(ra-problem (nvregs 2) (k 16)
            (candidates (x8 x9 x10 x11 x12 x13 x14 x15 x16 x17
                          x18 x19 x20 x21 x22 x28))
            (adj ((1) (0)))
            (fixed ((0 x31)))
            (forbidden ())
            (forced ())
            (spillable (1))
            (unspillable (0))
            (cost (1 1))
            (moves ()))
```

allocation：

```scheme
(allocation (colors ((0 x31) (1 x8)))
            (spilled ()) (forced ())
            (stats ((k 16) (nodes 2) (colored 2) (spilled 0))))
```

final fun：

```scheme
(fun main "main" () void () () (block 0)
  ((block (block 0)
          ((asm #f
                (effects (:memory-write))
                (instrs (((li x31 268435456) #f)
                         ((li x8 65) #f)
                         ((sb 0 x31 x8) #f)))))
          (ret #f #f)
          #f))
  #f)
```

frame-map 与 emitted asm：

```scheme
(frame-map
  ((main (frame-layout (size 24) (align 8) (header 24)
                       (params ()) (slots ())
                       (ptr (24 0)) (raw (24 0 0)) (val (24 0))))))

(asm ((label main)
      (label (main (block 0)))
      (raw (li x31 268435456) #f)
      (raw (li x8 65) #f)
      (raw (sb 0 x31 x8) #f)
      (insn ld x30 x27 0)
      (insn ld x31 x27 16)
      (insn add x27 x23 x31)
      (insn jalr x0 x30 0)))
```

一个普通函数（标量参数 + 加法）的 core / final 片段：

```scheme
;; core
(fun add "add"
     ((param 0 (bnum 32 #t) "x") (param 1 (bnum 32 #t) "y"))
     (bnum 32 #t)
     ((vreg 0 (bnum 32 #t) param "x" x)
      (vreg 1 (bnum 32 #t) param "y" y)
      (vreg 2 (bnum 32 #t) temp  "+" #f))
     ((slot 0 (bnum 32 #t) param "x")
      (slot 1 (bnum 32 #t) param "y"))
     (block 0)
     ((block (block 0)
             ((load  #f (bnum 32 #t) (v 0) (s 0) (i 0))
              (load  #f (bnum 32 #t) (v 1) (s 1) (i 0))
              (binop #f add (v 2) (v 0) (v 1))
              (norm  #f (v 2) (v 2) (bnum 32 #t)))
             (ret #f (v 2))
             #f))
     #f)

;; final
(fun add "add"
     ((param 0 (bnum 32 #t) "x") (param 1 (bnum 32 #t) "y"))
     (bnum 32 #t)
     ()
     ((slot 0 (bnum 32 #t) param "x")
      (slot 1 (bnum 32 #t) param "y"))
     (block 0)
     ((block (block 0)
             ((load  #f (bnum 32 #t) (p x9) (s 0) (i 0))
              (load  #f (bnum 32 #t) (p x8) (s 1) (i 0))
              (binop #f add (p x8) (p x9) (p x8))
              (norm  #f (p x8) (p x8) (bnum 32 #t)))
             (ret #f (p x8))
             #f))
     #f)
```

---

## 8. 当前实现注意点

1. **rt 前端已接入 flow**：reader/macro/declare/parse/check/optimize/storage/
   lower 均产出 printable s-exp；typed AST / storage-plan / declarations 可由
   真实源码流水线产生。
2. **`src` 是显式字段**：parse 后通常为 `(src source start end)`，lower 与后端只透传。
3. **asm `reads` 是 upward-exposed**：不是 raw 指令的全部读；方向校验仍看全部读写。
4. **asm `fixed` 只允许 temp，preg 是 `x3..x31`**；raw 里禁止 label / branch /
   jump / call / ret / mret / sret / `la`，普通 raw 操作数禁止物理寄存器（`x0` 除外）。
5. **asm raw 是 native operand order**：例如 store 是 `(sb 0 base src)`；
   普通 emit 生成的是 `(insn sb src base off)`，由 image 层转换。
6. **`global` 的 init 是显式数据**：lower 构造 `(i n)` / `(g label)` / `(c label)` /
   `(bytes ...)` 或 `#f`；非静态初始化进入 `#%image-init`。
7. **`bitset` 字是 32-bit**，不是 64-bit。
8. **槽复用/remat/move hint 已接入**：`spill-slots` 按干涉图复用同尺寸槽；
   `spill-map` 有 `slots / homes / remat` 字段；`ra-problem` 的 `moves` 用于 `mov`
   coalescing hint。
9. **RA1/RA2 已接入**：frame layout 目前是 rt 的 raw 槽区 + 3 字帧头；
   `registers.rkt` 定义 ABI 角色常量，emit/boot 使用语义名；`layout` 数据保留在
   编译器侧，暂不生成到镜像。prologue / 栈检查 / code-desc / GC 扫描仍属于后续。
10. **会话状态**：scope/key/symbol 计数器与 binding 表位于显式 `scope-world`，
    driver 每次编译创建新 world；不再使用模块级全局计数器或全局 scope 表。

---

## 9. 源码索引

| 位置 | 内容 |
|---|---|
| `compiler/lang/rt/datum.rkt` | typed AST / place / storage-plan / declarations |
| `compiler/lang/rt/lower.rkt` | typed AST + plan → core IR，含 asm lower |
| `compiler/core/types.rkt` | 类型 s-exp + size/align |
| `compiler/core/ir.rkt` | core IR / operand / asm 访问器 |
| `compiler/core/schema.rkt` | 指令操作数角色表、instr reads/writes |
| `compiler/core/asm-analysis.rkt` | inline asm 的 instruction-effects / 校验 |
| `compiler/core/cfg.rkt` | cfg |
| `compiler/core/bitset.rkt` | bitset |
| `compiler/core/liveness.rkt` | live-info + fold-block-live |
| `compiler/core/interference.rkt` | ra-problem（含 asm clique / fixed） |
| `compiler/core/allocate.rkt` | allocation |
| `compiler/core/spill.rkt` | spill-map / 槽复用 / const remat |
| `compiler/core/materialize.rkt` | final core IR |
| `compiler/core/frame.rkt` | frame-layout / frame-map / layout 投影 |
| `compiler/core/asm.rkt` | asm item（label / insn / raw / sym） |
| `compiler/core/emit.rkt` | final IR → asm |
| `compiler/core/image.rkt` | asm/data → core-flow → image |
| `compiler/core/pipeline.rkt` | backend-result / module-backend-result |
| `compiler/macro/model.rkt` | macro-program 顶层 datum |
| `compiler/common/module-graph.rkt` | module-graph datum |
| `compiler/common/diagnostic.rkt` | diagnostic datum |
