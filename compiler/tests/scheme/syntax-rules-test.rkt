#lang racket/base

(require rackunit
         "../../driver/main.rkt"
         "../../syntax/expand.rkt"
         "../../scheme/parse.rkt"
         "../../common/syntax.rkt"
         "../../common/module-symbol.rkt")

(define (compile text) (compile-source text 'test))
(define (core text) (compilation-core (compile text)))

(define (find-def c sym)
  (for/or ([d (in-list (module-expr-body c))])
    (and (define-values-expr? d)
         (equal? (module-symbol-name (define-values-expr-id d)) sym)
         d)))

(define (def-rhs c sym)
  (define d (find-def c sym))
  (and d (define-values-expr-rhs d)))

;; A simple rule selects the template and preserves input syntax.
(define c1
  (core
   "(module m scheme
      (define-syntax my-if
        (syntax-rules ()
          ((_ c t e) (if c t e))))
      (define x (my-if #t 1 2)))"))
(check-true (if-expr? (def-rhs c1 'x)))

;; Ellipsis: (x ...) binds all elements and the template reproduces them.
(define c2
  (core
   "(module m scheme
      (define-syntax my-list
        (syntax-rules ()
          ((_ x ...) (list x ...))))
      (define a (my-list 1 2 3)))"))
(define a2 (def-rhs c2 'a))
(check-true (prim-app-expr? a2))
(check-equal? (prim-app-expr-prim a2) 'cons)
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a2))) 1)
(define a2-tail (cadr (prim-app-expr-rands a2)))
(check-true (prim-app-expr? a2-tail))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a2-tail))) 2)
(define a2-tail2 (cadr (prim-app-expr-rands a2-tail)))
(check-true (prim-app-expr? a2-tail2))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a2-tail2))) 3)
(check-equal? (quote-expr-datum (cadr (prim-app-expr-rands a2-tail2))) '())

;; Zero-length ellipsis.
(define c3
  (core
   "(module m scheme
      (define-syntax my-list
        (syntax-rules ()
          ((_ x ...) (list x ...))))
      (define a (my-list)))"))
(check-true (quote-expr? (def-rhs c3 'a)))
(check-equal? (quote-expr-datum (def-rhs c3 'a)) '())

;; Improper list pattern: b is the rest of the input list, not its last element.
(define c4
  (core
   "(module m scheme
      (define-syntax my-cons
        (syntax-rules ()
          ((_ (a . b)) (cons a (quote b)))))
      (define a (my-cons (1 2))))"))
(define a4 (def-rhs c4 'a))
(check-true (prim-app-expr? a4))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a4))) 1)
(check-equal? (quote-expr-datum (cadr (prim-app-expr-rands a4))) '(2))

;; Literals choose rules by free-identifier=?.
(define c5
  (core
   "(module m scheme
      (define-syntax arrow
        (syntax-rules (=>)
          ((_ a => b) (list a b))
          ((_ a b) (list b a))))
      (define x (arrow 1 => 2))
      (define y (arrow 1 2)))"))
(define x5 (def-rhs c5 'x))
(define y5 (def-rhs c5 'y))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands x5))) 1)
(check-equal? (quote-expr-datum (car (prim-app-expr-rands y5))) 2)

;; Hygiene: the introduced `t` in my-or must not capture the use-site formal t.
(define c6
  (core
   "(module m scheme
      (define-syntax my-or
        (syntax-rules ()
          ((_ a b) (let ((t a)) (if t t b)))))
      (define (f t) (my-or t 2)))"))
(define f6 (def-rhs c6 'f))
(check-true (closure-expr? f6))
(define f6-code (closure-expr-code f6))
(define f6-formal (car (code-expr-formals f6-code)))
(define f6-body (car (code-expr-body f6-code)))
(check-true (app-expr? f6-body))
(define let-clo (app-expr-rator f6-body))
(check-true (closure-expr? let-clo))
(define let-code (closure-expr-code let-clo))
(define let-formal (car (code-expr-formals let-code)))
(check-false (equal? let-formal f6-formal))
(check-equal? (app-expr-rands f6-body) (list (var-ref-expr f6-formal)))
(define let-body (car (code-expr-body let-code)))
(check-true (if-expr? let-body))
(check-equal? (if-expr-test let-body) (var-ref-expr let-formal))
(check-equal? (if-expr-then let-body) (var-ref-expr let-formal))

;; Recursive rules and literal `else`.
(define c7
  (core
   "(module m scheme
      (define-syntax my-cond
        (syntax-rules (else)
          ((_ (else e ...)) (begin e ...))
          ((_ (c e ...) rest ...) (if c (begin e ...) (my-cond rest ...)))))
      (define (f x) (my-cond (x 1) (else 2))))"))
(define f7 (def-rhs c7 'f))
(check-true (closure-expr? f7))
(define f7-body (car (code-expr-body (closure-expr-code f7))))
(check-true (if-expr? f7-body))
(check-equal? (if-expr-test f7-body)
              (var-ref-expr (car (code-expr-formals (closure-expr-code f7)))))

;; Multiple ellipsis groups in one template list.
(define c8
  (core
   "(module m scheme
      (define-syntax my-let
        (syntax-rules ()
          ((_ ((id val) ...) body ...) ((lambda (id ...) body ...) val ...))))
      (define y (my-let ((a 1) (b 2)) (+ a b))))"))
(define y8 (def-rhs c8 'y))
(check-true (app-expr? y8))
(check-true (closure-expr? (app-expr-rator y8)))
(check-equal? (length (code-expr-formals (closure-expr-code (app-expr-rator y8)))) 2)
(check-equal? (app-expr-rands y8)
              (list (quote-expr 1) (quote-expr 2)))

;; Vector patterns.
(define c9
  (core
   "(module m scheme
      (define-syntax my-vec
        (syntax-rules ()
          ((_ #(x ...)) (vector x ...))))
      (define v (my-vec #(1 2 3))))"))
(define v9 (def-rhs c9 'v))
(check-true (prim-app-expr? v9))
(check-equal? (prim-app-expr-prim v9) 'list->vector)

;; No matching rule is a syntax error.
(check-exn syntax-exn?
           (lambda ()
             (compile
              "(module m scheme
                 (define-syntax my-if
                   (syntax-rules ()
                     ((_ c t e) (if c t e))))
                 (define x (my-if 1)))")))

;; Duplicate pattern variables are rejected when the rules are compiled.
(check-exn syntax-exn?
           (lambda ()
             (compile
              "(module m scheme
                 (define-syntax bad
                   (syntax-rules ()
                     ((_ a a) a)))
                 1)")))
