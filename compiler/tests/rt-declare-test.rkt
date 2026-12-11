#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt")






(define (decl src)
  (define e (expand-module (car (read-syntax-string src))))
  (declare-rt-module (module-expansion-path e)
                     (module-expansion-syntax-stream e)))

(define d1
  (decl "(module m rt
           (struct Point ((x s64) (y s64)))
           (layout-struct Pair (size 16) (align 8) ((a s64 0) (b s64 8)))
           (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
           (define-var (s64 g) 3)
           (define (s64 h) 4)
           (define (mul (s64 a) (s64 b)) s64 (return (* a b)))
           (define k (lambda ((s64 x)) s64 (return x))))"))

(check-true (type-env-has? (rt-declarations-types d1) 'Point))
(check-true (type-env-has? (rt-declarations-types d1) 'Pair))
(check-true (hash-has-key? (rt-declarations-funs d1) 'add))
(check-true (hash-has-key? (rt-declarations-funs d1) 'mul))
(check-true (hash-has-key? (rt-declarations-funs d1) 'k))
(check-true (hash-has-key? (rt-declarations-globals d1) 'g))
(check-true (hash-has-key? (rt-declarations-globals d1) 'h))
(check-equal? (length (rt-declarations-decls d1)) 5)
(check-equal? (type-size (type-env-lookup (rt-declarations-types d1) 'Point)) 16)
(check-equal? (type-size (type-env-lookup (rt-declarations-types d1) 'Pair)) 16)
(check-equal? (label-chain-labels (type-labels (type-env-lookup (rt-declarations-types d1) 'Point)))
              '(m Point))

;; Duplicate value name is rejected.
(check-exn exn:fail?
           (lambda ()
             (decl "(module m rt
                       (define-var (s64 x) 1)
                       (define-fun x () s64 (return 1)))")))

;; Surface define with an unknown type is rejected.
(check-exn exn:fail?
           (lambda ()
             (decl "(module m rt (define (Nope x) 1))")))

(printf "rt-declare-test: ok\n")
