#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../backend/rt/ir.rkt"
         "../../backend/rt/asm-analysis.rkt"
         "../../backend/rt/analyzer.rkt"
         "../../backend/rt/liveness.rkt"
         "../../backend/rt/regalloc.rkt")

(define (expect-asm-error desc rx)
  (check-true
   (regexp-match?
    rx
    (with-handlers ([exn? exn-message])
      (analyze-asm-desc desc)
      ""))))

(define (raw op . operands)
  (asm-raw-instr op (list->vector operands)))

(define (bind-in v name) (asm-in (vreg v) name))
(define (bind-out v name) (asm-out (vreg v) name))
(define (bind-inout v name) (asm-inout (vreg v) name))
(define (bind-temp v name) (asm-temp (vreg v) name 'b64))
(define (r name) (asm-reg name))
(define imm asm-imm)

;; positive: uses/defs/all-vregs/clique/fixed/effects
(define good
  (asm-desc
   (vector (bind-in 0 'a)
           (bind-out 1 'o)
           (bind-temp 2 't))
   (vector (asm-fixed 't 'x31))
   '()
   (vector
    (raw 'addi (r 't) (r 'a) (imm 1))
    (raw 'addi (r 'o) (r 't) (imm 1)))))
(define facts (analyze-asm-desc good))
(check-equal? (asm-facts-uses facts) '(0))
(check-equal? (asm-facts-defs facts) '(1))
(check-equal? (asm-facts-all-vregs facts) '(0 1 2))
(check-equal? (asm-facts-fixed-map facts) #hash((2 . t6)))
(check-equal? (asm-facts-precolored facts) '(t6))
(check-equal? (asm-facts-clobbers facts) '(t6))
(check-equal? (asm-facts-effects facts) '(asm-barrier))
(define good-info (analyze-instr (lir-asm good)))
(check-true (inst-info-clique? good-info))
(check-equal? (inst-info-fixed-map good-info) #hash((2 . t6)))

;; inout read-before-write is both external use and def
(define inout-desc
  (asm-desc
   (vector (bind-inout 0 'x))
   '() '()
   (vector (raw 'addi (r 'x) (r 'x) (imm 1)))))
(define inout-facts (analyze-asm-desc inout-desc))
(check-equal? (asm-facts-uses inout-facts) '(0))
(check-equal? (asm-facts-defs inout-facts) '(0))

;; effect validation
(define mem-desc
  (asm-desc
   (vector (bind-in 0 'p))
   '() '(memory-write)
   (vector (raw 'sd (imm 0) (r 'p) (r 'p)))))
(check-equal? (asm-facts-effects (analyze-asm-desc mem-desc))
              '(asm-barrier memory-write))
(expect-asm-error
 (asm-desc
  (vector (bind-in 0 'p))
  '() '()
  (vector (raw 'sd (imm 0) (r 'p) (r 'p))))
 #rx"do not declare required effect memory-write")
(expect-asm-error
 (asm-desc (vector (bind-in 0 'p)) '() '(bogus)
           (vector (raw 'addi (r 'p) (r 'p) (imm 1))))
 #rx"unknown asm effect")

;; direction errors
(expect-asm-error
 (asm-desc
  (vector (bind-in 0 'a))
  '() '()
  (vector (raw 'addi (r 'a) (r 'a) (imm 1))))
 #rx"in binding a is written")
(expect-asm-error
 (asm-desc
  (vector (bind-out 0 'o))
  '() '()
  (vector (raw 'addi (r 'o) (r 'o) (imm 1))))
 #rx"out binding o is read before written")
(expect-asm-error
 (asm-desc
  (vector (bind-out 0 'o))
  '() '()
  (vector (raw 'nop)))
 #rx"out binding o is never written")
(expect-asm-error
 (asm-desc
  (vector (bind-temp 0 't))
  '() '()
  (vector (raw 'addi (r 'x) (r 't) (imm 1))))
 #rx"unknown asm operand name")
(expect-asm-error
 (asm-desc
  (vector (bind-temp 0 't))
  '() '()
  (vector (raw 'addi (r 't) (r 't) (imm 1))))
 #rx"temp t is read before written")
(expect-asm-error
 (asm-desc
  (vector (bind-inout 0 'x))
  '() '()
  (vector (raw 'nop)))
 #rx"inout binding x is never written")

;; forbidden raw instructions / physical register operands / fixed rules
(expect-asm-error
 (asm-desc (vector) '() '() (vector (raw 'jal (imm 0))))
 #rx"forbidden asm instruction")
(expect-asm-error
 (asm-desc (vector) '() '() (vector (raw 'la)))
 #rx"forbidden asm instruction")
(expect-asm-error
 (asm-desc
  (vector (bind-in 0 'a))
  '() '()
  (vector (raw 'addi (asm-preg 'x5) (r 'a) (imm 1))))
 #rx"physical register .* only allowed")
(expect-asm-error
 (asm-desc
  (vector (bind-in 0 'a))
  (vector (asm-fixed 'a 'x31))
  '() (vector (raw 'nop)))
 #rx"fixed-reg a must refer to an asm temp")
(expect-asm-error
 (asm-desc
  (vector (bind-temp 0 't) (bind-temp 1 'u))
  (vector (asm-fixed 't 'x31) (asm-fixed 'u 'x31))
  '() (vector (raw 'nop)))
 #rx"duplicate fixed physical register")
(expect-asm-error
 (asm-desc
  (vector (bind-temp 0 't))
  (vector (asm-fixed 't 'x0))
  '() (vector (raw 'nop)))
 #rx"x0/zero cannot be pinned")

;; fixed-role registers cannot be pinned; duplicate vreg bindings are rejected
(expect-asm-error
 (asm-desc
  (vector (bind-temp 0 't))
  (vector (asm-fixed 't 's11))
  '() (vector (raw 'nop)))
 #rx"reserved for ABI role")
(expect-asm-error
 (asm-desc
  (vector (bind-in 0 'a) (bind-in 0 'b))
  '() '() (vector (raw 'nop)))
 #rx"multiple asm bindings")
(expect-asm-error
 (asm-desc
  (vector (bind-inout 0 'x))
  '() '()
  (vector (raw 'csrr (r 'x) (imm 0))))
 #rx"inout binding x is never read")
;; fixed temp may read physical entry state without being written first
(define fixed-read-desc
  (asm-desc
   (vector (bind-out 0 'o) (bind-temp 1 't))
   (vector (asm-fixed 't 'x31))
   '()
   (vector (raw 'addi (r 'o) (r 't) (imm 1)))))
(define fixed-read-facts (analyze-asm-desc fixed-read-desc))
(check-equal? (asm-facts-uses fixed-read-facts) '())
(check-equal? (asm-facts-defs fixed-read-facts) '(0))
(check-equal? (asm-facts-fixed-map fixed-read-facts) #hash((1 . t6)))

;; fixed temp is precolored/unspillable and participates in the asm clique
(define asm-fn
  (lir-function
   'asmf 1 's64 3
   (vector
    (lir-block
     'entry
     (vector
      (lir-param (vreg 0) 0)
      (lir-asm good))
     (lir-ret (vreg 1))))))
(define asm-liveness (analyze-liveness asm-fn))
(define asm-alloc (allocate-registers asm-fn asm-liveness))
(check-equal? (allocation-color asm-alloc 2) 't6)
(check-not-equal? (allocation-color asm-alloc 0) 't6)
(check-not-equal? (allocation-color asm-alloc 1) 't6)
(define graph (allocation-interference asm-alloc))
(check-true (bitset-member? (vector-ref graph 0) 1))
(check-true (bitset-member? (vector-ref graph 0) 2))
(check-true (bitset-member? (vector-ref graph 1) 2))

(printf "tests/backend/asm-analysis: ok\n")
