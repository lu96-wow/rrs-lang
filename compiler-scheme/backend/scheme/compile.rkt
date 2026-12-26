#lang racket/base

;; Scheme backend facade (S2 + srt):
;;   sc-program -> Core IR -> scheme LIR
;;   scheme LIR -> optimize -> pre-RA layout/relax/home allocation -> lower
;;   scheme asm + renamed srt pcode -> merged flat image.

(provide compile-scheme-program
         compile-scheme-program/asm)

(require "lower.rkt"
         "lower-lir.rkt"
         "lir.rkt"
         "optimize.rkt"
         "pre-compile.rkt"
         "../../../compiler/backend/rv64-prelayout/image.rkt")

(define (compile-scheme-program/asm program)
  (define core (lower-scheme-program program))
  (define lir (lower-scheme-lir-program core))
  (define optimized (optimize-scheme-program lir))
  (compile-scheme-prelayout-asm optimized))

(define (compile-scheme-program program)
  (prelayout-image-bytes (compile-scheme-program/asm program)))
