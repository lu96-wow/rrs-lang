#lang racket/base

(require rackunit
         racket/list
         "../syntax/api.rkt"
         "../driver/expand-program.rkt"
         "../driver/analyze-program.rkt"
         "../lang/rt/declare.rkt"
         "../lang/rt/parse.rkt"
         "../lang/rt/typecheck.rkt"
         "../lang/rt/model.rkt"
         "../modules/api.rkt")

(define (compile-rt src)
  (define pa (analyze-program (expand-program (read-syntax-string src))))
  (define path (car (program-analysis-runtime-order pa)))
  (define decls (hash-ref (program-analysis-declarations pa) path))
  (define body (hash-ref (program-analysis-bodies pa) path))
  (define iface (hash-ref (program-analysis-interfaces pa) path))
  (define m (parse-rt-module path decls body
                             #:exports (module-interface-value-exports iface)))
  (typecheck-module m))

(define m1
  (compile-rt "(module m rt
                 (define-fun add ((s64 a) (s64 b)) s64
                   (return (+ a b)))
                 (define-var (s64 g) 1)
                 (define (s64 h) 2)
                 (provide add g h))"))

(define add
  (findf (lambda (d) (and (define-fun-expr? d)
                          (eq? (key-name (define-fun-expr-key d)) 'add)))
         (rt-module-defs m1)))
(define ret (car (begin-expr-exprs (define-fun-expr-body add))))
(check-true (return-expr? ret))
(check-true (type-equal? (return-expr-type ret) (int-type-by-name 's64)))

;; Type mismatch is rejected.
(check-exn exn:fail?
           (lambda ()
             (compile-rt "(module m rt
                            (define-fun bad ((s64 a)) s64 (return true))
                            (provide bad))")))

;; if branches must join.
(check-exn exn:fail?
           (lambda ()
             (compile-rt "(module m rt
                            (define-fun bad ((bool c)) s64
                              (return (if c 1 false)))
                            (provide bad))")))

(printf "rt-typecheck-test: ok\n")
