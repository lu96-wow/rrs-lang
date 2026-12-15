#lang racket/base

;; tests/legacy/head-test.rkt — head classification is data, not spelling.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../spec/legacy/binding.rkt"
         "../../common/diagnostic.rkt"
         "../../spec/head/head.rkt")

;; ---------------------------------------------------------------------------
;; scopes, bindings, initial env

(define scope-world (make-scope-world))
(define module-scope (new-scope scope-world 'module))
(define intro1 (new-scope scope-world 'macro))
(define intro2 (new-scope scope-world 'macro))

(define base (scope-set-add empty-scope-set module-scope))
(define base+intro1 (scope-set-add base intro1))
(define base+intro2 (scope-set-add base intro2))

(define (id sym scopes) (stx sym scopes #f (hash)))

(define (ev phase space sym scopes defined-sym)
  (binding-event phase space
                 (make-module-hname space 'm phase defined-sym sym)
                 sym (scope-set-ids scopes) 0 'source #f))

(define begin-var (ev 0 'value 'begin base 'begin))
(define if-var (ev 0 'value 'if base 'if))
(define m-macro (ev 0 'macro 'm base 'm))
(define require-macro (ev 0 'macro 'require base 'require))
(define amb1 (ev 0 'macro 'amb base+intro1 'amb1))
(define amb2 (ev 0 'macro 'amb base+intro2 'amb2))

(define bindings (list begin-var if-var m-macro require-macro amb1 amb2))
(define bindings-no-begin (filter (lambda (b) (not (eq? (binding-event-name b) 'begin))) bindings))

(define env
  (for/fold ([e empty-initial-env])
            ([entry (in-list '((0 value begin core-form begin)
                               (0 value if core-form if)
                               (0 value quote core-form quote)
                               (0 value #%define-values core-form #%define-values)
                               (0 value + primitive #f)
                               (1 macro cond prelude #f)))])
    (apply initial-env-add e entry)))

(define (classify head bs phase context)
  (call-with-values (lambda () (classify-head head bs env phase context)) list))

(define (kind+tag head bs phase context)
  (define r (car (classify head bs phase context)))
  (list (head-ref-kind r) (head-ref-symbol r) (head-ref-tag r)))

;; ---------------------------------------------------------------------------
;; a local definition shadows the core form: (begin 1 2) is an expression

(check-equal? (kind+tag (id 'begin base) bindings 0 'module-top)
              '(variable begin #f))
(check-equal? (kind+tag (id 'begin base) bindings-no-begin 0 'module-top)
              '(core begin begin))
(check-equal? (kind+tag (id 'if base) bindings 0 'module-top)
              '(variable if #f))
(check-equal? (kind+tag (id '#%define-values base) bindings 0 'module-top)
              '(core #%define-values #%define-values))

;; a resolved local macro is a macro, not a core form
(check-equal? (kind+tag (id 'm base) bindings 0 'module-top)
              '(macro m #f))
(check-equal? (head-ref->datum (car (classify (id 'm base) bindings 0 'module-top)))
              `(head macro m
                     (binding 0 macro (module-ref m 0 m) m ,(scope-set-ids base) 0 source #f)
                     #f))

;; ---------------------------------------------------------------------------
;; protocol forms are reserved spellings at module top: spelling wins even
;; though a same-name macro binding exists (12 §2 says it may not be shadowed)

(check-equal? (kind+tag (id 'require base) bindings 0 'module-top)
              '(protocol require #f))
;; ... but only at module top; in expression position it is the macro
(check-equal? (kind+tag (id 'require base) bindings 0 'expression)
              '(macro require #f))

;; ---------------------------------------------------------------------------
;; opaque is normal: the front end knows nothing about this head

(check-equal? (kind+tag (id 'foo base) bindings 0 'module-top)
              '(opaque foo #f))

;; ---------------------------------------------------------------------------
;; phase is explicit in the initial env too

(check-equal? (kind+tag (id 'cond base) bindings 1 'expression)
              '(prelude cond #f))
(check-equal? (kind+tag (id 'cond base) bindings 0 'module-top)
              '(opaque cond #f))

;; ---------------------------------------------------------------------------
;; ambiguity is a diagnostic, not a silent fallback

(define amb-head (id 'amb (scope-set-add base+intro1 intro2)))
(define amb (classify amb-head bindings 0 'module-top))
(check-equal? (car amb) #f)
(check-equal? (map diagnostic->datum (cadr amb))
              '((diagnostic head "ambiguous macro head" amb)))

(printf "tests/legacy/head: ok\n")
