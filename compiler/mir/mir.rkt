#lang racket/base

;; MIR：BIR 之后、native 之前的机器中间表示。
;;
;; 设计见 design/todo/T6-mir.md。
;;
;; 这一层不认识语言 AST，只认识：
;;   - 虚拟寄存器 / 物理寄存器 / 帧槽 / 立即数 / label / symbol / type；
;;   - 已按机器形状展开的指令；
;;   - 指令选择、barrier save/restore、spill 改写、最终位置。
;;
;; MIR 是 select、liveness、RA/spill、finalize、emit 共同消费的唯一低层 IR；
;; 不使用 slot-allocation / instr-homes 旁路表。

(provide (struct-out mir-module)
         (struct-out mir-code)
         (struct-out mir-block)
         (struct-out mir-param)
         (struct-out mir-vreg)
         (struct-out mir-location)
         (struct-out mir-instr)

         ;; operands
         (struct-out m-vreg)
         (struct-out m-preg)
         (struct-out m-frame)
         (struct-out m-fresh)
         (struct-out m-imm)
         (struct-out m-label)
         (struct-out m-sym)
         (struct-out m-type)

         mir-vreg?
         mir-vreg-free?
         mir-vreg-precolored?
         mir-vreg-has-backup?

         mir-operand?
         mir-value-operand?
         mir-dst-operand?
         mir-operand-vregs
         mir-instr-vregs

         mir-code-param-slots
         mir-module-code-map
         mir-block-term?)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt")

;; path    : symbol | (listof symbol)
;; globals : (listof bir-global)
;; codes   : (listof mir-code)
(struct mir-module (path globals codes) #:transparent)

;; params : (listof mir-param)
;; layout : frame-layout；select 阶段等于 BIR layout，finalize 后可能含
;;          fresh spill 槽。
(struct mir-code
  (label        ; label chain
   sym          ; code symbol
   params       ; (listof mir-param)
   ret          ; type | #f
   layout       ; frame-layout
   entry        ; entry block label
   blocks       ; (listof mir-block)
   src)         ; source | #f
  #:transparent)

;; term : mir-instr | #f
(struct mir-block (label instrs term src) #:transparent)

(struct mir-param (slot name type) #:transparent)

;; kind       : 'value | 'asm | 'fixed | 'temp
;; class      : 'gpr（保留 'fpr / 'vr）
;; type       : type | #f；spill/save 的宽度与符号性
;; backup     : m-frame | m-fresh | #f
;; fixed      : preg | #f
;; spillable? : boolean
(struct mir-vreg
  (id kind class type backup fixed spillable? key)
  #:transparent)

;; kind  : 'reg | 'frame
;; value : preg | slot
(struct mir-location (kind value) #:transparent)

;; ---------------------------------------------------------------------------
;; operands

(struct m-vreg  (v) #:transparent)
(struct m-preg  (p) #:transparent)
(struct m-frame (slot) #:transparent)
;; 尚未分配实际帧偏移的 fresh spill 槽。finalize 前可以出现在
;; save/restore 或 spilled vreg 的 backup 中。
(struct m-fresh (id) #:transparent)
(struct m-imm   (n) #:transparent)
(struct m-label (id) #:transparent)
(struct m-sym   (s) #:transparent)
(struct m-type  (t) #:transparent)

;; op   : symbol
;; args : 由 op 决定
;; src  : source | #f
;; origin : BIR instruction / asm-instr / #f
(struct mir-instr (op args src origin) #:transparent)

(define (mir-operand? x)
  (or (m-vreg? x)
      (m-preg? x)
      (m-frame? x)
      (m-fresh? x)
      (m-imm? x)
      (m-label? x)
      (m-sym? x)
      (m-type? x)))

;; 可以作为“值”读写的操作数；m-type/m-label/m-sym 只用于特定 op。
(define (mir-value-operand? x)
  (or (m-vreg? x) (m-preg? x) (m-frame? x) (m-imm? x)))

(define (mir-dst-operand? x)
  (or (m-vreg? x) (m-preg? x) (m-frame? x)))

;; vreg 是否还没有得到最终位置。
(define (mir-vreg-free? v)
  (and (mir-vreg? v)
       (not (mir-vreg-fixed v))
       (not (eq? (mir-vreg-kind v) 'fixed))))

(define (mir-vreg-precolored? v)
  (and (mir-vreg? v)
       (or (mir-vreg-fixed v)
           (eq? (mir-vreg-kind v) 'fixed))))

(define (mir-vreg-has-backup? v)
  (and (mir-vreg? v)
       (or (m-frame? (mir-vreg-backup v))
           (m-fresh? (mir-vreg-backup v)))))

;; 递归收集操作数中出现的 vreg。
(define (mir-operand-vregs x)
  (cond
    [(m-vreg? x) (list (m-vreg-v x))]
    [(pair? x) (append* (map mir-operand-vregs x))]
    [(vector? x) (append* (for/list ([y (in-vector x)]) (mir-operand-vregs y)))]
    [(hash? x) (append* (for/list ([y (in-hash-values x)]) (mir-operand-vregs y)))]
    [else '()]))

(define (mir-instr-vregs i)
  (remove-duplicates (append* (map mir-operand-vregs (mir-instr-args i)))))

(define (mir-code-param-slots c)
  (for/list ([p (in-list (mir-code-params c))]) (mir-param-slot p)))

(define (mir-module-code-map m)
  (for/hash ([c (in-list (mir-module-codes m))])
    (values (mir-code-sym c) c)))

;; 只接受 block term 的 op。
(define (mir-block-term? t)
  (and (mir-instr? t)
       (memq (mir-instr-op t) '(jump brz brnz ret tailcall tailjump))))
