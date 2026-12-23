#lang racket/base

;; rt Core/LIR data model (pre-RA).
;;
;; One LIR chain: typed AST -> LIR -> optimized LIR -> located LIR -> asm.
;; Instructions use explicit vreg/slot/imm/global/label operands; aggregates
;; live in slots and are copied with copy-bytes/zero-bytes.  Every block has
;; exactly one terminator (including `unreachable` for never paths).

(provide
 (struct-out lir-program)
 (struct-out lir-function)
 (struct-out lir-block)
 (struct-out lir-slot)
 (struct-out lir-global)
 (struct-out lir-vreg)
 (struct-out lir-imm)
 (struct-out lir-preg)
 (struct-out lir-slot-op)
 (struct-out lir-global-op)
 (struct-out lir-label-op)
 (struct-out lir-code-ref)
 (struct-out lir-param)
 (struct-out lir-const)
 (struct-out lir-mov)
 (struct-out lir-unop)
 (struct-out lir-binop)
 (struct-out lir-cast)
 (struct-out lir-load)
 (struct-out lir-store)
 (struct-out lir-global-load)
 (struct-out lir-global-store)
 (struct-out lir-addr-of)
 (struct-out lir-copy-bytes)
 (struct-out lir-zero-bytes)
 (struct-out lir-call)
 (struct-out lir-call-ptr)
 (struct-out lir-asm)
 (struct-out lir-call-arg-raw)
 (struct-out lir-call-arg-aggregate)
 (struct-out lir-asm-in)
 (struct-out lir-asm-out)
 (struct-out lir-asm-inout)
 (struct-out lir-asm-temp)
 (struct-out lir-asm-fixed)
 (struct-out lir-asm-instr)
 (struct-out lir-asm-descriptor)
 (struct-out term-jump)
 (struct-out term-branch)
 (struct-out term-ret)
 (struct-out term-unreachable)
 (struct-out term-tailcall)
 (struct-out term-tailcall-ptr)
 lir-operand?
 lir-terminator?
 lir-instruction?
 lir-instruction-loc
 lir-terminator-loc
 terminator-successors)

(require racket/list
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt")

(struct lir-program (entry functions globals) #:transparent)

;; nparams counts source params only; hidden sret is additional physical param
;; when sret-param? is true.
(struct lir-function
  (name nparams ret-type nvregs slots sret-param? blocks loc)
  #:transparent)

(struct lir-block (label instrs term) #:transparent)

;; kind = param | local | aggregate | sret | spill | temp
(struct lir-slot (id kind type size align name loc) #:transparent)

;; init-kind = static-bytes | loader-zero | runtime-init | undefined
;; init = zero | imm | bytes | runtime (lower-level classification for emit)
(struct lir-global
  (label type size align section init-kind init loc)
  #:transparent)

;; ---------------------------------------------------------------------------
;; operands

(struct lir-vreg (id) #:transparent)
(struct lir-imm (value) #:transparent)
(struct lir-preg (name) #:transparent)
(struct lir-slot-op (id) #:transparent)
(struct lir-global-op (label) #:transparent)
(struct lir-label-op (label) #:transparent)
;; code-ref names a function link label (matching lir-function-name) so emit
;; can find its frame layout and synthesize the call descriptor in rodata.
(struct lir-code-ref (function-id) #:transparent)

(define (lir-operand? x)
  (or (lir-vreg? x) (lir-imm? x) (lir-preg? x)
      (lir-slot-op? x) (lir-global-op? x) (lir-label-op? x)
      (lir-code-ref? x)))

;; ---------------------------------------------------------------------------
;; instructions

(struct lir-param (dst index loc) #:transparent)
(struct lir-const (dst value loc) #:transparent)
(struct lir-mov (dst src loc) #:transparent)
(struct lir-unop (op type dst src loc) #:transparent)
(struct lir-binop (op type dst a b loc) #:transparent)
(struct lir-cast (op src-type dst-type dst src loc) #:transparent)
(struct lir-load (type dst addr offset loc) #:transparent)
(struct lir-store (type value addr offset loc) #:transparent)
(struct lir-global-load (dst global type loc) #:transparent)
(struct lir-global-store (global value type loc) #:transparent)
(struct lir-addr-of (dst target loc) #:transparent)
(struct lir-copy-bytes (dst-addr src-addr size loc) #:transparent)
(struct lir-zero-bytes (dst-addr size loc) #:transparent)
(struct lir-call (dst callee args sret loc) #:transparent)
(struct lir-call-ptr (dst target sig args sret loc) #:transparent)
(struct lir-asm (desc loc) #:transparent)

(struct lir-call-arg-raw (operand type width align index) #:transparent)
(struct lir-call-arg-aggregate (addr-operand type size align index)
  #:transparent)

(struct lir-asm-in (vreg asm-name type) #:transparent)
(struct lir-asm-out (vreg asm-name type) #:transparent)
(struct lir-asm-inout (vreg asm-name type) #:transparent)
(struct lir-asm-temp (vreg asm-name type) #:transparent)
(struct lir-asm-fixed (vreg preg) #:transparent)
(struct lir-asm-instr (op operands loc) #:transparent)
(struct lir-asm-descriptor (bindings fixed effects instrs) #:transparent)

(define (lir-instruction? x)
  (or (lir-param? x) (lir-const? x) (lir-mov? x)
      (lir-unop? x) (lir-binop? x) (lir-cast? x)
      (lir-load? x) (lir-store? x)
      (lir-global-load? x) (lir-global-store? x)
      (lir-addr-of? x) (lir-copy-bytes? x) (lir-zero-bytes? x)
      (lir-call? x) (lir-call-ptr? x) (lir-asm? x)))

;; ---------------------------------------------------------------------------
;; terminators

(struct term-jump (target loc) #:transparent)
(struct term-branch (op a b true-label false-label loc) #:transparent)
(struct term-ret (value loc) #:transparent)
(struct term-unreachable (loc) #:transparent)
(struct term-tailcall (callee args sret loc) #:transparent)
(struct term-tailcall-ptr (target sig args sret loc) #:transparent)

(define (lir-terminator? x)
  (or (term-jump? x) (term-branch? x) (term-ret? x)
      (term-unreachable? x) (term-tailcall? x) (term-tailcall-ptr? x)))

(define (lir-instruction-loc inst)
  (cond
    [(lir-param? inst) (lir-param-loc inst)]
    [(lir-const? inst) (lir-const-loc inst)]
    [(lir-mov? inst) (lir-mov-loc inst)]
    [(lir-unop? inst) (lir-unop-loc inst)]
    [(lir-binop? inst) (lir-binop-loc inst)]
    [(lir-cast? inst) (lir-cast-loc inst)]
    [(lir-load? inst) (lir-load-loc inst)]
    [(lir-store? inst) (lir-store-loc inst)]
    [(lir-global-load? inst) (lir-global-load-loc inst)]
    [(lir-global-store? inst) (lir-global-store-loc inst)]
    [(lir-addr-of? inst) (lir-addr-of-loc inst)]
    [(lir-copy-bytes? inst) (lir-copy-bytes-loc inst)]
    [(lir-zero-bytes? inst) (lir-zero-bytes-loc inst)]
    [(lir-call? inst) (lir-call-loc inst)]
    [(lir-call-ptr? inst) (lir-call-ptr-loc inst)]
    [(lir-asm? inst) (lir-asm-loc inst)]
    [else #f]))

(define (lir-terminator-loc term)
  (cond
    [(term-jump? term) (term-jump-loc term)]
    [(term-branch? term) (term-branch-loc term)]
    [(term-ret? term) (term-ret-loc term)]
    [(term-unreachable? term) (term-unreachable-loc term)]
    [(term-tailcall? term) (term-tailcall-loc term)]
    [(term-tailcall-ptr? term) (term-tailcall-ptr-loc term)]
    [else #f]))

(define (terminator-successors t)
  (cond
    [(term-jump? t) (list (term-jump-target t))]
    [(term-branch? t) (list (term-branch-true-label t)
                            (term-branch-false-label t))]
    [(or (term-ret? t) (term-unreachable? t)
         (term-tailcall? t) (term-tailcall-ptr? t))
     '()]
    [else '()]))
