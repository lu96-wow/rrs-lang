#lang racket/base

;; Scheme backend facade (S2 + scheme-runtime):
;;   sc-program -> Core IR -> scheme LIR
;;   builtin scheme-runtime -> raw LIR
;;   combined LIR -> optimize -> liveness -> regalloc -> assign -> emit -> image.

(provide compile-scheme-program
         compile-scheme-program/asm
         compile-scheme-program/located)

(require racket/vector
         "lower.rkt"
         "lower-lir.rkt"
         "runtime-lower.rkt"
         "runtime-program.rkt"
         "lir.rkt"
         "optimize.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "assign.rkt"
         "emit.rkt"
         "../rv64/image.rkt")

(define (merge-lir base rt-lowered)
  (define rt-fns (lowered-runtime-program-functions rt-lowered))
  (define rt-globals (lowered-runtime-program-raw-globals rt-lowered))
  (define existing
    (for/hash ([f (in-vector (sl-program-functions base))])
      (values (sl-function-id f) #t)))
  (for ([f (in-vector rt-fns)])
    (when (hash-has-key? existing (sl-function-id f))
      (error 'compile-scheme-program
             "runtime function label collides with scheme function ~a"
             (sl-function-id f))))
  (for ([g (in-vector rt-globals)])
    (when (hash-has-key? existing g)
      (error 'compile-scheme-program
             "runtime global label collides with scheme function ~a" g)))
  (sl-program (sl-program-entry-global base)
              (sl-program-start-fn base)
              (vector-append (sl-program-functions base) rt-fns)
              (sl-program-globals base)
              (sl-program-constants base)
              (sl-program-modules base)
              (vector-append (sl-program-runtime-globals base) rt-globals)))

(define (compile-scheme-program/located program [extra-runtime-program #f])
  (define core (lower-scheme-program program))
  (define lir0 (lower-scheme-lir-program core))
  (define rt-program
    (combine-scheme-runtime-programs (load-builtin-scheme-runtime-program)
                                     extra-runtime-program))
  (define rt-lowered (lower-scheme-runtime-program rt-program))
  (define lir (merge-lir lir0 rt-lowered))
  (define optimized (optimize-scheme-program lir))
  (define liveness-by-id
    (for/hash ([fn (in-vector (sl-program-functions optimized))])
      (values (sl-function-id fn) (analyze-liveness fn))))
  (define alloc-by-id
    (for/hash ([fn (in-vector (sl-program-functions optimized))])
      (define id (sl-function-id fn))
      (values id (allocate-registers fn (hash-ref liveness-by-id id)))))
  (assign-program optimized liveness-by-id alloc-by-id))

(define (compile-scheme-program/asm program [extra-runtime-program #f])
  (emit-scheme-program (compile-scheme-program/located program
                                                      extra-runtime-program)))

(define (compile-scheme-program program [extra-runtime-program #f])
  (rv64-image-bytes (compile-scheme-program/asm program
                                               extra-runtime-program)))
