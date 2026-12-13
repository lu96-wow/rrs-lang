#lang racket/base

;; Pure helpers for the module macro environment.
;;
;; No mutable state here: identity keys, definition conversion, and source
;; origin classification.

(provide macro-binding->macro-def
         macro-def-key
         macro-binding-key
         kind->phase/space
         syntax-origin)

(require "../common/api.rkt"
         "model.rkt")

(define (macro-binding->macro-def b)
  (macro-def (macro-binding-kind b)
             (macro-binding-phase b)
             (macro-binding-hname b)
             (macro-binding-name b)
             (macro-binding-scope-ids b)
             (macro-binding-form-index b)
             (macro-binding-origin b)))

(define (entry-key kind phase name form-index scopes)
  (list kind phase name form-index scopes))

(define (macro-def-key d)
  (entry-key (macro-def-kind d) (macro-def-phase d) (macro-def-name d)
             (macro-def-form-index d) (macro-def-scope-ids d)))

(define (macro-binding-key e)
  (entry-key (macro-binding-kind e) (macro-binding-phase e)
             (macro-binding-name e) (macro-binding-form-index e)
             (macro-binding-scope-ids e)))

(define (kind->phase/space kind)
  (case kind
    [(transformer) (values phase-runtime 'macro)]
    [(phase1-value) (values phase-syntax 'value)]
    [else (error 'module-expand "unknown macro kind: ~a" kind)]))

(define (syntax-origin h)
  (if (stx-property h 'origin) 'macro 'source))
