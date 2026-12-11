#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt")






(define (read-modules src)
  (read-syntax-string src))

(define (expanded-syntax pe path)
  (map stx->datum
       (module-expansion-syntax-stream
        (hash-ref (program-expansion-expansions pe) path))))

;; Provider macros are installed before the dependent body is expanded.
(define pe1
  (expand-rt-program
   (read-modules "(module lib rt
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (provide (macro inc)))
                  (module app rt
                    (require lib)
                    (define-var (s64 x) (inc 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe1 'app)
              '((define-var (s64 x) (+ 1 1))))
(check-equal? (program-expansion-order pe1) '(lib app))

;; Macro-generated require participates in the graph.
(define pe2
  (expand-rt-program
   (read-modules "(module lib rt
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (provide (macro inc)))
                  (module app rt
                    (define-syntax req (syntax-rules () ((_ p) (require p))))
                    (req lib)
                    (define-var (s64 x) (inc 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe2 'app)
              '((define-var (s64 x) (+ 1 1))))

;; Macro-generated provide contributes to the provider interface.
(define pe3
  (expand-rt-program
   (read-modules "(module lib rt
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (define-syntax prov (syntax-rules () ((_ x) (provide (macro x)))))
                    (prov inc))
                  (module app rt
                    (require lib)
                    (define-var (s64 x) (inc 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe3 'app)
              '((define-var (s64 x) (+ 1 1))))

;; Cross-profile macro-only import is allowed.
(define pe4
  (expand-rt-program
   (read-modules "(module lib scheme
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (provide (macro inc)))
                  (module app rt
                    (require lib)
                    (define-var (s64 x) (inc 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe4 'app)
              '((define-var (s64 x) (+ 1 1))))

;; Macro dependency cycles are reported.
(check-exn exn:fail?
           (lambda ()
             (expand-rt-program
              (read-modules "(module a rt (require b) (provide x))
                             (module b rt (require a) (provide y))"))))

;; A value-only require does not create a macro expansion edge.
(define pe5
  (expand-rt-program
   (read-modules "(module a rt
                    (require (only-in b (value x)))
                    (provide y))
                  (module b rt
                    (require a)
                    (define-syntax m (syntax-rules () ((_ x) x)))
                    (provide (macro m) x)
                    (define-var (s64 x) 1))")))
(check-true (and (member 'a (program-expansion-order pe5)) #t))
(check-true (and (member 'b (program-expansion-order pe5)) #t))


;; all-defined-out exports macros, and only-in/rename-in/prefix-in select them.
(define pe6
  (expand-rt-program
   (read-modules "(module lib rt
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (provide (all-defined-out)))
                  (module app rt
                    (require (prefix-in l: (only-in lib (macro inc))))
                    (define-var (s64 x) (l:inc 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe6 'app)
              '((define-var (s64 x) (+ 1 1))))

(define pe7
  (expand-rt-program
   (read-modules "(module lib rt
                    (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
                    (provide (rename-out [inc plus1])))
                  (module app rt
                    (require lib)
                    (define-var (s64 x) (plus1 1))
                    (provide x))")))
(check-equal? (expanded-syntax pe7 'app)
              '((define-var (s64 x) (+ 1 1))))

(printf "expand-program-test: ok\n")
