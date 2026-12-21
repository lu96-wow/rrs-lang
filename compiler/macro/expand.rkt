#lang racket/base

;; Expansion facade: generic expansion + phase-language expansion.

(provide (all-from-out "expand-basic.rkt")
         (all-from-out "phase-expand.rkt")
         (all-from-out "module-expand.rkt")
         expand)

(require "../common/api.rkt"
         "context.rkt"
         "expand-basic.rkt"
         "phase-expand.rkt"
         "module-expand.rkt")

(define (expand s ctx)
  (if (phase=? (ectx-phase ctx) phase-syntax)
      (expand-phase s ctx)
      (expand-generic s ctx)))
