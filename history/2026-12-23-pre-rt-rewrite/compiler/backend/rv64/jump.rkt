#lang racket/base

;; Explicit control-transfer forms for the RV64 backend.
;;
;; The external riscv-compiler deliberately does NOT relax short branches or
;; jumps.  The backend therefore emits explicit long forms:
;;   - conditional branch: (branch-jal cond rs1 rs2 target)  -- 8 bytes
;;   - unconditional jump: (jump-auipc-jalr x0 scratch target) -- 8 bytes
;; Both cover the full current code-segment/image range.

(provide branch-form
         jump-form
         label-chain)

(require "target.rkt")

(define (label-chain target)
  (cond
    [(list? target) target]
    [else (list target)]))

(define (branch-form condition rs1 rs2 target)
  (list 'branch-jal condition rs1 rs2 (label-chain target)))

;; scratch must not be zero; default R-t0 is caller-clobbered scratch and dead
;; at every backend jump site.
(define (jump-form target [scratch R-t0])
  (list 'jump-auipc-jalr R-zero scratch (label-chain target)))
