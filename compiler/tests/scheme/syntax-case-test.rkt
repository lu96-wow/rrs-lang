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

;; Basic syntax-case with a syntax template.
(define c1
  (core
   "(module m scheme
      (define-syntax my-if
        (lambda (stx)
          (syntax-case stx ()
            ((_ c t e) (syntax (if c t e))))))
      (define x (my-if #t 1 2)))"))
(check-true (if-expr? (def-rhs c1 'x)))

;; Ellipsis in the pattern and the template.
(define c2
  (core
   "(module m scheme
      (define-syntax my-list
        (lambda (stx)
          (syntax-case stx ()
            ((_ x ...) (syntax (list x ...))))))
      (define a (my-list 1 2 3)))"))
(define a2 (def-rhs c2 'a))
(check-true (prim-app-expr? a2))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a2))) 1)
(define a2-tail (cadr (prim-app-expr-rands a2)))
(check-true (prim-app-expr? a2-tail))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a2-tail))) 2)

;; with-syntax destructures a syntax value produced by a template.
(define c3
  (core
   "(module m scheme
      (define-syntax my-list
        (lambda (stx)
          (syntax-case stx ()
            ((_ x ...)
             (with-syntax (((y ...) (syntax (x ...))))
               (syntax (list y ...)))))))
      (define a (my-list 1 2 3)))"))
(define a3 (def-rhs c3 'a))
(check-true (prim-app-expr? a3))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands a3))) 1)

;; Nested syntax-case: the inner template sees the outer pattern variable.
(define c4
  (core
   "(module m scheme
      (define-syntax nested
        (lambda (stx)
          (syntax-case stx ()
            ((_ a)
             (syntax-case (syntax (a a)) ()
               ((x y) (syntax (list x y))))))))
      (define z (nested 7)))"))
(define z4 (def-rhs c4 'z))
(check-true (prim-app-expr? z4))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands z4))) 7)
(define z4-tail (cadr (prim-app-expr-rands z4)))
(check-true (prim-app-expr? z4-tail))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands z4-tail))) 7)

;; Pattern variables are ordinary phase-1 values, and syntax templates can be
;; inspected at expansion time.
(define c5
  (core
   "(module m scheme
      (define-syntax count-args
        (lambda (stx)
          (syntax-case stx ()
            ((_ x ...)
             (datum->syntax #f (length (syntax->list (syntax (x ...)))))))))
      (define a (count-args p q r)))"))
(check-true (quote-expr? (def-rhs c5 'a)))
(check-equal? (quote-expr-datum (def-rhs c5 'a)) 3)

;; `syntax` outside syntax-case has no pattern variables and introduces names.
(define c6
  (core
   "(module m scheme
      (define-syntax q
        (lambda (stx) (syntax (quote 42))))
      (define w (q)))"))
(check-true (quote-expr? (def-rhs c6 'w)))
(check-equal? (quote-expr-datum (def-rhs c6 'w)) 42)

;; Literals select clauses by free-identifier=?.
(define c7
  (core
   "(module m scheme
      (define-syntax arrow
        (lambda (stx)
          (syntax-case stx (=>)
            ((_ a => b) (syntax (list a b)))
            ((_ a b) (syntax (list b a))))))
      (define x (arrow 1 => 2))
      (define y (arrow 1 2)))"))
(define x7 (def-rhs c7 'x))
(define y7 (def-rhs c7 'y))
(check-equal? (quote-expr-datum (car (prim-app-expr-rands x7))) 1)
(check-equal? (quote-expr-datum (car (prim-app-expr-rands y7))) 2)

;; No matching clause raises a syntax error at expansion time.
(check-exn syntax-exn?
           (lambda ()
             (compile
              "(module m scheme
                 (define-syntax my-if
                   (lambda (stx)
                     (syntax-case stx ()
                       ((_ c t e) (syntax (if c t e))))))
                 (define x (my-if 1)))")))

;; Duplicate pattern variables are rejected while the macro is compiled.
(check-exn exn:fail?
           (lambda ()
             (compile
              "(module m scheme
                 (define-syntax bad
                   (lambda (stx)
                     (syntax-case stx ()
                       ((_ a a) (syntax a)))))
                 1)")))
