#lang racket/base

;; Backend orchestration facade:
;;   LIR -> verify -> optimize -> liveness -> regalloc -> assign -> materialize
;;       -> final verify -> emit -> interface/artifact -> image.

(provide compile-rt-lir-located
         compile-rt-lir-asm
         compile-rt-lir-image
         compile-rt-typed-located
         compile-rt-typed-asm
         compile-rt-typed-image
         compile-rt-typed-interface
         compile-rt-typed-artifact
         compile-rt-typed-all)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "../../lang/rt/interface.rkt"
         "ir.rkt"
         "verify.rkt"
         "optimize.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "materialize.rkt"
         "emit.rkt"
         "../rv64/image.rkt"
         "../rv64/artifact.rkt"
         "../rv64/link.rkt")

(define (raise-if-diags who diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(define (compile-rt-lir-located lir)
  (define-values (verified vdiags) (verify-lir-program lir))
  (raise-if-diags 'rt-verify vdiags)
  (define optimized (optimize-lir-program verified))
  (define-values (verified2 v2diags) (verify-lir-program optimized))
  (raise-if-diags 'rt-verify-optimized v2diags)
  (define lives
    (for/hash ([fn (in-vector (lir-program-functions verified2))])
      (values (lir-function-name fn) (analyze-liveness fn))))
  (define allocs
    (for/hash ([fn (in-vector (lir-program-functions verified2))])
      (define name (lir-function-name fn))
      (values name (allocate-registers fn (hash-ref lives name)))))
  (define-values (located ldiags)
    (verify-located-program (assign-program verified2 lives allocs)))
  (raise-if-diags 'rt-verify-located ldiags)
  located)

;; Materialize inline-asm spills and validate the final located LIR once.
(define (finalize-located located)
  (define-values (materialized mdiags)
    (materialize-located-program/raw located))
  (raise-if-diags 'rt-materialize mdiags)
  (define-values (final fdiags)
    (verify-located-program materialized #:final? #t))
  (raise-if-diags 'rt-verify-final fdiags)
  final)

(define (compile-located-asm located)
  (emit-located-program (finalize-located located)))

(define (compile-rt-lir-asm lir)
  (compile-located-asm (compile-rt-lir-located lir)))

(define (compile-rt-lir-image lir)
  (rv64-image-bytes (compile-rt-lir-asm lir)))

(define (compile-rt-typed-located typed declared)
  (define-values (storage sdiags) (compute-storage-plan typed declared))
  (raise-if-diags 'rt-storage sdiags)
  (define-values (lir ldiags) (lower-rt-program typed declared storage))
  (raise-if-diags 'rt-lower ldiags)
  (compile-rt-lir-located lir))

(define (compile-rt-typed-asm typed declared)
  (compile-located-asm (compile-rt-typed-located typed declared)))

(define (compile-rt-typed-image typed declared)
  (rv64-image-bytes (compile-rt-typed-asm typed declared)))

(define (compile-rt-typed-interface typed declared)
  (define located (compile-rt-typed-located typed declared))
  (build-rt-interface typed declared located))

;; One located-LIR pass shared by interface, artifact and whole-image outputs.
(define (compile-rt-typed-asm+interface typed declared)
  (define located (compile-rt-typed-located typed declared))
  (values (compile-located-asm located)
          (build-rt-interface typed declared located)))

(define (compile-rt-typed-artifact typed declared)
  (define-values (asm iface) (compile-rt-typed-asm+interface typed declared))
  (build-raw-artifact asm iface))

;; Compile frontend output through the entire backend exactly once and return
;; all public products plus the resolved source map.
(define (compile-rt-typed-all typed declared)
  (define-values (asm iface) (compile-rt-typed-asm+interface typed declared))
  (define artifact (build-raw-artifact asm iface))
  (define-values (image source-map)
    (link-raw-artifacts->image/source-map (list artifact)))
  (values image iface artifact source-map))
