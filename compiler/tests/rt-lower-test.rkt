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


;; lambda-ptr calls are compile-time direct calls, not i-call-ptr.
(define lp-src
  "(module m rt
     (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
     (lambda-ptr op add)
     (define-fun use ((s64 a)) s64
       (return (lambda-ptr-call op a 2)))
     (provide use))")
(define lp-pa (analyze-program (expand-rt-program (read-syntax-string lp-src))))
(define lp-checked (hash-ref (program-analysis-checked lp-pa) 'm))
(define lp-bm (verify-module (lower-module lp-checked)))
(define lp-use
  (for/first ([c (in-list (bir-module-codes lp-bm))]
              #:when (eq? (key-name (bir-code-sym c)) 'use))
    c))
(check-true
 (for/or ([b (in-list (bir-code-blocks lp-use))])
   (i-tailcall? (bir-block-term b))))

(printf "rt-lower-test: ok\n")
