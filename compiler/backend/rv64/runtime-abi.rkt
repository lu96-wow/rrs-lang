#lang racket/base

;; Runtime helper label/name contract.  Codegen must not hardcode helper names.
;; TODO(B-06): only overflow currently has a trap path; underflow/new-segment,
;; alloc/GC and boundary helpers still need implementations.

(provide runtime-label
         runtime-label?
         runtime-labels
         stack-overflow-label
         stack-underflow-label
         boot-label
         halt-label)

(define runtime-labels
  '((boot . rt_boot)
    (halt . rt_halt)
    (stack-overflow . rt_stack_overflow)
    (stack-underflow . rt_stack_underflow)
    (alloc-slow . rt_alloc_slow)
    (gc-collect . rt_gc_collect)
    (boundary-call . rt_boundary_call)))

(define (runtime-label? x)
  (and (assq x runtime-labels) #t))

(define (runtime-label key)
  (define hit (assq key runtime-labels))
  (unless hit
    (raise-argument-error 'runtime-label "known runtime label key" key))
  (cdr hit))

(define (stack-overflow-label) (runtime-label 'stack-overflow))
(define (stack-underflow-label) (runtime-label 'stack-underflow))
(define (boot-label) (runtime-label 'boot))
(define (halt-label) (runtime-label 'halt))
