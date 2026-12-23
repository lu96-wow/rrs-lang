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
 terminator-successors)

(require racket/list
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt")

(struct lir-program (entry functions globals) #:transparent)

;; nparams counts source params only; hidden sret is additional physical param
;; when sret-param? is true.
(struct lir-function
  (name nparams ret-type nvregs slots sret-param? blocks)
  #:transparent)

(struct lir-block (label instrs term) #:transparent)

;; kind = param | local | aggregate | sret | spill | temp
(struct lir-slot (id kind type size align name) #:transparent)

;; init-kind = static-bytes | loader-zero | runtime-init | undefined
;; init = zero | imm | bytes | runtime (lower-level classification for emit)
(struct lir-global
  (label type size align section init-kind init)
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

(define (terminator-successors t)
  (cond
    [(term-jump? t) (list (term-jump-target t))]
    [(term-branch? t) (list (term-branch-true-label t)
                            (term-branch-false-label t))]
    [(or (term-ret? t) (term-unreachable? t)
         (term-tailcall? t) (term-tailcall-ptr? t))
     '()]
    [else '()]))
