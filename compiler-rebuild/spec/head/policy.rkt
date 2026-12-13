#lang racket/base

;; spec/policy.rkt — the expansion policy is data.
;;
;; Decision (a), taken deliberately for simplicity:
;;
;;   Macro positions are ALL positions except the subtrees of the datum
;;   barriers.  `quote` and `quote-syntax` are the only barriers.  A language
;;   form that has datum positions must quote them itself.
;;
;; Consequences, accepted:
;;   - a macro name used inside a non-quoted datum position of a language form
;;     is expanded; language authors protect data with quote/quote-syntax;
;;   - module bindings can shadow macros (head classification is binding-based,
;;     see head.rkt); only the module protocol forms are reserved spellings;
;;   - because language built-in macros are ordinary macro bindings, they can
;;     later move to an explicit module that the language reader requires.
;;
;; The barrier set lives in one value, so changing the policy is a data change
;; and every position is still printable / single-step testable.

(provide (struct-out expansion-policy)
         default-policy
         datum-barrier?
         walk-children?
         expansion-policy->datum)

(require "head.rkt")

(struct expansion-policy (datum-barriers) #:transparent)
;; datum-barriers : (listof core-form-tag)

(define default-policy
  (expansion-policy '(quote quote-syntax)))

(define (datum-barrier? policy tag)
  (and tag (memq tag (expansion-policy-datum-barriers policy)) #t))

;; Should the generic expander descend into this form's children?
;; `head-ref` is the classification of the form's head, or #f for a non-pair.
;;
;; Protocol forms are consumed by the module walker, not by the generic
;; expander, so they never reach this predicate.
(define (walk-children? policy head-ref)
  (cond
    [(not head-ref) #t]
    [(and (eq? (head-ref-kind head-ref) 'core)
          (datum-barrier? policy (head-ref-tag head-ref)))
     #f]
    [else #t]))

(define (expansion-policy->datum policy)
  (list 'expansion-policy (expansion-policy-datum-barriers policy)))
