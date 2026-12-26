#lang racket/base

;; Logical RV64 control-transfer forms + numeric range/expansion helpers.
;;
;; Emitters express control flow logically:
;;   - conditional branch: (branch-form cond rs1 rs2 target) -> native short
;;     B-type form (cond target rs1 rs2), initially 4 bytes (range ±4 KiB);
;;   - unconditional jump: (jump-form target) -> short (jal zero target),
;;     initially 4 bytes (range ±1 MiB).
;;
;; The shared rv64 relaxation pass (relax.rkt) promotes symbolic forms based on
;; actual layout:
;;   B-type ±4 KiB -> branch-jal ±1 MiB -> branch-auipc-jalr ±2 GiB
;;   jal x0 ±1 MiB -> jump-auipc-jalr ±2 GiB
;; and reports an error beyond ±2 GiB.  Emitters emit short forms into pcode;
;; pre-RA relaxation creates an ordinary short-lived pvreg scratch that normal
;; register allocation colors.
;;
;; Numeric helpers below are pure helpers for known offsets / tests; far forms
;; require an explicit scratch register.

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
(define (jump-instructions offset [scratch #f])
  (cond
    [(fits-jal? offset)
     (jump-jal 'x0 offset)]
    [(fits-auipc-pair? offset 'rv64)
     (unless scratch
       (error 'rv64-jump "far jump expansion requires an explicit scratch register"))
     (jump-auipc-jalr 'x0 offset
                      #:scratch (list scratch)
                      #:word-size 'rv64)]
    [else
     (unless scratch
       (error 'rv64-jump "far jump expansion requires an explicit scratch register"))
     (jump-pcrel-far 'x0 offset
                     #:scratch (list scratch)
                     #:word-size 'rv64)]))

;; Concrete native-order conditional branch sequence for a known numeric
;; PC-relative offset.  riscv-help emits branch instructions in
;; (mnemonic rs1 rs2 offset) order; convert the branch item(s) to native
;; (mnemonic offset rs1 rs2) order while leaving jump-jal / jump-auipc-jalr
;; output (already native) unchanged.
(define (branch-instructions condition rs1 rs2 offset
                              [scratch #f])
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
  ;; Validate the condition mnemonic through riscv-help's B-type branch API,
  ;; then emit the logical short native branch.  Relaxation owns promotion.
  (branch-b condition rs1 rs2 0)
  (list condition (label-chain target) rs1 rs2))

(define (jump-form target)
  ;; Logical unconditional jump: short jal x0.  Relaxation owns promotion and
  ;; scratch selection; no caller-provided scratch is accepted.
  (list 'jal R-zero (label-chain target)))
