#lang racket/base

;; Shared s-exp helper validation tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../compiler/common/sexp.rkt")

(define rec '(sample (alpha 1) (beta (x y))))
(check-true (tagged-list? rec 'sample))
(check-true (keyed-record? rec 'sample))
(check-equal? (field-keys rec) '(alpha beta))
(check-equal? (tagged-field rec 'beta) '(x y))

(check-true (tagged-node? '(node 1 2) 'node 2))
(check-false (tagged-node? '(node 1) 'node 2))
(check-false (keyed-record? '(sample (alpha 1) (alpha 2)) 'sample))
(check-false (keyed-record? '(sample alpha 1) 'sample))

(check-exn exn:fail?
           (lambda () (tagged-field '(sample (alpha 1)) 'missing)))
(check-exn exn:fail?
           (lambda () (tagged-field '(sample (alpha 1) (alpha 2)) 'alpha)))
(check-exn exn:fail?
           (lambda () (tagged-field '(sample alpha 1) 'alpha)))

(printf "tests/common/sexp: ok\n")
