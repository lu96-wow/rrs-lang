#lang racket/base

(require racket/list)

;; BIR（08 §5）：两个 profile 的共同目标。
;;
;; v1 切片：槽级 + 显式基本块，没有虚拟寄存器。
;; bir-code.blocks 是基本块序列；block 的 term 是 jump/branch/return/tailcall/trap
;; 或 #f（fallthrough）。backend/测试通过 bir-code-instrs 展平成带 label 的指令列。
;; 所有寄存器只在 emit 内部作短生命期 scratch（13 §3）。

(provide
 (struct-out bir-module)
 (struct-out bir-global)
 (struct-out bir-code)
 (struct-out bir-block)
 bir-code-instrs
 (struct-out i-const) (struct-out i-mov) (struct-out i-binop) (struct-out i-norm) (struct-out i-cmp)
 (struct-out i-load) (struct-out i-store) (struct-out i-addrof) (struct-out i-addr)
 (struct-out i-copy-at) (struct-out i-zero)
 (struct-out i-label) (struct-out i-jump) (struct-out i-brz) (struct-out i-brnz)
 (struct-out i-call) (struct-out i-tailcall) (struct-out i-ret)
 (struct-out i-global-get) (struct-out i-global-set)
 (struct-out i-asm)
 (struct-out asm-instr)
 (struct-out i-spill) (struct-out i-reload)
 bir-code? bir-code-home-map-at bir-code-home-at
 i-label? i-jump? i-brz? i-brnz? i-ret? i-call? i-tailcall?
 i-const? i-mov? i-binop? i-norm? i-cmp? i-load? i-store? i-addrof? i-addr?
 i-copy-at? i-zero?
 i-global-get? i-global-set? i-asm? i-spill? i-reload? i-label-id
 i-src)



;; 模块级全局：label = 链接符号链；init = 整数/布尔/#f（#f = 零初始化）/ (layout sym kind)
(struct bir-global (label type init) #:transparent)

;; params = (list slot)，与 formals 一一对应（顺序即 C8 的参数槽）
;; ret    = 函数返回类型（type struct）；void/never 不占值槽
;; blocks = (listof bir-block)，entry 是入口 block label。
;; term 为 i-jump / i-brz / i-brnz / i-ret / i-tailcall，或 #f（fallthrough）。
;; regs = hash slot -> preg，或 #f：槽的寄存器 home（BIR 级槽分配）。
;; instr-homes = hash (eq?) BIR instr/term -> hash slot -> preg | #f，或 #f：
;;   该指令处 home 是否生效；#f 表示槽在这一段走帧槽。
;;   map 覆盖 regs 里的所有 home 槽，缺失的指令/槽回退到 regs。
;; asm-colors = hash (eq?) i-asm -> hash vreg-name -> preg | slot，或 #f：
;;   preg = 已着色的 asm vreg；slot = frame spill home。
;; asm-plans = hash (eq?) i-asm -> (listof asm-plan-*)，或 #f：
;;   逐 raw asm 指令的 spill load/store/native rewrite 计划。
;; 二者均由统一分配写入，lower 只消费。
;; src = 函数定义来源（prologue / label 的 synthetic parent）。
(struct bir-code (label sym params ret layout entry blocks regs instr-homes src asm-colors asm-plans) #:transparent)
(struct bir-block (label instrs term src) #:transparent)

;; 兼容层：backend/测试仍可把 blocks 展平成带 label 的指令列。
;; 条件分支用 i-brz/i-brnz；fallthrough 由 block 顺序决定。
(define (bir-code-instrs c)
  (append*
   (for/list ([b (in-list (bir-code-blocks c))])
     (append (list (i-label (bir-block-label b) (bir-block-src b)))
             (bir-block-instrs b)
             (if (bir-block-term b) (list (bir-block-term b)) '())))))

(struct bir-module (path globals codes) #:transparent)

;; 当前指令处的 home 表；没有表则回退到 regs。
(define (bir-code-home-map-at c i)
  (and (bir-code-instr-homes c)
       (hash-ref (bir-code-instr-homes c) i #f)))

;; 当前指令处的 slot home；#f = 该区间走帧槽。
(define (bir-code-home-at c i s)
  (define h (bir-code-home-map-at c i))
  (if h
      (hash-ref h s #f)
      (hash-ref (bir-code-regs c) s #f)))

;; 指令（src : source | #f，见 design/notes/srcloc-mapping.md）
;; i-mov / i-norm / i-store / i-global-set 已经有名为 src 的操作数；
;; 这四条指令的来源字段叫 osrc，其余指令叫 src。统一用 i-src 读取。
(struct i-const (dst op src) #:transparent)           ; op : integer | label | (lambda-desc . chain) | (image …)
(struct i-mov (dst src osrc) #:transparent)
(struct i-binop (op dst a b src) #:transparent)      ; a/b : slot | integer
;; 按 bnum 属性把 src 规范化到 dst：width<64 时做 shl+shr/sar。
(struct i-norm (dst src type osrc) #:transparent)
(struct i-cmp (cc dst a b src) #:transparent)
(struct i-load (type dst addr off src) #:transparent) ; addr : slot（ptr）; off : integer | slot
(struct i-store (type addr off src osrc) #:transparent)
(struct i-addrof (dst slot src) #:transparent)        ; &slot → ptr
(struct i-addr (dst base off src) #:transparent)      ; ptr + off → ptr（off : integer | slot）
;; Aggregate copy between two memory addresses held in slots.  size is a
;; compile-time byte count; forward byte copy, callers avoid overlapping
;; whole-object assignments.
(struct i-copy-at (dst src size osrc) #:transparent)
;; Aggregate zeroing of a frame slot.
(struct i-zero (dst type osrc) #:transparent)
(struct i-label (id src) #:transparent)
(struct i-jump (id src) #:transparent)
(struct i-brz (a id src) #:transparent)               ; a == 0 → id
(struct i-brnz (a id src) #:transparent)              ; a != 0 → id
(struct i-call (dst sym rands ret-id src) #:transparent) ; dst : slot | #f；ret-id : 返回点 label
(struct i-tailcall (sym rands ret-id src) #:transparent)
(struct i-ret (value src) #:transparent)              ; value : slot | #f
(struct i-global-get (dst label src) #:transparent)
(struct i-global-set (label src osrc) #:transparent)
;; asm region 里的一条 raw/native 指令及其来源。
;; parse 时创建；asm-region/lower 把 raw datum 展开成 native 时，每条 native 继承该
;; raw 指令的 src。
(struct asm-instr (datum src) #:transparent)

(struct i-asm (bind effects instrs src) #:transparent)
;; 全函数寄存器分配插入：把 home 寄存器溢出到帧槽 / 从帧槽恢复。
;; 不改变语言语义，只影响 backend 发射。
(struct i-spill (slot src) #:transparent)
(struct i-reload (slot src) #:transparent)

;; 通用来源访问器：source | #f。
(define (i-src i)
  (cond
    [(i-const? i) (i-const-src i)]
    [(i-mov? i) (i-mov-osrc i)]
    [(i-binop? i) (i-binop-src i)]
    [(i-norm? i) (i-norm-osrc i)]
    [(i-cmp? i) (i-cmp-src i)]
    [(i-load? i) (i-load-src i)]
    [(i-store? i) (i-store-osrc i)]
    [(i-addrof? i) (i-addrof-src i)]
    [(i-addr? i) (i-addr-src i)]
    [(i-copy-at? i) (i-copy-at-osrc i)]
    [(i-zero? i) (i-zero-osrc i)]
    [(i-label? i) (i-label-src i)]
    [(i-jump? i) (i-jump-src i)]
    [(i-brz? i) (i-brz-src i)]
    [(i-brnz? i) (i-brnz-src i)]
    [(i-call? i) (i-call-src i)]
    [(i-tailcall? i) (i-tailcall-src i)]
    [(i-ret? i) (i-ret-src i)]
    [(i-global-get? i) (i-global-get-src i)]
    [(i-global-set? i) (i-global-set-osrc i)]
    [(i-asm? i) (i-asm-src i)]
    [(i-spill? i) (i-spill-src i)]
    [(i-reload? i) (i-reload-src i)]
    [else #f]))
