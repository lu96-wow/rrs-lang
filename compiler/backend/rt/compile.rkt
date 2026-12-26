#lang racket/base

;; Backend orchestration facade:
;;   LIR -> verify -> optimize -> pre-RA layout/relax/home allocation
;;       -> lower -> emit data/interface/artifact -> image.
;;
;; All rt asm/image/interface/artifact paths use the pre-RA layout/relax
;; pipeline.

(provide compile-rt-lir-asm
         compile-rt-lir-image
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
         "../rv64-prelayout/rt-compile.rkt"
         "../rv64-prelayout/image.rkt"
         "../rv64/artifact.rkt"
         "../rv64/link.rkt")

(define (raise-if-diags who diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(define (prepare-lir lir)
  (define-values (verified vdiags) (verify-lir-program lir))
  (raise-if-diags 'rt-verify vdiags)
  (define optimized (optimize-lir-program verified))
  (define-values (verified2 v2diags) (verify-lir-program optimized))
  (raise-if-diags 'rt-verify-optimized v2diags)
  verified2)

(define (compile-rt-lir-asm lir)
  ;; Pre-RA layout + relaxation + home allocation + lowering, then data emit.
  (compile-rt-lir-prelayout-asm (prepare-lir lir)))

(define (compile-rt-lir-image lir)
  (prelayout-image-bytes (compile-rt-lir-asm lir)))

(define (compile-rt-typed-lir typed declared)
  (define-values (storage sdiags) (compute-storage-plan typed declared))
  (raise-if-diags 'rt-storage sdiags)
  (define-values (lir ldiags) (lower-rt-program typed declared storage))
  (raise-if-diags 'rt-lower ldiags)
  lir)

(define (compile-rt-typed-prelayout-result typed declared)
  (define lir (prepare-lir (compile-rt-typed-lir typed declared)))
  (compile-rt-lir-prelayout-result lir))

(define (compile-rt-typed-asm+interface typed declared)
  (define-values (asm metadata _allocs)
    (compile-rt-typed-prelayout-result typed declared))
  (values asm
          (build-rt-interface typed declared
                              (rt-prelayout-metadata-frame-layouts metadata)
                              (rt-prelayout-metadata-globals metadata))))

(define (compile-rt-typed-asm typed declared)
  (define-values (asm _iface) (compile-rt-typed-asm+interface typed declared))
  asm)

(define (compile-rt-typed-image typed declared)
  (prelayout-image-bytes (compile-rt-typed-asm typed declared)))

(define (compile-rt-typed-interface typed declared)
  (define-values (_asm iface) (compile-rt-typed-asm+interface typed declared))
  iface)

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
