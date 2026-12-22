#lang racket/base

;; Scheme backend facade: sc-program -> scheme Core IR -> RV64 image.

(provide compile-scheme-program
         compile-scheme-program/asm)

(require "lower.rkt"
         "emit.rkt"
         "../rv64/image.rkt")

(define (compile-scheme-program/asm program)
  (emit-scheme-program (lower-scheme-program program)))

(define (compile-scheme-program program)
  (rv64-image-bytes (compile-scheme-program/asm program)))
