#lang racket/base

;; Adapter to the reference RISC-V instruction-effects library
;; (refs/.../riscv-compiler/tools/instruction-effects).
;;
;; The reference tool is the single source of truth for "which registers/CSR
;; operands does a native instruction read or write", including implicit
;; effects (CSR conditions, AMO/LR/SC, compressed aliases, etc.).  This module
;; fixes the target extension set to the same rv64 profile used by the image
;; backend and exposes a small facade so the rt backend does not depend on the
;; reference tool's internal layout.

(provide rv64-asm-instruction-effect
         rv64-asm-resolve-native
         rv64-asm-physical-register?
         rv64-asm-recognized-destination-token?
         rv64-asm-recognized-source-token?)

(require "../../../refs/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/main.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define rv64-asm-extensions (target-extensions target-rv64-base))

(define rv64-asm-context
  (make-context #:extensions rv64-asm-extensions #:xlen 'rv64))

;; Returns the pure-data representation documented by instruction-effects:
;;   ((reads  (gpr ...) (fpr ...) (vector ...) (csr ...))
;;    (writes (gpr ...) (fpr ...) (vector ...) (csr ...)))
(define (rv64-asm-instruction-effect insn)
  (instruction-effect insn
                      #:extensions rv64-asm-extensions
                      #:xlen 'rv64))

;; Resolve a native instruction to its bound operand tokens.  Unbound forms
;; (fence/fence.tso/fence.i/c.nop) return an empty token list; pseudo forms are
;; rejected here because the rt backend only allows the explicit subset it
;; handles itself.
(define (rv64-asm-resolve-native insn)
  (define resolved
    (form->resolved rv64-asm-context (insn->form insn)))
  (unless (eq? (resolved-kind resolved) 'native)
    (error 'rv64-asm-resolve-native
           "pseudo asm form is not supported here: ~e" insn))
  (if (resolved-operands-bound? resolved)
      (resolved-tokens resolved)
      '()))

(define (rv64-asm-physical-register? x)
  (and (symbol? x) (physical-register? x) #t))

(define (rv64-asm-recognized-destination-token? token)
  (recognized-destination-token? token))

(define (rv64-asm-recognized-source-token? token)
  (recognized-source-token? token))
