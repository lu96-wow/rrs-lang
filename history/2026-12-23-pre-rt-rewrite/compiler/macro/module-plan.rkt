#lang racket/base

;; Explicit per-form plan produced by the module environment pass and consumed
;; by the module body pass.  This replaces identity-keyed side tables: no phase
;; of expansion depends on `eq?` identity of syntax objects.

(provide (struct-out form-plan)
         plan-skip
         plan-emit
         plan-walk
         plan-begin
         plan-replace)

(struct form-plan (kind form inner children) #:transparent)

(define (plan-skip)
  (form-plan 'skip #f #f '()))

(define (plan-emit form)
  (form-plan 'emit form #f '()))

(define (plan-walk form)
  (form-plan 'walk form #f '()))

(define (plan-begin form children)
  (form-plan 'begin form #f children))

(define (plan-replace form inner-plan)
  (form-plan 'replace form inner-plan '()))
