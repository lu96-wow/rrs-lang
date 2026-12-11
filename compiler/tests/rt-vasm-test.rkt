#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../layout/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../types/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../asm-region/api.rkt" "../backend/api.rkt")






(define src
  "(module m rt
     (define-fun add ((s64 a) (s64 b)) s64
       (return (+ a b)))
     (define-fun main () void
       (define-var (s64 x) (add 1 2))
       (return))
     (provide add main))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define bm (verify-module (lower-module checked)))
(define allocated (assign-slot-registers bm))
(define native (lower-asm-regions allocated
                               #:effects vasm-instr-effects
                               #:native vasm-instr->native
                               #:physical-register? vasm-physical-register?
                               #:normalize-preg normalize-physical-register))

(check-true (bir-module? native))
(for-each bir-check! (bir-module-codes native))
(check-true (> (hash-count (bir-code-regs (car (bir-module-codes native)))) 0))

(printf "rt-vasm-test: ok\n")
