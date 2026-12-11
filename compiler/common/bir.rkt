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
 (struct-out i-label) (struct-out i-jump) (struct-out i-brz) (struct-out i-brnz)
 (struct-out i-call) (struct-out i-call-ptr) (struct-out i-tailcall) (struct-out i-tailcall-ptr) (struct-out i-ret)
 (struct-out i-alloc) (struct-out i-global-get) (struct-out i-global-set)
 (struct-out i-trap) (struct-out i-asm)
 (struct-out i-spill) (struct-out i-reload)
 bir-code? i-label? i-jump? i-brz? i-brnz? i-ret? i-call? i-call-ptr? i-tailcall? i-tailcall-ptr?
 i-trap? i-const? i-mov? i-binop? i-norm? i-cmp? i-load? i-store? i-addrof? i-addr?
 i-alloc? i-global-get? i-global-set? i-asm? i-spill? i-reload? i-label-id)



;; 模块级全局：label = 链接符号链；init = 整数/布尔/#f（#f = 零初始化）
(struct bir-global (label type init) #:transparent)

;; params = (list slot)，与 formals 一一对应（顺序即 C8 的参数槽）
;; ret    = 函数返回类型（type struct）；void/never 不占值槽
;; blocks = (listof bir-block)，entry 是入口 block label。
;; term 为 i-jump / i-brz / i-brnz / i-ret / i-tailcall / i-trap，或 #f（fallthrough）。
;; regs = hash slot -> preg，或 #f：槽的寄存器 home（BIR 级槽分配）。
(struct bir-code (label sym params ret layout entry blocks regs) #:transparent)
(struct bir-block (label instrs term) #:transparent)

;; 兼容层：backend/测试仍可把 blocks 展平成带 label 的指令列。
;; 条件分支用 i-brz/i-brnz；fallthrough 由 block 顺序决定。
(define (bir-code-instrs c)
  (append*
   (for/list ([b (in-list (bir-code-blocks c))])
     (append (list (i-label (bir-block-label b)))
             (bir-block-instrs b)
             (if (bir-block-term b) (list (bir-block-term b)) '())))))

(struct bir-module (path globals codes) #:transparent)

;; 指令
(struct i-const (dst op) #:transparent)              ; op : integer | label | (lambda-desc . chain) | (image …)
(struct i-mov (dst src) #:transparent)
(struct i-binop (op dst a b) #:transparent)          ; a/b : slot | integer
;; 按 bnum 属性把 src 规范化到 dst：width<64 时做 shl+shr/sar。
(struct i-norm (dst src type) #:transparent)
(struct i-cmp (cc dst a b) #:transparent)
(struct i-load (type dst addr off) #:transparent)    ; addr : slot（ptr）; off : integer | slot
(struct i-store (type addr off src) #:transparent)
(struct i-addrof (dst slot) #:transparent)           ; &slot → ptr
(struct i-addr (dst base off) #:transparent)         ; ptr + off → ptr（off : integer | slot）
(struct i-label (id) #:transparent)
(struct i-jump (id) #:transparent)
(struct i-brz (a id) #:transparent)                  ; a == 0 → id
(struct i-brnz (a id) #:transparent)                 ; a != 0 → id
(struct i-call (dst sym rands ret-id) #:transparent) ; dst : slot | #f；ret-id : 返回点 label
(struct i-call-ptr (dst target rands ret-id) #:transparent) ; target : lambda-ptr slot
(struct i-tailcall (sym rands) #:transparent)
(struct i-tailcall-ptr (target rands fallback-id ret-id) #:transparent)
(struct i-ret (value) #:transparent)                 ; value : slot | #f
(struct i-alloc (dst size) #:transparent)            ; size : integer | slot
(struct i-global-get (dst label) #:transparent)
(struct i-global-set (label src) #:transparent)
(struct i-trap (code) #:transparent)
(struct i-asm (bind effects instrs) #:transparent)
;; 全函数寄存器分配插入：把 home 寄存器溢出到帧槽 / 从帧槽恢复。
;; 不改变语言语义，只影响 backend 发射。
(struct i-spill (slot) #:transparent)
(struct i-reload (slot) #:transparent)
