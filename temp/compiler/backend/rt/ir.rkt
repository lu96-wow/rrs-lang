#lang racket/base

;; rt backend LIR: one low-level IR shared from lowering through liveness,
;; register allocation, assignment, and emission.
;;
;; Pre-assignment operands are vreg/imm; post-assignment operands are
;; preg/slot/imm.  The same instruction structs are used on both sides of
;; assignment so there is no MIR -> Core IR -> final IR layering.

(provide
 ;; operands
 (struct-out vreg)
 (struct-out imm)
 (struct-out preg)
 (struct-out slot)
 (struct-out global)
 (struct-out label)
 operand?
 operand-vreg?
 operand-vreg-id
 operand-value-operand?
 vreg-operand
 imm-operand
 preg-operand
 slot-operand
 global-operand
 label-operand

 ;; instructions
 (struct-out lir-param)
 (struct-out lir-const)
 (struct-out lir-mov)
 (struct-out lir-unop)
 (struct-out lir-binop)
 (struct-out lir-load)
 (struct-out lir-store)
 (struct-out lir-addr-of)
 (struct-out lir-global-load)
 (struct-out lir-global-store)
 (struct-out lir-call)
 (struct-out lir-asm)

 ;; terminators
 (struct-out lir-jump)
 (struct-out lir-branch)
 (struct-out lir-ret)
 (struct-out lir-tailcall)

 ;; program / function / block / global
 (struct-out lir-program)
 (struct-out lir-function)
 (struct-out lir-block)
 (struct-out lir-global)

 lir-instruction?
 lir-terminator?
 lir-term-succ-labels
 lir-program-function

 ;; inline asm descriptors (analysis lives in asm-analysis.rkt)
 (struct-out asm-in)
 (struct-out asm-out)
 (struct-out asm-inout)
 (struct-out asm-temp)
 (struct-out asm-fixed)
 (struct-out asm-reg)
 (struct-out asm-preg)
 (struct-out asm-imm)
 (struct-out asm-raw-instr)
 (struct-out asm-desc)
 asm-binding?
 asm-binding-vreg
 asm-binding-name
 asm-operand?)

(require racket/vector)

;; ---------------------------------------------------------------------------
;; operands

;; vreg id is a dense exact nonnegative integer within a function.
(struct vreg (id) #:transparent)
;; immediate machine integer (already normalized/range-checked by frontend).
(struct imm (value) #:transparent)
;; physical register ABI name symbol (e.g. 'a1, 't0, 's0).
(struct preg (name) #:transparent)
;; frame slot index (slot 0..nparams-1 are ABI parameter slots).
(struct slot (index) #:transparent)
;; global symbol reference (not used as a value operand in the initial slice).
(struct global (name) #:transparent)
;; block label operand (reserved for address/data references).
(struct label (name) #:transparent)

(define (operand? x)
  (or (vreg? x) (imm? x) (preg? x) (slot? x) (global? x) (label? x)))

(define (operand-vreg? x) (vreg? x))

(define (operand-vreg-id x)
  (and (vreg? x) (vreg-id x)))

(define (operand-value-operand? x)
  (or (vreg? x) (imm? x) (preg? x) (slot? x)))

(define (vreg-operand id) (vreg id))
(define (imm-operand value) (imm value))
(define (preg-operand name) (preg name))
(define (slot-operand index) (slot index))
(define (global-operand name) (global name))
(define (label-operand name) (label name))

;; ---------------------------------------------------------------------------
;; instructions

;; Define an entry parameter vreg from the ABI parameter slot at `index`.
(struct lir-param (dst index) #:transparent)
(struct lir-const (dst value) #:transparent)
(struct lir-mov (dst src) #:transparent)
(struct lir-unop (op type dst src) #:transparent)
(struct lir-binop (op type dst a b) #:transparent)
(struct lir-load (type dst addr offset) #:transparent)
(struct lir-store (type value addr offset) #:transparent)
(struct lir-addr-of (dst target) #:transparent)
(struct lir-global-load (dst name) #:transparent)
(struct lir-global-store (name src) #:transparent)
;; dst is an operand or #f.  callee is a function name symbol.  args are
;; operands (normally vregs after lowering; preg/slot/imm after assignment).
(struct lir-call (dst callee args) #:transparent)
(struct lir-asm (desc) #:transparent)

;; ---------------------------------------------------------------------------
;; terminators

;; target is a block label symbol.
(struct lir-jump (target) #:transparent)
;; If (op a b) is true jump to true-label, otherwise false-label.
;; op is one of beq/bne/blt/bge/bltu/bgeu.
(struct lir-branch (op a b true-label false-label) #:transparent)
;; value is an operand or #f (return zero).
(struct lir-ret (value) #:transparent)
(struct lir-tailcall (callee args) #:transparent)

(define (lir-instruction? x)
  (or (lir-param? x)
      (lir-const? x)
      (lir-mov? x)
      (lir-unop? x)
      (lir-binop? x)
      (lir-load? x)
      (lir-store? x)
      (lir-addr-of? x)
      (lir-global-load? x)
      (lir-global-store? x)
      (lir-call? x)
      (lir-asm? x)))

(define (lir-terminator? x)
  (or (lir-jump? x)
      (lir-branch? x)
      (lir-ret? x)
      (lir-tailcall? x)))

(define (lir-term-succ-labels term)
  (cond
    [(lir-jump? term) (list (lir-jump-target term))]
    [(lir-branch? term)
     (define t (lir-branch-true-label term))
     (define f (lir-branch-false-label term))
     (if (eq? t f) (list t) (list t f))]
    [(lir-ret? term) '()]
    [(lir-tailcall? term) '()]
    [else (error 'lir-term-succ-labels "not a LIR terminator: ~s" term)]))

;; ---------------------------------------------------------------------------
;; program / function / block / global

(struct lir-program (entry functions globals) #:transparent)
;; nvregs is the dense vreg universe 0..nvregs-1.  blocks is a vector of
;; lir-block; every block ends in exactly one terminator.
(struct lir-function (name nparams ret nvregs blocks) #:transparent)
(struct lir-block (label instrs term) #:transparent)
;; literal is #f for runtime-initialized globals, otherwise an exact integer
;; static initializer (0 goes to bss).
(struct lir-global (name type literal) #:transparent)

(define (lir-program-function program name)
  (for/first ([f (in-vector (lir-program-functions program))]
              #:when (eq? (lir-function-name f) name))
    f))

;; ---------------------------------------------------------------------------
;; inline asm descriptors
;;
;; The backend keeps inline asm as a first-class LIR instruction.  Raw
;; instructions are represented structurally; asm-analysis.rkt computes
;; reads/writes/effects and validates bind direction/cliques/fixed registers.

(struct asm-in (vreg name) #:transparent)
(struct asm-out (vreg name) #:transparent)
(struct asm-inout (vreg name) #:transparent)
(struct asm-temp (vreg name type) #:transparent)
(struct asm-fixed (name preg) #:transparent)

(struct asm-reg (name) #:transparent)
(struct asm-preg (preg) #:transparent)
(struct asm-imm (value) #:transparent)
(struct asm-raw-instr (op operands) #:transparent)
(struct asm-desc (binds fixed-regs effects raw-instrs) #:transparent)

(define (asm-binding? x)
  (or (asm-in? x) (asm-out? x) (asm-inout? x) (asm-temp? x)))

(define (asm-binding-vreg b)
  (cond
    [(asm-in? b) (asm-in-vreg b)]
    [(asm-out? b) (asm-out-vreg b)]
    [(asm-inout? b) (asm-inout-vreg b)]
    [(asm-temp? b) (asm-temp-vreg b)]
    [else (error 'asm-binding-vreg "not an asm binding: ~s" b)]))

(define (asm-binding-name b)
  (cond
    [(asm-in? b) (asm-in-name b)]
    [(asm-out? b) (asm-out-name b)]
    [(asm-inout? b) (asm-inout-name b)]
    [(asm-temp? b) (asm-temp-name b)]
    [else (error 'asm-binding-name "not an asm binding: ~s" b)]))

(define (asm-operand? x)
  (or (asm-reg? x) (asm-preg? x) (asm-imm? x)))
