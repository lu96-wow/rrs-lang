#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

;; Backend integration with the reference RISC-V tools:
;;   - instruction-effects: inline asm register/CSR/memory/trap analysis
;;   - riscv-help: jump/branch range checks and numeric expansion helpers

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../lang/rt/diagnostic.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/asm-analysis.rkt"
         "../../backend/rv64/jump.rkt"
         "../../backend/rv64/target.rkt")

(define (asm-desc binds effects instrs)
  (lir-asm-descriptor (list->vector binds)
                      #()
                      effects
                      (list->vector instrs)))

(define (analyze-ok desc)
  (define-values (out diags)
    (run-rt-pass (lambda () (analyze-asm-desc desc))))
  (unless out
    (error 'test "unexpected asm analysis diagnostics: ~s"
           (map diagnostic-msg diags)))
  out)

(define (analyze-fail desc)
  (define-values (out diags)
    (run-rt-pass (lambda () (analyze-asm-desc desc))))
  (check-false out)
  (check-true (pair? diags))
  (map diagnostic-msg diags))

;; ---------------------------------------------------------------------------
;; instruction-effects integration

;; AMO reads operands and writes rd; memory read/write is classified.
(define amo-facts
  (analyze-ok
   (asm-desc
    (list (lir-asm-out (lir-vreg 0) 'wd 'b64)
          (lir-asm-in (lir-vreg 1) 'addr 'b64)
          (lir-asm-in (lir-vreg 2) 'src 'b64))
    '(memory-read memory-write)
    (list (lir-asm-instr 'amoadd.d.aqrl #(wd addr src) #f)))))
(check-equal? (asm-facts-uses amo-facts) '(1 2))
(check-equal? (asm-facts-defs amo-facts) '(0))
(check-not-false (memq 'memory-read (asm-facts-effects amo-facts)))
(check-not-false (memq 'memory-write (asm-facts-effects amo-facts)))

;; CSR read/write is reference-driven: csrrs with rs1=x0 only reads the CSR
;; (no conditional CSR write), while csrrs with a bound rs1 does both.
(define csr-read-only
  (analyze-ok
   (asm-desc
    (list (lir-asm-out (lir-vreg 0) 'dst 'b64))
    '(csr-read)
    (list (lir-asm-instr 'csrrs #(dst zero mstatus) #f)))))
(check-not-false (memq 'csr-read (asm-facts-effects csr-read-only)))
(check-false (memq 'csr-write (asm-facts-effects csr-read-only)))

(define csr-rw
  (analyze-ok
   (asm-desc
    (list (lir-asm-inout (lir-vreg 0) 'x 'b64))
    '(csr-read csr-write)
    (list (lir-asm-instr 'csrrs #(x x mstatus) #f)))))
(check-equal? (asm-facts-uses csr-rw) '(0))
(check-equal? (asm-facts-defs csr-rw) '(0))
(check-not-false (memq 'csr-read (asm-facts-effects csr-rw)))
(check-not-false (memq 'csr-write (asm-facts-effects csr-rw)))

;; Structured load/store spellings map to native instructions for analysis.
(define structured-mem
  (analyze-ok
   (asm-desc
    (list (lir-asm-in (lir-vreg 0) 'p 'b64)
          (lir-asm-out (lir-vreg 1) 'v 'b64))
    '(memory-read memory-write)
    (list (lir-asm-instr 'load #(8 p 0 v) #f)
          (lir-asm-instr 'store #(8 p 8 v) #f)))))
(check-equal? (asm-facts-uses structured-mem) '(0))
(check-equal? (asm-facts-defs structured-mem) '(1))
(check-not-false (memq 'memory-read (asm-facts-effects structured-mem)))
(check-not-false (memq 'memory-write (asm-facts-effects structured-mem)))

;; Fence contributes memory effects; ecall/ebreak contribute trap.
(define fence-trap
  (analyze-ok
   (asm-desc '()
             '(memory-read memory-write trap)
             (list (lir-asm-instr 'fence #() #f)
                   (lir-asm-instr 'ecall #() #f)))))
(check-not-false (memq 'trap (asm-facts-effects fence-trap)))

;; Effect coverage and shape/direction checks still apply.
(check-true
 (pair? (analyze-fail
         (asm-desc '() '()
                   (list (lir-asm-instr 'lb #(dst p 0) #f))))))
(check-true
 (pair? (analyze-fail
         (asm-desc '() '()
                   (list (lir-asm-instr 'jal #(x0 4) #f))))))
(check-true
 (pair? (analyze-fail
         (asm-desc '() '()
                   (list (lir-asm-instr 'add #(x5 x5 x5) #f))))))

;; Historical R-type immediate form remains accepted for analysis but the
;; immediate is not treated as a physical x-register.
(define rtype-imm
  (analyze-ok
   (asm-desc
    (list (lir-asm-in (lir-vreg 0) 'a 'b64)
          (lir-asm-out (lir-vreg 1) 'b 'b64))
    '()
    (list (lir-asm-instr 'add #(b a 1) #f)))))
(check-equal? (asm-facts-uses rtype-imm) '(0))
(check-equal? (asm-facts-defs rtype-imm) '(1))

;; ---------------------------------------------------------------------------
;; riscv-help / jump adapter integration

(check-true (rv64-fits-s12? -2048))
(check-true (rv64-fits-s12? 2047))
(check-false (rv64-fits-s12? -2049))
(check-false (rv64-fits-s12? 2048))

;; Emitters express logical short forms; relaxation owns medium/long forms.
(check-equal? (branch-form 'beq 't0 't1 '(target))
              '(beq (target) t0 t1))
(check-equal? (jump-form '(target))
              '(jal zero (target)))
(check-exn exn:fail?
           (lambda () (jump-form '(target) R-zero)))

;; Numeric helpers delegate to riscv-help and produce native operand order.
;; Their default scratch is the target's reserved relax register, never t0.
(check-equal? (jump-instructions 8) '((jal x0 8)))
(check-equal? (branch-instructions 'beq 'x5 'x6 8)
              '((beq 8 x5 x6)))

(define far-branch (branch-instructions 'beq 'x5 'x6 2000000))
(check-equal? (length far-branch) 3)
(check-equal? (car (car far-branch)) 'bne)
(check-equal? (cadr (car far-branch)) 12) ; inverse branch skip over 12-byte jump
(check-equal? (car (cadr far-branch)) 'auipc)
(check-equal? (cadr (cadr far-branch))
              (rv64-relax-scratch-register))
(check-equal? (car (caddr far-branch)) 'jalr)

(printf "tests/backend/rt-riscv-backend-integration: ok\n")
