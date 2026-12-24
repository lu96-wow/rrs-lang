#lang racket/base

;; Scheme backend facade (S2 + srt):
;;   sc-program -> Core IR -> scheme LIR
;;   scheme LIR -> optimize -> liveness -> regalloc -> assign -> emit
;;   scheme asm + srt artifact -> merged flat image.

(provide compile-scheme-program
         compile-scheme-program/asm
         compile-scheme-program/located)

(require racket/vector
         "lower.rkt"
         "lower-lir.rkt"
         "../../srt/compile.rkt"
         "lir.rkt"
         "optimize.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "emit.rkt"
         "../rv64/image.rkt")

(define (compile-scheme-program/located program)
  (define core (lower-scheme-program program))
  (define lir (lower-scheme-lir-program core))
  (define optimized (optimize-scheme-program lir))
  (define liveness-by-id
    (for/hash ([fn (in-vector (sl-program-functions optimized))])
      (values (sl-function-id fn) (analyze-liveness fn))))
  (define alloc-by-id
    (for/hash ([fn (in-vector (sl-program-functions optimized))])
      (define id (sl-function-id fn))
      (values id (allocate-registers fn (hash-ref liveness-by-id id)))))
  (assign-program optimized liveness-by-id alloc-by-id))

(define (compile-scheme-program/asm program)
  (define bundle (load-srt-bundle))
  (define scheme-asm (emit-scheme-program
                      (compile-scheme-program/located program)))
  (merge-srt-asm scheme-asm bundle))

(define (compile-scheme-program program)
  (rv64-image-bytes (compile-scheme-program/asm program)))
