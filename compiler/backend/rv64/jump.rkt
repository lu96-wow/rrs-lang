#lang racket/base

;; Explicit long control-transfer forms for the RV64 backend.
;;
;; The external riscv-compiler does not auto-relax short branches/jumps.
;; We therefore emit fixed long forms:
;;   - conditional branch: (branch-jal cond rs1 rs2 target)
;;   - unconditional jump: (jump-auipc-jalr x0 scratch target)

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

(define (jump-form target [scratch R-t0])
  (list 'jump-auipc-jalr R-zero scratch (label-chain target)))
