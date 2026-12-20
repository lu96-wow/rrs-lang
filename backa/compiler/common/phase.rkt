#lang racket/base

;; Named phases are symbols.
;;
;; There is deliberately no global phase order and no implicit `phase+1`.
;; A phase answers only "which phase does this binding live in?"; transitions
;; are explicit at the protocol form, e.g. `(for-phase syntax lib)`.
;;
;; `known-phases` is a name set, not an ordering.  It exists so that a typo
;; cannot silently create a new phase.

(provide phase-runtime
         phase-syntax
         phase-meta-syntax
         known-phases
         phase-name?
         phase=?)

(define phase-runtime 'runtime)
(define phase-syntax 'syntax)
(define phase-meta-syntax 'meta-syntax)

(define known-phases
  (list phase-runtime phase-syntax phase-meta-syntax))

(define (phase-name? x)
  (and (symbol? x) (memq x known-phases) #t))

(define (phase=? a b)
  (eq? a b))
