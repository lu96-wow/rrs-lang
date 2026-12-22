#lang racket/base

;; rt backend facade:
;;   typed AST -> LIR -> optimize -> liveness -> regalloc -> assign -> emit
;;             -> flat RV64 image.

(provide compile-rt-program
         compile-rt-program/asm
         compile-rt-program/located)

(require racket/hash
         racket/vector
         "ir.rkt"
         "lower.rkt"
         "optimize.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "emit.rkt"
         "../rv64/image.rkt")

(define (compile-rt-program/located program)
  (define lir (lower-rt-program program))
  (define optimized (optimize-program lir))
  (define liveness-by-name
    (for/hash ([fn (in-vector (lir-program-functions optimized))])
      (values (lir-function-name fn) (analyze-liveness fn))))
  (define alloc-by-name
    (for/hash ([fn (in-vector (lir-program-functions optimized))])
      (define name (lir-function-name fn))
      (values name (allocate-registers fn (hash-ref liveness-by-name name)))))
  (assign-program optimized liveness-by-name alloc-by-name))

(define (compile-rt-program/asm program)
  (emit-located-program (compile-rt-program/located program)))

(define (compile-rt-program program)
  (rv64-image-bytes (compile-rt-program/asm program)))
