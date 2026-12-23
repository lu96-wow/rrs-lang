#lang racket/base

;; Runtime helper label/name contract for the raw rt backend.
;; Codegen and tests must obtain helper labels from here.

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
    (memcpy . rt_memcpy)
    (memmove . rt_memmove)
    (memset . rt_memset)
    (trap . rt_trap)
    (arena-alloc . rt_arena_alloc)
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
