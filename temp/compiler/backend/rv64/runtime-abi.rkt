#lang racket/base

;; Runtime helper label/name contract.  Codegen must not hardcode helper names.
;; Stack overflow/underflow adapters live in backend/rt/emit.rkt; remaining
;; raw runtime helpers (arena allocation, mem*, trap) are rt-owned.  Scheme
;; GC/boundary helpers are not part of the rt runtime contract.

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
    (arena-alloc-slow . rt_arena_alloc_slow)))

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
