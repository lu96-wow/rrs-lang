#lang racket/base

(require rackunit
         "../../driver/main.rkt"
         "../../scheme/parse.rkt"
         "../../scheme/static.rkt"
         "../../common/module-symbol.rkt")

(define (compile text)
  (compile-source text 'test))

(define (find-def core sym)
  (for/or ([d (in-list (module-expr-body core))])
    (and (define-values-expr? d)
         (equal? (module-symbol-name (define-values-expr-id d)) sym)
         d)))

(define (key-of core name)
  (define g (findf (lambda (g) (eq? (global-entry-sym g) name))
                   (module-expr-globals core)))
  (and g (global-entry-key g)))

;; parse: globals, formals, free entries
(define core1
  (compilation-core
   (compile "(module m scheme (define (f x) (lambda (y) (+ x y))) (define z (f 1)))")))
(check-equal? (map global-entry-sym (module-expr-globals core1)) '(f z))

;; Module-level keys are module symbols with the right space/kind/type.
(define f-key (define-values-expr-id (find-def core1 'f)))
(check-true (module-symbol? f-key))
(check-equal? (module-symbol-space f-key) 'value)
(check-equal? (module-symbol-kind f-key) 'procedure)
(check-equal? (module-symbol-name f-key) 'f)
(check-equal? (module-symbol-path f-key) '(m))
(define z-key (define-values-expr-id (find-def core1 'z)))
(check-equal? (module-symbol-kind z-key) 'variable)

(define f-def (find-def core1 'f))
(check-true (define-values-expr? f-def))
(define f-clo (define-values-expr-rhs f-def))
(check-true (closure-expr? f-clo))
(define f-code (closure-expr-code f-clo))
(define x-key (car (code-expr-formals f-code)))
(define inner-clo (car (code-expr-body f-code)))
(check-true (closure-expr? inner-clo))
(define inner-code (closure-expr-code inner-clo))
(check-true (for/or ([fe (in-list (code-expr-free inner-code))])
              (equal? (free-entry-key fe) x-key)))
(check-true (for/or ([fe (in-list (closure-expr-free-refs inner-clo))])
              (equal? (free-entry-key fe) x-key)))


;; a child lambda's formal is not a free variable of its parent
(define core-nested
  (compilation-core
   (compile "(module m scheme (define (f x) (lambda (y) y)))")))
(define fn (find-def core-nested 'f))
(define fn-code (closure-expr-code (define-values-expr-rhs fn)))
(check-equal? (code-expr-free fn-code) '())
(define inner-n (car (code-expr-body fn-code)))
(check-equal? (code-expr-free (closure-expr-code inner-n)) '())

;; captured + mutated => free-entry mode box
(define core2
  (compilation-core
   (compile "(module m scheme (define (f x) (set! x 1) (lambda () x)))")))
(define f2 (find-def core2 'f))
(define f2-code (closure-expr-code (define-values-expr-rhs f2)))
(define x2-key (car (code-expr-formals f2-code)))
(define inner2 (findf closure-expr? (code-expr-body f2-code)))
(define fe2 (findf (lambda (fe) (equal? (free-entry-key fe) x2-key))
                   (closure-expr-free-refs inner2)))
(check-true (and fe2 (eq? (free-entry-mode fe2) 'box)))
(check-not-false (member x2-key (collect-boxed-keys core2)))

;; static: pure global definitions and references are folded
(define core3
  (compilation-core
   (compile
    "(module m scheme
       (define x 1)
       (define y (+ x 2))
       (define z (if (> y 3) (quote yes) (quote no)))
       (define (f a) (+ a x)))")))
(define se3 (make-static-env core3))
(check-equal? (static-value (hash-ref (static-env-bindings se3) (key-of core3 'x)))
              1)
(check-equal? (static-value (hash-ref (static-env-bindings se3) (key-of core3 'y)))
              3)
(check-equal? (static-value (hash-ref (static-env-bindings se3) (key-of core3 'z)))
              'no)
(define core3* (static-expand core3 se3))
(check-true (quote-expr? (define-values-expr-rhs (find-def core3* 'y))))
(define f3-code (closure-expr-code (define-values-expr-rhs (find-def core3* 'f))))
(define f3-body (car (code-expr-body f3-code)))
(check-true (prim-app-expr? f3-body))
(check-equal? (prim-app-expr-rands f3-body)
              (list (var-ref-expr (car (code-expr-formals f3-code)))
                    (quote-expr 1)))

;; a mutated global is not static
(define core4
  (compilation-core
   (compile "(module m scheme (define x 1) (set! x 2) (define y x))")))
(define se4 (make-static-env core4))
(check-eq? (hash-ref (static-env-bindings se4) (key-of core4 'x)) 'unknown)
(check-eq? (hash-ref (static-env-bindings se4) (key-of core4 'y)) 'unknown)

;; pure primitive errors are kept for run time, not raised at compile time
(define core5
  (compilation-core
   (compile "(module m scheme (define x (quotient 1 0)))")))
(define se5 (make-static-env core5))
(check-eq? (hash-ref (static-env-bindings se5) (key-of core5 'x)) 'unknown)

;; static folding can select an if branch
(define core6
  (compilation-core
   (compile "(module m scheme (define x (if #t (quote a) (quote b))))")))
(define se6 (make-static-env core6))
(check-equal? (static-value (hash-ref (static-env-bindings se6) (key-of core6 'x))) 'a)
