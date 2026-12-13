#lang racket/base

;; Expansion facade: generic macro expansion, phase-language expansion, module
;; expansion.  The actual implementations live in dedicated files.

(provide (all-from-out "expand-basic.rkt")
         (all-from-out "phase-expand.rkt")
         (all-from-out "module-expand.rkt")
         expand)

(require "expand-basic.rkt"
         "phase-expand.rkt"
         "module-expand.rkt"
         "context.rkt")

(define (expand s ctx)
  (if (phase=? (ectx-phase ctx) phase-syntax)
      (expand-phase s ctx)
      (expand-generic s ctx)))
