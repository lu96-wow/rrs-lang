#lang racket/base
(require rackunit racket/list "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../core/api.rkt" "../types/api.rkt" "../frontend/api.rkt" "../driver/api.rkt" "../common/api.rkt")






(define (read-modules src) (read-syntax-string src))

(define (analysis src)
  (analyze-program (expand-rt-program (read-modules src))))

(define a1
  (analysis "(module lib rt
               (struct Point ((x s64) (y s64)))
               (define-fun inc ((s64 x)) s64 (return (+ x 1)))
               (provide (type Point) (value inc)))
             (module app rt
               (require lib)
               (define-var ((struct Point) p) 0)
               (define-var (s64 x) (inc 1))
               (provide x))"))

(check-equal? (program-analysis-runtime-order a1) '(lib app))

(define lib (hash-ref (program-analysis-interfaces a1) 'lib))
(define app (hash-ref (program-analysis-interfaces a1) 'app))

(check-true (hash-has-key? (module-interface-type-exports lib) 'Point))
(check-true (hash-has-key? (module-interface-value-exports lib) 'inc))
(check-true (hash-has-key? (module-interface-value-exports app) 'x))

(define app-decls (hash-ref (program-analysis-declarations a1) 'app))
(check-true (hash-has-key? (rt-declarations-globals app-decls) 'p))
(check-true (type-env-has? (rt-declarations-types app-decls) 'Point))

;; all-defined-out exports user types, not builtins.
(define a2
  (analysis "(module lib rt
               (struct S ((x s64)))
               (define-var (s64 g) 1)
               (provide (all-defined-out)))
             (module app rt
               (require lib)
               (define-var ((struct S) s) 0)
               (provide s))"))
(define lib2 (hash-ref (program-analysis-interfaces a2) 'lib))
(check-true (hash-has-key? (module-interface-type-exports lib2) 'S))
(check-false (hash-has-key? (module-interface-type-exports lib2) 's64))
(check-true (hash-has-key? (module-interface-value-exports lib2) 'g))

;; Runtime value/type cycles are reported.
(check-exn exn:fail?
           (lambda ()
             (analysis "(module a rt
                          (require (only-in b (value fb)))
                          (define-fun fa () void (return))
                          (provide fa))
                        (module b rt
                          (require (only-in a (value fa)))
                          (define-fun fb () void (return))
                          (provide fb))")))


;; all-defined-out exports only local declarations, not re-exported imports.
(define a3
  (analysis "(module lib rt
               (struct Point ((x s64)))
               (define-fun inc ((s64 x)) s64 (return (+ x 1)))
               (provide (type Point) (value inc)))
             (module mid rt
               (require lib)
               (define-var (s64 local) 1)
               (provide (all-defined-out)))"))
(define mid3 (hash-ref (program-analysis-interfaces a3) 'mid))
(check-true (hash-has-key? (module-interface-value-exports mid3) 'local))
(check-false (hash-has-key? (module-interface-value-exports mid3) 'inc))
(check-false (hash-has-key? (module-interface-type-exports mid3) 'Point))


;; Protocol target checks: bind-rt-entry must be a local zero-parameter function.
(check-true
 (program-analysis? 
  (analysis "(module m rt
               (bind-rt-entry boot)
               (define-fun boot () void (return))
               (provide boot))")))

(check-exn exn:fail?
           (lambda ()
             (analysis "(module m rt
                          (bind-rt-entry boot)
                          (define-fun boot ((s64 x)) void (return))
                          (provide boot))")))

(check-exn exn:fail?
           (lambda ()
             (analysis "(module a rt
                          (bind-rt-entry boot)
                          (define-fun boot () void (return))
                          (provide boot))
                        (module b rt
                          (bind-rt-entry boot2)
                          (define-fun boot2 () void (return))
                          (provide boot2))")))

;; layout-bind accepts a local value.
(check-true
 (program-analysis?
  (analysis "(module m rt
               (define-var (s64 g) 1)
               (layout-bind g uart)
               (provide g))")))

;; layout-bind rejects an imported target.
(check-exn exn:fail?
           (lambda ()
             (analysis "(module lib rt
                          (define-var (s64 g) 1)
                          (provide g))
                        (module app rt
                          (require lib)
                          (layout-bind g uart)
                          (provide g))")))


;; Flow/core-CFG checks: all paths must return and locals must be initialized.
(check-exn exn:fail?
           (lambda ()
             (analysis "(module m rt
                          (define-fun f () s64
                            (define-var (s64 x) 1))
                          (provide f))")))

(check-exn exn:fail?
           (lambda ()
             (analysis "(module m rt
                          (define-fun f () s64
                            (define-var (s64 x))
                            (return x))
                          (provide f))")))

(printf "analyze-program-test: ok\n")
