#lang racket/base

;; Explicit long control-transfer forms for the RV64 backend.
;;
;; The external riscv-compiler does not auto-relax short branches/jumps.
;; We therefore emit fixed long forms:
;;   - conditional branch: (branch-jal cond rs1 rs2 target)
;;   - unconditional jump: (jump-auipc-jalr x0 scratch target)
;;
;; Symbolic forms stay label-based until the external layout/encode pass
;; resolves offsets.  For known numeric offsets (future relaxation / helper
;; code), the numeric helpers below delegate to refs/.../riscv-help so branch
;; and jump selection/range checking uses the reference implementation instead
;; of a second local table.

(provide branch-form
         jump-form
         label-chain
         rv64-fits-s12?
         jump-instructions
         branch-instructions)

(require "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-help/main.rkt")

(define (label-chain target)
  (cond
    [(list? target) target]
    [else (list target)]))

(define (rv64-fits-s12? n)
  (fits-s12? n))

;; Concrete native-order jump sequence for a known numeric PC-relative offset.
;; The returned instructions use riscv-compiler's native operand order.
(define (jump-instructions offset [scratch R-t0])
  (cond
    [(fits-jal? offset)
     (jump-jal 'x0 offset)]
    [(fits-auipc-pair? offset 'rv64)
     (jump-auipc-jalr 'x0 offset
                      #:scratch (list scratch)
                      #:word-size 'rv64)]
    [else
     (jump-pcrel-far 'x0 offset
                     #:scratch (list scratch)
                     #:word-size 'rv64)]))

;; Concrete native-order conditional branch sequence for a known numeric
;; PC-relative offset.  riscv-help emits branch instructions in
;; (mnemonic rs1 rs2 offset) order; convert the branch item(s) to native
;; (mnemonic offset rs1 rs2) order while leaving jump-jal / jump-auipc-jalr
;; output (already native) unchanged.
(define (branch-instructions condition rs1 rs2 offset [scratch R-t0])
  (cond
    [(fits-branch? offset)
     (for/list ([ins (in-list (branch-b condition rs1 rs2 offset))])
       (list (car ins) (cadddr ins) (cadr ins) (caddr ins)))]
    [else
     (define insns
       (branch-long condition rs1 rs2 offset
                    (lambda (jump-offset)
                      (jump-instructions jump-offset scratch))))
     (define first (car insns))
     (cons (list (car first) (cadddr first) (cadr first) (caddr first))
           (cdr insns))]))

(define (branch-form condition rs1 rs2 target)
  ;; Validate the condition mnemonic through riscv-help's B-type branch API;
  ;; the symbolic form itself is expanded by the external riscv-compiler.
  (branch-b condition rs1 rs2 0)
  (list 'branch-jal condition rs1 rs2 (label-chain target)))

(define (jump-form target [scratch R-t0])
  ;; Validate the scratch/base structural constraints using the same rules as
  ;; riscv-help's auipc+jalr expansion (non-zero scratch; x0 link).
  (jump-auipc-jalr 'x0 0 #:scratch (list scratch) #:word-size 'rv64)
  (list 'jump-auipc-jalr R-zero scratch (label-chain target)))
