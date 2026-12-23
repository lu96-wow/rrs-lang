#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../common/api.rkt")

;; resolve cache returns and invalidates on add-binding! / replace
(define world (make-scope-world))
(define sc (new-scope world 'module))
(define scopes (scope-set-add empty-scope-set sc))
(define id (stx 'x scopes #f (hash)))

(define b1 (make-binding 'variable (make-key world 'x1)))
(define b2 (make-binding 'variable (make-key world 'x2)))
(define b3 (make-binding 'variable (make-key world 'x3)))

(check-false (resolve world id 'runtime 'value #f))
(add-binding! world scopes 'value 'x b1 'runtime #f)
(check-true (binding-identity=? (resolve world id 'runtime 'value #f) b1))
(check-true (binding-identity=? (resolve world id 'runtime 'value #f) b1))

(add-binding! world scopes 'value 'x b2 'runtime #t)
(check-true (binding-identity=? (resolve world id 'runtime 'value #f) b2))

;; initial lookup fallback still works when no table binding exists
(define id-y (stx 'y scopes #f (hash)))
(check-equal? (resolve world id-y 'runtime 'value
                       (lambda (_p _s sym) (and (eq? sym 'y) b3)))
              b3)
;; cached #f from table lookup is a cache hit, fallback still applied each time
(check-equal? (resolve world id-y 'runtime 'value
                       (lambda (_p _s sym) (and (eq? sym 'y) b3)))
              b3)

;; maximal-subset resolution and ambiguity
(define w2 (make-scope-world))
(define s1 (new-scope w2 'local))
(define s2 (new-scope w2 'local))
(define set1 (scope-set-add empty-scope-set s1))
(define set12 (scope-set-add set1 s2))
(define id-both (stx 'z set12 #f (hash)))
(define bz1 (make-binding 'variable (make-key w2 'z1)))
(define bz2 (make-binding 'variable (make-key w2 'z2)))
(add-binding! w2 set1 'value 'z bz1 'runtime #f)
(add-binding! w2 set12 'value 'z bz2 'runtime #f)
(check-true (binding-identity=? (resolve w2 id-both 'runtime 'value #f) bz2))

;; free-identifier=? reaches same resolved identity even with an extra scope
(define a (stx 'z set12 #f (hash)))
(define extra (new-scope w2 'local))
(define b (stx 'z (scope-set-add set12 extra) #f (hash)))
(check-true (free-identifier=? w2 a b 'runtime 'value #f))
(check-false (bound-identifier=? a b 'runtime))

(printf "tests/scope/scope: ok\n")
