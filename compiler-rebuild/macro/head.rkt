#lang racket/base

;; Head classification for the module walker.
;;
;; The rule is fixed in spec/head.rkt and this file mirrors it on top of the
;; current scope tables:
;;
;;   - module protocol forms are reserved SPELLINGS at module top level
;;     (require / provide / replace / layout-bind / bind-rt-entry, 12 §2);
;;   - every other head is resolved as a BINDING.  Core forms live in the
;;     explicit initial env, so a local definition shadows `begin` / `if` /
;;     `#%define-values` the same way it shadows anything else.
;;
;; `opaque` is not an error: the front end has no binding for this head, which
;; is the normal state of a language form (define-var, struct, asm, ...).

(provide (struct-out head-ref)
         protocol-heads
         classify-head)

(require "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "initial-env.rkt")

(define protocol-heads
  '(require provide replace layout-bind bind-rt-entry))

(struct head-ref (kind symbol binding tag) #:transparent)
;; kind    : protocol | macro | core | variable | primitive | opaque
;; binding : the resolved binding for macro/variable/core/primitive
;; tag     : core-form tag for kind = core

;; classify-head : identifier-stx x ectx [context] -> head-ref
;; context : 'module-top | 'expression
(define (classify-head head ctx [context 'module-top])
  (unless (identifier? head)
    (raise-argument-error 'classify-head "identifier?" head))
  (define sym (stx-e head))
  (define phase (ectx-phase ctx))
  (define lookup (initial-lookup (ectx-env ctx)))

  (define (resolve-space space)
    (resolve head phase space lookup))

  (cond
    [(and (eq? context 'module-top) (memq sym protocol-heads))
     (head-ref 'protocol sym #f #f)]
    [else
     (define mb (resolve-space 'macro))
     (cond
       [(eq? mb 'ambiguous)
        (raise-syntax-error 'expand "ambiguous macro head" head)]
       [(transformer-binding? mb) (head-ref 'macro sym mb #f)]
       [else
        (define vb (resolve-space 'value))
        (cond
          [(eq? vb 'ambiguous)
           (raise-syntax-error 'expand "ambiguous value head" head)]
          [(core-form-binding? vb)
           (head-ref 'core sym vb (binding-payload vb))]
          [(primitive-binding? vb) (head-ref 'primitive sym vb #f)]
          [vb (head-ref 'variable sym vb #f)]
          [else (head-ref 'opaque sym #f #f)])])]))
