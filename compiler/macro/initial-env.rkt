#lang racket/base

;; Initial expansion environments as an immutable hash-backed struct.

(provide initial-env?
         make-empty-initial-env
         make-initial-env
         initial-env-add
         initial-env-ref
         initial-lookup
         runtime-core-form-tags
         syntax-core-form-tags
         runtime-primitive-names
         syntax-primitive-names
         core-form-tag
         core-form-binding?
         primitive-binding?
         transformer-binding?
         variable-binding?)

(require racket/list
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "../common/error.rkt"
         "context.rkt"
         "phase-prelude.rkt"
         "language-tables.rkt")

(struct initial-env (table))

(define (make-empty-initial-env) (initial-env (hash)))

(define (initial-env-add env phase space sym b)
  (initial-env (hash-set (initial-env-table env) (list phase space sym) b)))

(define (initial-env-ref env phase space sym)
  (hash-ref (initial-env-table env) (list phase space sym) #f))

(define (initial-lookup env)
  (lambda (phase space sym)
    (initial-env-ref env phase space sym)))

(define (make-form-with-template head args template)
  (datum->syntax/context template (cons head args)))

(define (boot-define-syntax stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3) (identifier? (cadr e)))
    (raise-syntax-error 'define-syntax "expected (define-syntax name rhs)" stx))
  (define name (cadr e))
  (define rhs-forms (cddr e))
  (define rhs
    (cond
      [(null? rhs-forms)
       (raise-syntax-error 'define-syntax "missing transformer expression" stx)]
      [(null? (cdr rhs-forms)) (car rhs-forms)]
      [else
       (make-form-with-template
        (make-introduced-id 'begin (stx-srcloc stx))
        rhs-forms stx)]))
  (make-form-with-template
   (make-introduced-id '#%define-syntaxes (stx-srcloc stx))
   (list (datum->syntax/context stx (list name)) rhs)
   stx))

(define (make-initial-env)
  (define env (make-empty-initial-env))
  (for ([tag (in-list runtime-core-form-tags)])
    (set! env (initial-env-add env phase-runtime 'value tag
                               (make-binding 'core-form tag))))
  (for ([tag (in-list syntax-core-form-tags)])
    (set! env (initial-env-add env phase-syntax 'value tag
                               (make-binding 'core-form tag))))
  (for ([name (in-list runtime-primitive-names)])
    (set! env (initial-env-add env phase-runtime 'value name
                               (make-binding 'primitive name))))
  (for ([name (in-list syntax-primitive-names)])
    (set! env (initial-env-add env phase-syntax 'value name
                               (make-binding 'primitive name))))
  (for ([(name t) (in-hash phase-prelude-macros)])
    (set! env (initial-env-add env phase-syntax 'macro name
                               (make-binding 'transformer t
                                             (hname 'macro
                                                    (list 'syntax-prelude name)
                                                    name)))))
  (set! env (initial-env-add env phase-runtime 'macro 'define-syntax
                             (make-binding 'transformer boot-define-syntax
                                           (hname 'macro 'boot-define-syntax 'define-syntax))))
  env)

(define (core-form-tag b)
  (and (binding? b)
       (eq? (binding-kind b) 'core-form)
       (binding-payload b)))

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))
(define (primitive-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'primitive)))
(define (transformer-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'transformer)))
(define (variable-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'variable)))
