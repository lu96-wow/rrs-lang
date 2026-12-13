#lang racket/base

;; spec/head.rkt — classify a form head as explicit data.
;;
;; This replaces the `(case (stx-e head) ...)` dispatch in the module walker.
;; Two different rules are in play, and they must not be conflated:
;;
;;   * module protocol forms (require / provide / override / layout-bind /
;;     bind-rt-entry) are RESERVED SPELLINGS at module top level (12 §2).
;;     A macro-generated `require` has an introduction scope; spelling still
;;     wins, and a same-name macro/definition may not shadow it.
;;   * everything else is resolved as a BINDING.  Core forms (begin, if,
;;     #%define-values, quote, ...) live in the explicit initial env, so a
;;     local `(define begin ...)` shadows the core form the same way it would
;;     shadow anything else.  This is why `(begin 1 2)` after `(define begin 1)`
;;     is an expression, not a definition-context splice.
;;
;; `opaque` is not an error: it means "the front end has no binding for this
;; head", which is the normal state of a language form (define-var, struct,
;; asm instructions, ...).  The language consumer owns what happens next.

(provide (struct-out head-ref)
         protocol-heads
         classify-head
         head-ref->datum)

(require "../../common/api.rkt"
         "../../frontend/binding.rkt"
         "../../frontend/diagnostic.rkt")

;; Module-level reserved spellings (12 §2).  Not shadowable.
(define protocol-heads
  '(require provide override layout-bind bind-rt-entry))

(struct head-ref (kind symbol binding tag) #:transparent)
;; kind    : protocol | macro | prelude | core | variable | primitive | opaque
;; binding : binding-event for macro/variable
;; tag     : core-form tag for kind = core

(define (head-diagnostic head msg)
  (diagnostic 'head msg #f (stx->datum head)))

;; classify-head : head-stx x bindings x initial-env x phase x context
;;                 -> (values head-ref (listof diagnostic))
;; context : 'module-top | 'expression
(define (classify-head head bindings initial-env phase context)
  (cond
    [(not (identifier? head))
     (values (head-ref 'opaque #f #f #f) '())]
    [else
     (define sym (stx-e head))
     (cond
       [(and (eq? context 'module-top) (memq sym protocol-heads))
        (values (head-ref 'protocol sym #f #f) '())]
       [else
        (define-values (mb mwhy) (lookup-binding head bindings phase 'macro))
        (cond
          [(eq? mwhy 'ambiguous)
           (values #f (list (head-diagnostic head "ambiguous macro head")))]
          [mb (values (head-ref 'macro sym mb #f) '())]
          [else
           (define initial-macro (initial-env-ref initial-env phase 'macro sym))
           (cond
             [initial-macro
              (values (head-ref (initial-binding-origin initial-macro) sym #f #f) '())]
             [else
              (define-values (vb vwhy) (lookup-binding head bindings phase 'value))
              (cond
                [(eq? vwhy 'ambiguous)
                 (values #f (list (head-diagnostic head "ambiguous value head")))]
                [vb (values (head-ref 'variable sym vb #f) '())]
                [else
                 (define initial-value (initial-env-ref initial-env phase 'value sym))
                 (cond
                   [(not initial-value)
                    (values (head-ref 'opaque sym #f #f) '())]
                   [(eq? (initial-binding-origin initial-value) 'core-form)
                    (values (head-ref 'core sym #f (initial-binding-payload initial-value)) '())]
                   [else
                    (values (head-ref (initial-binding-origin initial-value) sym #f #f) '())])])])])])]))

(define (head-ref->datum h)
  (list 'head
        (head-ref-kind h)
        (head-ref-symbol h)
        (and (head-ref-binding h)
             (binding-event->datum (head-ref-binding h)))
        (head-ref-tag h)))
