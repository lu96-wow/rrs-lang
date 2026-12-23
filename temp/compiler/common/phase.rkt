#lang racket/base

;; Named phases are symbols.  There is no implicit integer phase tower or
;; global ordering; transitions are explicit at protocol forms.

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
