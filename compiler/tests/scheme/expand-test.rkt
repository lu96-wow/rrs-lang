#lang racket/base

(require rackunit
         "../../driver/main.rkt"
         "../../syntax/expand.rkt"
         "../../scheme/parse.rkt"
         "../../common/syntax.rkt"
         "../../common/module-symbol.rkt")

(define (compile text)
  (compile-source text 'test))

(define (expanded-datum text)
  (stx->datum (compilation-expanded (compile text))))

(define (contains-symbol? tree sym)
  (cond
    [(symbol? tree) (eq? tree sym)]
    [(pair? tree) (or (contains-symbol? (car tree) sym)
                      (contains-symbol? (cdr tree) sym))]
    [(vector? tree) (for/or ([x (in-vector tree)]) (contains-symbol? x sym))]
    [else #f]))

;; Core-form expansion produces #%datum/#%app and leaves quote payloads alone.
(define e1
  (expanded-datum
   "(module m scheme (#%define-values (x) 1) (#%define-values (f) (lambda (a) (if a x 0))))"))
(check-true (pair? e1))
(check-equal? (car e1) 'module)

;; letrec-like module definitions may be referenced before their RHS.
(define r2 (compile "(module m scheme (define (f) (g)) (define (g) 1))"))
(check-equal? (length (module-expr-globals (compilation-core r2))) 2)

;; `begin` at module level is flattened.
(define r3 (compile "(module m scheme (begin (define x 1) (define y 2)) x)"))
(check-equal? (length (module-expr-globals (compilation-core r3))) 2)

;; A hand-written phase-1 transformer is evaluated and installed.
(define r4
  (compile
   "(module m scheme
      (#%define-syntaxes (second)
        (lambda (stx) (car (cdr (syntax->list stx)))))
      (define x (second (+ 1 2))))"))
(check-true (contains-symbol? (stx->datum (compilation-expanded r4)) '+))

;; begin-for-syntax can define a phase-1 helper used by a transformer.
(define r5
  (compile
   "(module m scheme
      (begin-for-syntax
        (#%define-values (mk) (lambda (stx) (datum->syntax stx (quote (+ 1 2))))))
      (#%define-syntaxes (m) (lambda (stx) (mk stx)))
      (define y (m)))"))
(check-true (contains-symbol? (stx->datum (compilation-expanded r5)) '+))

;; Hygiene: a user binding named `lambda` must not capture the `lambda`
;; introduced by the prelude's `define` macro.
(define r6
  (compile
   "(module m scheme
      (define lambda 42)
      (define (f x) x))"))
(define (find-def core sym)
  (for/or ([d (in-list (module-expr-body core))])
    (and (define-values-expr? d)
         (equal? (module-symbol-name (define-values-expr-id d)) sym)
         d)))
(define f-def (find-def (compilation-core r6) 'f))
(check-true (and f-def (closure-expr? (define-values-expr-rhs f-def))))

;; Hygiene: prelude `cond` introduces the core `if`, not the user's `if`.
(define r7
  (compile
   "(module m scheme
      (define if 99)
      (define (choose x) (cond (x 1) (else 2))))"))
(define choose-def (find-def (compilation-core r7) 'choose))
(check-true (if choose-def #t #f))
(define choose-code
  (and choose-def (closure-expr-code (define-values-expr-rhs choose-def))))
(check-true (and choose-code (if-expr? (car (code-expr-body choose-code)))))

;; Unbound identifiers in a module body are syntax errors.
(check-exn (lambda (e) (syntax-exn? e))
           (lambda () (compile "(module m scheme (define x nope))")))

;; `if` requires an else branch (Racket alignment); `when` is a prelude macro.
(check-exn (lambda (e) (syntax-exn? e))
           (lambda () (compile "(module m scheme (define x (if #t 1)))")))
(check-not-false (compile "(module m scheme (define x (when #t 1)))"))

;; Nested modules are rejected.
(check-exn (lambda (e) (syntax-exn? e))
           (lambda () (compile "(module m scheme (module n scheme 1))")))

;; quote does not expand its payload.
(define r8 (compile "(module m scheme (define q (quote (a b))))"))
(check-true (contains-symbol? (stx->datum (compilation-expanded r8)) 'quote))

;; Racket-style introduced identifiers: a #f datum->syntax context yields empty
;; scopes, while input syntax keeps its use-site scopes.  The introduced `begin`
;; must therefore resolve to the core form, not to the formal named `begin`.
(define r9
  (compile
   "(module m scheme
      (define-syntax twice
        (lambda (stx)
          (let ((e (car (cdr (syntax->list stx)))))
            (datum->syntax #f (list 'begin e e)))))
      (define (f begin) (twice (set! begin 1))))"))
(define f9 (find-def (compilation-core r9) 'f))
(define code9 (and f9 (closure-expr-code (define-values-expr-rhs f9))))
(check-true (and code9 (begin-expr? (car (code-expr-body code9)))))
(check-equal? (length (begin-expr-exprs (car (code-expr-body code9)))) 2)
(check-true (andmap set-expr? (begin-expr-exprs (car (code-expr-body code9)))))

;; The new introspection primitives report the expansion context.
(define r10
  (compile
   "(module m scheme
      (define-syntax ctx
        (lambda (stx) (datum->syntax #f (list 'quote (syntax-local-context)))))
      (define-syntax ph
        (lambda (stx) (datum->syntax #f (list 'quote (syntax-local-phase-level)))))
      (define a (ctx))
      (define b (ph)))"))
(define a-def (find-def (compilation-core r10) 'a))
(define b-def (find-def (compilation-core r10) 'b))
(check-equal? (quote-expr-datum (define-values-expr-rhs a-def)) 'module)
(check-equal? (quote-expr-datum (define-values-expr-rhs b-def)) 0)

;; local-expand accepts Racket-style context symbols.
(define r11
  (compile
   "(module m scheme
      (define-syntax peek
        (lambda (stx)
          (let ((e (car (cdr (syntax->list stx)))))
            (local-expand e 'expression))))
      (define a (peek (let ((x 1)) x))))"))
(define a11 (find-def (compilation-core r11) 'a))
(check-true (app-expr? (define-values-expr-rhs a11)))

;; Value and macro spaces can share a name; head position prefers the macro.
(define r12
  (compile
   "(module m scheme
      (define m 42)
      (define-syntax m (syntax-rules () ((_ x) x)))
      (define a (m 1))
      (define b m))"))
(define a12 (find-def (compilation-core r12) 'a))
(define b12 (find-def (compilation-core r12) 'b))
(check-equal? (quote-expr-datum (define-values-expr-rhs a12)) 1)
(check-true (global-expr? (define-values-expr-rhs b12)))
(check-equal? (module-symbol-name (global-expr-sym (define-values-expr-rhs b12))) 'm)

;; Explicit override replaces an earlier definition; without it the duplicate
;; definition is an error.  Only one definition survives in the module body.
(define r13
  (compile
   "(module m scheme
      (define x 1)
      (define/override x 2)
      (define y x)
      (define-syntax m (syntax-rules () ((_ v) v)))
      (define-syntax/override m (syntax-rules () ((_ v) (+ v 1))))
      (define z (m 1)))"))
(define core13 (compilation-core r13))
(define x13 (find-def core13 'x))
(define y13 (find-def core13 'y))
(define z13 (find-def core13 'z))
(check-equal? (quote-expr-datum (define-values-expr-rhs x13)) 2)
(check-true (global-expr? (define-values-expr-rhs y13)))
(check-true (prim-app-expr? (define-values-expr-rhs z13)))
(define (count-global name)
  (for/sum ([g (in-list (module-expr-globals core13))]
            #:when (eq? (global-entry-sym g) name))
    1))
(check-equal? (count-global 'x) 1)
(define (count-x-defs)
  (for/sum ([d (in-list (module-expr-body core13))]
            #:when (and (define-values-expr? d)
                        (eq? (module-symbol-name (define-values-expr-id d)) 'x)))
    1))
(check-equal? (count-x-defs) 1)

;; Duplicate definition without override is rejected.
(check-exn exn:fail?
           (lambda ()
             (compile
              "(module m scheme
                 (define x 1)
                 (define x 2))")))

;; `override` only accepts definition forms for now.
(check-exn syntax-exn?
           (lambda ()
             (compile "(module m scheme (override (+ 1 2)))")))

;; Module protocol names are reserved.
(check-exn syntax-exn?
           (lambda ()
             (compile "(module m scheme (define override 1))")))
(check-exn syntax-exn?
           (lambda ()
             (compile "(module m scheme (define-syntax require (syntax-rules () ((_ x) x))))")))
