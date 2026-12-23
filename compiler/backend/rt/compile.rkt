#lang racket/base

;; Backend orchestration facade:
;;   LIR -> verify -> liveness -> regalloc -> assign -> materialize -> emit -> image.

(provide compile-rt-lir-located
         compile-rt-lir-asm
         compile-rt-lir-image
         compile-rt-typed-located
         compile-rt-typed-asm
         compile-rt-typed-image)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "ir.rkt"
         "verify.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "materialize.rkt"
         "emit.rkt"
         "../rv64/image.rkt")

(define (raise-if-diags who diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(define (compile-rt-lir-located lir)
  (define-values (verified vdiags) (verify-lir-program lir))
  (raise-if-diags 'rt-verify vdiags)
  (define lives
    (for/hash ([fn (in-vector (lir-program-functions verified))])
      (values (lir-function-name fn) (analyze-liveness fn))))
  (define allocs
    (for/hash ([fn (in-vector (lir-program-functions verified))])
      (define name (lir-function-name fn))
      (values name (allocate-registers fn (hash-ref lives name)))))
  (assign-program verified lives allocs))

(define (compile-rt-lir-asm lir)
  (define located (compile-rt-lir-located lir))
  (define materialized (materialize-located-program located))
  (emit-located-program materialized))

(define (compile-rt-lir-image lir)
  (rv64-image-bytes (compile-rt-lir-asm lir)))

(define (compile-rt-typed-located typed declared)
  (define-values (storage sdiags) (compute-storage-plan typed declared))
  (raise-if-diags 'rt-storage sdiags)
  (define-values (lir ldiags) (lower-rt-program typed declared storage))
  (raise-if-diags 'rt-lower ldiags)
  (compile-rt-lir-located lir))

(define (compile-rt-typed-asm typed declared)
  (define located (compile-rt-typed-located typed declared))
  (emit-located-program (materialize-located-program located)))

(define (compile-rt-typed-image typed declared)
  (rv64-image-bytes (compile-rt-typed-asm typed declared)))
