#lang racket/base

;; rt backend facade:
;;   typed AST -> LIR -> optimize -> liveness -> regalloc -> assign -> emit
;;             -> flat RV64 image.

(provide compile-rt-program
         compile-rt-program/interface
         compile-rt-program/asm
         compile-rt-program/located
         rt-program-interface)

(require racket/hash
         racket/vector
         "ir.rkt"
         "lower.rkt"
         "optimize.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "emit.rkt"
         "../rv64/image.rkt"
         "../../lang/rt/interface.rkt")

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

(define (global-section g)
  (define lit (lir-global-literal g))
  (if (and (exact-integer? lit) (not (zero? lit))) 'data 'bss))

(define (located->interface program located)
  (define frame-sizes
    (for/hash ([lf (in-vector (located-program-functions located))])
      (values (lir-function-name (located-function-function lf))
              (located-function-frame-size lf))))
  (define global-sections
    (for/hash ([g (in-vector (located-program-globals located))])
      (values (lir-global-name g) (global-section g))))
  (build-rt-interface program frame-sizes global-sections))

(define (rt-program-interface program)
  (located->interface program (compile-rt-program/located program)))

;; Returns (values flat-image rt-interface).
(define (compile-rt-program/interface program)
  (define located (compile-rt-program/located program))
  (define iface (located->interface program located))
  (values (rv64-image-bytes (emit-located-program located)) iface))

(define (compile-rt-program program)
  (rv64-image-bytes (compile-rt-program/asm program)))
