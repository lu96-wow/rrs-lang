#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../types/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../common/api.rkt")





(define src
  "(module m rt
     (define-fun add ((s64 a) (s64 b)) s64
       (return (+ a b)))
     (define-var (s64 g) 1)
     (define-fun main () void
       (define-var (s64 x) (add g 2))
       (return))
     (provide add main g))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define bm (verify-module (lower-module checked)))

(check-equal? (length (bir-module-codes bm)) 2)
(check-equal? (length (bir-module-globals bm)) 1)
(check-true (for/or ([c (in-list (bir-module-codes bm))])
              (eq? (key-name (bir-code-sym c)) 'add)))
(check-true (for/or ([c (in-list (bir-module-codes bm))])
              (eq? (key-name (bir-code-sym c)) 'main)))

(printf "rt-lower-test: ok\n")
