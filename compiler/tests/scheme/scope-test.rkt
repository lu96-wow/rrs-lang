#lang racket/base

(require rackunit
         "../../syntax/reader.rkt"
         "../../common/syntax.rkt"
         "../../common/scope.rkt")

(define (read1 s) (car (read-syntax-string s)))
(define (id sym [scopes empty-scope-set])
  (stx sym scopes (srcloc 'test 0 0) (hash)))

(define s1 (new-scope 'local))
(define s2 (new-scope 'local))
(define s3 (new-scope 'local))

;; Descending ids and immutable set operations.
(define ss (scope-set-add (scope-set-add empty-scope-set s1) s2))
(check-equal? (map scope-id (scope-set-scopes ss))
              (list (scope-id s2) (scope-id s1)))
(check-equal? (scope-set-max-id ss) (scope-id s2))
(check-true (scope-set-member? ss s1))
(check-true (scope-set-subset? (scope-set-add empty-scope-set s1) ss))
(check-false (scope-set-subset? ss (scope-set-add empty-scope-set s1)))
(check-true (scope-set=? ss (scope-set-add (scope-set-add empty-scope-set s2) s1)))
(check-true (scope-set-empty? (scope-set-remove (scope-set-remove ss s1) s2)))

;; Maximum-subset resolution and shadowing.
(define x1 (id 'x (scope-set-add empty-scope-set s1)))
(void (add-binding! (stx-scopes x1) 'value 'x (binding 'variable 1) 0))
(check-equal? (binding-payload (resolve x1 0 'value #f)) 1)

(define x12 (id 'x (scope-set-add (scope-set-add empty-scope-set s1) s2)))
(define x12* (stx (stx-e x12) (scope-set-add (stx-scopes x12) s2) (stx-srcloc x12) (stx-props x12)))
(define (add-syntax-scope-test x)
  ;; local helper: use the same operation as the expander
  (stx (stx-e x) (scope-set-add (stx-scopes x) s2) (stx-srcloc x) (stx-props x)))
(void (add-binding! (stx-scopes x12*) 'value 'x (binding 'variable 2) 0))
(check-equal? (binding-payload (resolve x12* 0 'value #f)) 2)
(check-equal? (binding-payload (resolve x1 0 'value #f)) 1)

(define x123 (stx (stx-e x12*) (scope-set-add (stx-scopes x12*) s3)
                  (stx-srcloc x12*) (stx-props x12*)))
(check-equal? (binding-payload (resolve x123 0 'value #f)) 2)

;; An identifier that carries only the newer scope does not see a binding
;; registered on a set that also contains an older scope.
(define x2only (id 'x (scope-set-add empty-scope-set s2)))
(check-false (resolve x2only 0 'value #f))

;; Two incomparable maximal candidates are ambiguous.
(define y2 (id 'y (scope-set-add empty-scope-set s2)))
(define y1 (id 'y (scope-set-add empty-scope-set s1)))
(void (add-binding! (stx-scopes y1) 'value 'y (binding 'variable 10) 0))
(void (add-binding! (stx-scopes y2) 'value 'y (binding 'variable 20) 0))
(define y12 (stx 'y (scope-set-add (scope-set-add empty-scope-set s1) s2)
                 (srcloc 'test 0 0) (hash)))
(check-eq? (resolve y12 0 'value #f) 'ambiguous)

;; Duplicate {phase, sym, scope-set} is rejected.
(check-exn exn:fail?
           (lambda ()
             (add-binding! (stx-scopes x1) 'value 'x (binding 'variable 3) 0)))

;; Identifier equality.
(check-true (bound-identifier=? x1 (id 'x (stx-scopes x1))))
(check-false (bound-identifier=? x1 x12*))
(check-true (free-identifier=? x1 (id 'x (stx-scopes x1)) 0 'value #f))
(check-false (free-identifier=? x1 x12* 0 'value #f))
(check-true (free-identifier=? (id 'z empty-scope-set) (id 'z empty-scope-set) 0 'value #f))
(check-false (free-identifier=? (id 'z empty-scope-set) x1 0 'value #f))

;; Initial environment is consulted only when scope tables have no candidate.
(check-equal? (binding-kind (resolve (id 'car) 0 'value
                                     (lambda (ph space sym)
                                       (and (eq? space 'value) (eq? sym 'car) (binding 'primitive 'car)))))
              'primitive)
(check-false (resolve (id 'car empty-scope-set) 0 'value #f))

;; datum->syntax preserves nested syntax objects and wraps only datum nodes.
(define inner (id 'inner (scope-set-add empty-scope-set s1)))
(define ctx (id 'ctx (scope-set-add empty-scope-set s2)))
(define built (stx->list (datum->syntax ctx (list 'outer inner))))
(check-equal? (map stx-e built) '(outer inner))
(check-equal? (stx-scopes (car built)) (stx-scopes ctx))
(check-eq? (cadr built) inner)

;; A #f context produces empty scopes, #f srcloc, and empty properties.
(define empty-ctx (datum->syntax #f 'x))
(check-true (scope-set-empty? (stx-scopes empty-ctx)))
(check-false (stx-srcloc empty-ctx))
(check-equal? (binding-kind (resolve empty-ctx 0 'value
                                     (lambda (ph space sym)
                                       (and (eq? space 'value) (eq? sym 'x) (binding 'primitive 'x)))))
              'primitive)
(define empty-list (stx->list (datum->syntax #f (list 'a inner))))
(check-eq? (cadr empty-list) inner)
(check-true (scope-set-empty? (stx-scopes (car empty-list))))

;; Value and macro spaces are independent.
(define z (id 'z (scope-set-add empty-scope-set s1)))
(void (add-binding! (stx-scopes z) 'value 'z (binding 'variable 100) 0))
(void (add-binding! (stx-scopes z) 'macro 'z (binding 'transformer 'macro-z) 0))
(check-equal? (binding-payload (resolve z 0 'value #f)) 100)
(check-equal? (binding-payload (resolve z 0 'macro #f)) 'macro-z)
(check-true (free-identifier=? z (id 'z (stx-scopes z)) 0 'value #f))
(check-true (free-identifier=? z (id 'z (stx-scopes z)) 0 'all #f))

;; Explicit override replaces only the exact binding; without it duplicates error.
(define ov (id 'ov (scope-set-add empty-scope-set s1)))
(void (add-binding! (stx-scopes ov) 'value 'ov (binding 'variable 1) 0))
(check-exn exn:fail?
           (lambda ()
             (add-binding! (stx-scopes ov) 'value 'ov (binding 'variable 2) 0)))
(void (add-binding! (stx-scopes ov) 'value 'ov (binding 'variable 3) 0 #t))
(check-equal? (binding-payload (resolve ov 0 'value #f)) 3)
