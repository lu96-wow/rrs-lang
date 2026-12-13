#lang racket/base

(require rackunit
         racket/list
         "../common/api.rkt"
         "../frontend/api.rkt")

;; ---------------------------------------------------------------------------
;; reader

(check-equal?
 (map stx->datum (read-syntax-string "(a (b . c) #(1 2) #u8(1 2) #\\a #t 12 \"x\")"))
 '((a (b . c) #(1 2) #"\1\2" #\a #t 12 "x")))

(check-true
 (srcloc? (stx-srcloc (car (read-syntax-string "(x)")))))

;; ---------------------------------------------------------------------------
;; scope sets and resolution

(define module-scope (new-scope 'module))
(define outer (new-scope 'local))
(define inner (new-scope 'local))
(define base (scope-set-add empty-scope-set module-scope))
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

(printf "frontend-test: ok\n")
