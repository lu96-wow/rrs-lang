#lang racket/base

(require rackunit
         racket/list
         "../syntax/api.rkt"
         "../driver/expand-program.rkt"
         "../driver/analyze-program.rkt"
         "../lang/rt/declare.rkt"
         "../lang/rt/parse.rkt"
         "../lang/rt/model.rkt"
         "../modules/api.rkt")

(define src
  "(module m rt
     (define-fun add ((s64 a) (s64 b)) s64
       (return (+ a b)))
     (define-var (s64 g) 1)
     (define (s64 h) 2)
     (define (mul (s64 x) (s64 y)) s64
       (let (((s64 z) (* x y)))
         (return z)))
     (provide add g h mul))")

(define pa (analyze-program (expand-program (read-syntax-string src))))
(define decls (hash-ref (program-analysis-declarations pa) 'm))
(define body (hash-ref (program-analysis-bodies pa) 'm))
(define iface (hash-ref (program-analysis-interfaces pa) 'm))
(define m (parse-rt-module 'm decls body #:exports (module-interface-value-exports iface)))

(check-equal? (length (rt-module-defs m)) 4)
(check-true (ormap define-fun-expr? (rt-module-defs m)))
(check-true (ormap define-var-expr? (rt-module-defs m)))

;; The add function body is (return (+ a b)).
(define add (findf (lambda (d) (and (define-fun-expr? d)
                                    (eq? (key-name (define-fun-expr-key d)) 'add)))
                   (rt-module-defs m)))
(check-true (define-fun-expr? add))
(define add-body (define-fun-expr-body add))
(check-true (begin-expr? add-body))
(define ret (car (begin-expr-exprs add-body)))
(check-true (return-expr? ret))
(check-true (prim-app-expr? (return-expr-value ret)))

(printf "rt-parse-test: ok\n")
