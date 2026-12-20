#lang racket/base

;; tests/legacy/head-policy-test.rkt — decision (a) is data and is testable.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../spec/legacy/binding.rkt"
         "../../spec/head/head.rkt"
         "../../spec/head/policy.rkt")

;; ---------------------------------------------------------------------------
;; scopes, bindings, initial env (same shape as head-golden)

(define module-scope (new-scope (make-scope-world) 'module))
(define base (scope-set-add empty-scope-set module-scope))
(define (id sym) (stx sym base #f (hash)))

(define (ev phase space sym defined-sym)
  (binding-event phase space
                 (make-module-hname space 'm phase defined-sym sym)
                 sym (scope-set-ids base) 0 'source #f))

(define quote-var (ev 0 'value 'quote 'quote))
(define begin-var (ev 0 'value 'begin 'begin))
(define m-macro (ev 0 'macro 'm 'm))

(define bindings (list quote-var begin-var m-macro))
(define bindings-no-shadow (list m-macro))

(define env
  (for/fold ([e empty-initial-env])
            ([entry (in-list '((0 value quote core-form quote)
                               (0 value quote-syntax core-form quote-syntax)
                               (0 value begin core-form begin)
                               (0 value if core-form if)))])
    (apply initial-env-add e entry)))

(define (head-of sym bs phase context)
  (car (call-with-values (lambda () (classify-head (id sym) bs env phase context)) list)))

;; ---------------------------------------------------------------------------
;; the policy value

(check-equal? (expansion-policy->datum default-policy)
              '(expansion-policy (quote quote-syntax)))
(check-true (datum-barrier? default-policy 'quote))
(check-true (datum-barrier? default-policy 'quote-syntax))
(check-false (datum-barrier? default-policy 'if))
(check-false (datum-barrier? default-policy #f))

;; ---------------------------------------------------------------------------
;; quote / quote-syntax are barriers only when they resolve to the core form

(check-false (walk-children? default-policy (head-of 'quote bindings-no-shadow 0 'module-top)))
(check-false (walk-children? default-policy (head-of 'quote-syntax bindings-no-shadow 0 'module-top)))

;; a local binding shadows the core form, so it is no longer a barrier
(check-true (walk-children? default-policy (head-of 'quote bindings 0 'module-top)))

;; ---------------------------------------------------------------------------
;; everything else is walked

(check-true (walk-children? default-policy (head-of 'begin bindings-no-shadow 0 'module-top)))
(check-true (walk-children? default-policy (head-of 'm bindings 0 'module-top)))
;; opaque language form: the front end walks it, the language author quotes data
(check-true (walk-children? default-policy (head-of 'define-var bindings 0 'module-top)))
(check-true (walk-children? default-policy #f))

(printf "tests/legacy/head-policy: ok\n")
