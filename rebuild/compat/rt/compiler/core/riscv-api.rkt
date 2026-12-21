#lang racket/base

;; Single import point for the RISC-V backend under refs/.
;;
;; Our code must not require refs/... directly.  This file is the file-managed
;; interface between the compiler and the external backend.

(provide riscv-api-commit
         riscv-target
         riscv-compile
         riscv-run-core
         riscv-instruction-size
         riscv-instructions-size
         riscv-instruction-effect
         riscv-instruction-reads
         riscv-instruction-writes
         riscv-instruction-csr-reads
         riscv-instruction-csr-writes
         (all-from-out "../../../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         (all-from-out "../../../../../refs/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/main.rkt"))

(require "../../../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "../../../../../refs/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/main.rkt")

(define riscv-api-commit "0a8816018c6f242cdc6465b79128e4735b1ee1b0")
(define riscv-target target-rv64-base)

(define (riscv-compile seeds)
  (compile riscv-target seeds core-flow))

(define (riscv-run-core seeds)
  (run-flow riscv-target 'core seeds))

(define (riscv-instruction-size insn)
  (instruction-size insn #:word-size 'rv64))

(define (riscv-instructions-size insns)
  (instructions-size insns #:word-size 'rv64))

(define (riscv-instruction-effect insn)
  (instruction-effect insn
                      #:extensions (target-extensions riscv-target)
                      #:xlen 'rv64))

(define (riscv-instruction-reads insn)
  (instruction-read-registers insn
                              #:extensions (target-extensions riscv-target)
                              #:xlen 'rv64))

(define (riscv-instruction-writes insn)
  (instruction-write-registers insn
                               #:extensions (target-extensions riscv-target)
                               #:xlen 'rv64))

(define (riscv-instruction-csr-reads insn)
  (instruction-csr-reads insn
                         #:extensions (target-extensions riscv-target)
                         #:xlen 'rv64))

(define (riscv-instruction-csr-writes insn)
  (instruction-csr-writes insn
                          #:extensions (target-extensions riscv-target)
                          #:xlen 'rv64))
