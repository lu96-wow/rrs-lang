#lang racket/base

(require rackunit
         racket/list
         "../common/api.rkt"
         "../frontend/api.rkt")

;; Make any rackunit failure abort the test process.
(current-check-handler (lambda (ci) (raise ci)))

;; ---------------------------------------------------------------------------
;; reader

(check-equal?
 (map stx->datum (read-syntax-string "(a (b . c) #(1 2) #u8(1 2) #\\a #t 12 \"x\")"))
 '((a (b . c) #(1 2) #"\1\2" #\a #t 12 "x")))

(check-true
 (srcloc? (stx-srcloc (car (read-syntax-string "(x)")))))

;; ---------------------------------------------------------------------------
;; scope sets and resolution

(define test-module-scope (new-scope 'module))
(define outer (new-scope 'local))
(define inner (new-scope 'local))
(define base (scope-set-add empty-scope-set test-module-scope))
(define outer-ss (scope-set-add base outer))
(define inner-ss (scope-set-add outer-ss inner))

(define k-outer (make-key 'a))
(define k-inner (make-key 'a))
(void (add-binding! outer-ss 'value 'a
              (make-binding 'variable k-outer (hname 'value k-outer 'a))))
(void (add-binding! inner-ss 'value 'a
              (make-binding 'variable k-inner (hname 'value k-inner 'a))))

(define user-id (stx 'a outer-ss #f (hash)))
(define inner-id (stx 'a inner-ss #f (hash)))
(check-equal? (binding-payload (resolve user-id 0 'value #f)) k-outer)
(check-equal? (binding-payload (resolve inner-id 0 'value #f)) k-inner)
(check-true (free-identifier=? user-id user-id))
(check-false (free-identifier=? user-id inner-id))
(check-false (bound-identifier=? user-id inner-id))

;; ---------------------------------------------------------------------------
;; macro-introduced binding hygiene

(define intro (new-scope 'macro))
(define h-local (new-scope 'local))
(define user-scopes (scope-set-add base h-local))
(define macro-scopes (scope-set-add user-scopes intro))
(define k-user (make-key 'a))
(define k-macro (make-key 'a))
(void (add-binding! user-scopes 'value 'a
              (make-binding 'variable k-user (hname 'value k-user 'a))))
(void (add-binding! macro-scopes 'value 'a
              (make-binding 'variable k-macro (hname 'value k-macro 'a))))
(define user-ref (stx 'a user-scopes #f (hash)))
(define macro-ref (stx 'a macro-scopes #f (hash)))
(check-equal? (binding-payload (resolve user-ref 0 'value #f)) k-user)
(check-equal? (binding-payload (resolve macro-ref 0 'value #f)) k-macro)
(check-false (hname=? (binding-hname (resolve user-ref 0 'value #f))
                      (binding-hname (resolve macro-ref 0 'value #f))))

;; Macro-introduced identifiers carry a distinct introduction scope even when
;; a language binder later adds the same local scope to both.
(define pe-hyg
  (expand-program
   (read-syntax-string
    "(module h rt
       (define-syntax wow (syntax-rules () ((_ ) (define a 0))))
       (block (define a 1) (wow)))")))
(define (collect-a-ids s)
  (define acc '())
  (define (walk x)
    (cond
      [(identifier? x)
       (when (eq? (stx-e x) 'a) (set! acc (cons x acc)))]
      [(stx? x)
       (define e (stx-e x))
       (cond
         [(pair? e) (walk (car e)) (walk (cdr e))]
         [(vector? e) (for ([y (in-vector e)]) (walk y))]
         [else (void)])]))
  (walk s)
  acc)
(define a-ids (collect-a-ids (car (module-syntax (program-module pe-hyg 'h)))))
(check-equal? (length a-ids) 2)
(check-false (scope-set=? (stx-scopes (car a-ids)) (stx-scopes (cadr a-ids))))

;; ---------------------------------------------------------------------------
;; module expansion and macro graph

(define (expand-src src)
  (expand-program (read-syntax-string src)))

(define pe
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide (macro inc)))
    (module app rt
      (require lib)
      (define-var (s64 x) (inc 1))
      (provide x))"))

(check-equal? (program-expand-order pe) '(lib app))
(define app (program-module pe 'app))
(check-equal? (map stx->datum (module-syntax app))
              '((define-var (s64 x) (+ 1 1))))
(check-true
 (and (hash-ref (namespace-macro (module-exports (program-module pe 'lib))) 'inc #f) #t))

;; Macro-generated require participates in the graph.
(define pe2
  (expand-src
   "(module a rt
      (define-syntax req (syntax-rules () ((_ p) (require p))))
      (req b)
      (define-var (s64 x) 1)
      (provide x))
    (module b rt
      (define-var (s64 y) 2)
      (provide y))"))
(check-equal? (program-expand-order pe2) '(b a))

;; Value-only require creates a runtime edge but not a macro-expansion edge.
(define pe3
  (expand-src
   "(module a rt
      (require (only-in b (value x)))
      (provide y))
    (module b rt
      (define-var (s64 x) 1)
      (provide x))"))
(check-equal? (program-expand-order pe3) '(a b))
(check-equal? (program-runtime-order pe3) '(b a))

;; Macro require cycle is rejected.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (require b) (provide x))
               (module b rt (require a) (provide y))")))

;; syntax-rules ellipsis and literal matching.
(define pe4
  (expand-src
   "(module m rt
      (define-syntax mk (syntax-rules () ((_ x ...) (list x ...))))
      (define-syntax lit (syntax-rules (else) ((_ else) 1) ((_ x) 2)))
      (define-var (s64 a) (mk 1 2 3))
      (define-var (s64 b) (lit else))
      (define-var (s64 c) (lit nope))
      (provide a b c))"))
(define m4 (program-module pe4 'm))
(check-equal? (map stx->datum (module-syntax m4))
              '((define-var (s64 a) (list 1 2 3))
                (define-var (s64 b) 1)
                (define-var (s64 c) 2)))

;; Phase-1 prelude and begin-for-syntax.
(define pe5
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (let* ((x 1) (y (+ x 1)))
                    (cond ((= y 2) 10) (else 20)))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe5 'm)))
              '((define-var (s64 a) 10)))

;; Provide selectors preserve the exported binding identity.
(define pe6
  (expand-src
   "(module l rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (provide (rename-out [a c]) (prefix-out p: b)))"))
(define l6 (program-module pe6 'l))
(check-true (and (hash-ref (namespace-macro (module-exports l6)) 'c #f) #t))
(check-true (and (hash-ref (namespace-macro (module-exports l6)) 'p:b #f) #t))
(check-false (hash-ref (namespace-macro (module-exports l6)) 'a #f))

;; syntax-case / with-syntax.
(define pe7
  (expand-src
   "(module m rt
      (define-syntax m
        (lambda (stx)
          (syntax-case stx (=>)
            ((_ x => y) (syntax (list x y)))
            ((_ x ...) (with-syntax ((n 9))
                         (syntax (list x ... n)))))))
      (define-var (s64 a) (m 1 => 2))
      (define-var (s64 b) (m 1 2 3))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe7 'm)))
              '((define-var (s64 a) (list 1 2))
                (define-var (s64 b) (list 1 2 3 9))))

;; A macro-generated local macro does not overwrite a user macro with the
;; same spelling; scope resolution picks the user macro.
(define pe8
  (expand-src
   "(module m rt
      (define-syntax wow
        (syntax-rules ()
          ((_ ) (define-syntax x (syntax-rules () ((_ ) 1))))))
      (define-syntax x (syntax-rules () ((_ ) 2)))
      (wow)
      (define-var (s64 a) (x))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe8 'm)))
              '((define-var (s64 a) 2)))

;; Conflicting macro exports are rejected unless overridden.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module l rt
                 (define-syntax a (syntax-rules () ((_ ) 1)))
                 (define-syntax b (syntax-rules () ((_ ) 2)))
                 (provide (rename-out [a x] [b x])))")))
(check-true
 (and (expand-src
       "(module l rt
          (define-syntax a (syntax-rules () ((_ ) 1)))
          (define-syntax b (syntax-rules () ((_ ) 2)))
          (override (provide (rename-out [a x] [b x]))))")
      #t))

;; Protocol forms are only valid at module top level.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt (language-form (require lib)) (provide x))")))

;; Custom syntax-rules ellipsis.
(define pe9
  (expand-src
   "(module m rt
      (define-syntax mk
        (syntax-rules ::: ()
          ((_ x :::) (list x :::))))
      (define-var (s64 a) (mk 1 2 3))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe9 'm)))
              '((define-var (s64 a) (list 1 2 3))))

;; syntax-case fenders.
(define pe10
  (expand-src
   "(module m rt
      (define-syntax m
        (lambda (stx)
          (syntax-case stx ()
            ((_ x) (number? (syntax->datum (syntax x))) (syntax 1))
            ((_ x) (syntax 2)))))
      (define-var (s64 a) (m 3))
      (define-var (s64 b) (m z))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe10 'm)))
              '((define-var (s64 a) 1) (define-var (s64 b) 2)))

;; phase-1 case and begin0.
(define pe11
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (case 2 ((1) 10) ((2 3) 20) (else 30)))
        (define k (begin0 1 2 3)))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-syntax getk (lambda (stx) (datum->syntax stx k)))
      (define-var (s64 a) (get))
      (define-var (s64 b) (getk))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe11 'm)))
              '((define-var (s64 a) 20) (define-var (s64 b) 1)))

;; Macro entries carry a macro type.
(define pe12
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (provide (macro a)))"))
(define a-entry
  (hash-ref (namespace-macro (module-exports (program-module pe12 'm))) 'a))
(check-true (macro-type? (binding-entry-type a-entry)))

;; (... ...) escape produces a literal ellipsis.
(define pe13
  (expand-src
   "(module m rt
      (define-syntax mk
        (syntax-rules () ((_ ) (quote (... ...)))))
      (define-var (s64 a) (mk))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe13 'm)))
              '((define-var (s64 a) (quote (...)))))

;; Nested ellipsis in patterns and templates.
(define pe14
  (expand-src
   "(module m rt
      (define-syntax m
        (syntax-rules ()
          ((_ (x ...) ...) (list (list x ...) ...))))
      (define-var (s64 a) (m (1 2) (3 4)))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe14 'm)))
              '((define-var (s64 a) (list (list 1 2) (list 3 4)))))

;; Generic phase-0 #%define-values uses hygienic module identities.
(define pe15
  (expand-src
   "(module m rt
      (#%define-values (a) 1)
      (define-syntax wow
        (syntax-rules () ((_ ) (#%define-values (a) 0))))
      (wow)
      (provide a))"))
(define def-a-ids
  (for/list ([f (in-list (module-syntax (program-module pe15 'm)))]
             #:when (let ([e (syntax-list-elements f)])
                      (and e (eq? (stx-e (car e)) '#%define-values))))
    (define e (syntax-list-elements f))
    (car (syntax-list-elements (cadr e)))))
(check-equal? (length def-a-ids) 2)
(check-false
 (hname=?
  (binding-hname (resolve (list-ref def-a-ids 0) 0 'value (lambda (_p _s _n) #f)))
  (binding-hname (resolve (list-ref def-a-ids 1) 0 'value (lambda (_p _s _n) #f)))))

;; Macro import spec selectors.
(define (expand-import spec use)
  (expand-src
   (format "(module lib rt
              (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
              (provide (macro inc)))
            (module app rt
              (require ~a)
              (define-var (s64 x) (~a 1))
              (provide x))"
           spec use)))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(only-in lib inc)" "inc") 'app)))
              '((define-var (s64 x) (+ 1 1))))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(rename-in lib [inc plus1])" "plus1") 'app)))
              '((define-var (s64 x) (+ 1 1))))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(prefix-in l: lib)" "l:inc") 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; begin-for-syntax is letrec.
(define pe16
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define a (lambda () b))
        (define b 2))
      (define-syntax get (lambda (stx) (datum->syntax stx (a))))
      (define-var (s64 x) (get))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe16 'm)))
              '((define-var (s64 x) 2)))

;; all-from-out re-exports the original macro identity through an
;; intermediate module.
(define pe17
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide (macro inc)))
    (module mid rt
      (require lib)
      (provide (all-from-out lib)))
    (module app rt
      (require mid)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe17 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; Duplicate / unknown modules are rejected.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (provide x))
               (module a rt (provide y))")))
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (require missing) (provide x))")))

;; quasiquote family.
(define pe18
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (quasiquote (1 (unquote (+ 1 1))
                                (unquote-splicing (list 3 4)))))
        (define v (quasiquote #(1 (unquote (+ 1 1))
                                  (unquote-splicing (list 3 4)))))
        (define d (quasiquote (a . b))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-syntax getv (lambda (stx) (datum->syntax stx v)))
      (define-syntax getd (lambda (stx) (datum->syntax stx d)))
      (define-var (s64 a) (get))
      (define-var (s64 b) (getv))
      (define-var (s64 c) (getd))
      (provide a b c))"))
(check-equal? (map stx->datum (module-syntax (program-module pe18 'm)))
              '((define-var (s64 a) (1 2 3 4))
                (define-var (s64 b) #(1 2 3 4))
                (define-var (s64 c) (a . b))))

;; Nested quasiquote preserves the inner form and lowers one unquote level.
(define pe19
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (quasiquote (a (quasiquote (b (unquote (unquote (+ 1 2)))))))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe19 'm)))
              '((define-var (s64 a) (a (quasiquote (b (unquote 3)))))))

;; With a language prelude, the module scope is still the binding attach point.
(define pe20
  (expand-program
   (read-syntax-string
    "(module m rt
       (define-var (s64 a) (prelude-form 1))
       (provide a))")
   #:language-preludes (hash 'rt (hash 'prelude-form (lambda (stx) (datum->syntax stx 1))))))
(check-eq? (scope-kind (scope-set-max (module-scope (program-module pe20 'm)))) 'module)
(check-equal? (map stx->datum (module-syntax (program-module pe20 'm)))
              '((define-var (s64 a) 1)))

;; Self-require is rejected even for value-only imports.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (require (only-in a (value x))) (provide x))")))

;; Custom ellipsis inside nested patterns.
(define pe21
  (expand-src
   "(module m rt
      (define-syntax m
        (syntax-rules ::: ()
          ((_ (x :::) :::) (list (list x :::) :::))))
      (define-var (s64 a) (m (1 2) (3)))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe21 'm)))
              '((define-var (s64 a) (list (list 1 2) (list 3)))))

;; Cross-kind dependency cycle is legal.
(define pe22
  (expand-src
   "(module a rt
      (require (only-in b (macro m)))
      (define-var (s64 x) (m 1))
      (provide x))
    (module b rt
      (require (only-in a (value x)))
      (define-syntax m (syntax-rules () ((_ y) (+ y 1))))
      (provide (macro m) x))"))
(check-equal? (program-expand-order pe22) '(b a))
(check-equal? (program-runtime-order pe22) '(a b))

;; `or` evaluates its test expression once.
(define pe23
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define b (box 0))
        (define n (or (begin (set-box! b (+ (unbox b) 1)) #t) #f))
        (define c (unbox b)))
      (define-syntax getn (lambda (stx) (datum->syntax stx n)))
      (define-syntax getc (lambda (stx) (datum->syntax stx c)))
      (define-var (s64 a) (getn))
      (define-var (s64 b) (getc))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe23 'm)))
              '((define-var (s64 a) #t) (define-var (s64 b) 1)))

;; Phase-1 internal definitions use letrec semantics.
(define pe24
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define f (lambda ()
                    (define x (lambda () y))
                    (define y 1)
                    (+ (x) 2)))
        (define n (f)))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe24 'm)))
              '((define-var (s64 a) 3)))

;; A definition in an expression position is rejected.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt
                 (begin-for-syntax
                   (define n (if #t (define x 1) 2)))
                 (provide n))")))

;; Local macros are intentionally rejected.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt
                 (define-var (s64 a)
                   ((lambda ()
                      (define-syntax local (syntax-rules () ((_ ) 1)))
                      (local))))
                 (provide a))")))

;; Self-recursive macros.
(define pe25
  (expand-src
   "(module m rt
      (define-syntax my-or
        (syntax-rules ()
          ((_ ) #f)
          ((_ e) e)
          ((_ e rest ...) (if e e (my-or rest ...)))))
      (define-var (s64 a) (my-or 1 2 3))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe25 'm)))
              '((define-var (s64 a) (if 1 1 (if 2 2 3)))))

;; Mutually recursive macros, including a value binding with the same
;; spelling as a macro.  Non-operator macro names are not expanded.
(define pe26
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ x) (b x))))
      (define-syntax b (syntax-rules () ((_ x) (+ x 1))))
      (define-var (s64 a) (a 1))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe26 'm)))
              '((define-var (s64 a) (+ 1 1))))

(define pe27
  (expand-src
   "(module m rt
      (define-syntax m (syntax-rules () ((_ x) (+ x 1))))
      (define-var (s64 m) 5)
      (define-var (s64 z) (m m))
      (provide z))"))
(check-equal? (map stx->datum (module-syntax (program-module pe27 'm)))
              '((define-var (s64 m) 5)
                (define-var (s64 z) (+ m 1))))

(printf "frontend-test: ok\n")
