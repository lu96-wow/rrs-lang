#lang racket/base

;; Local RISC-V interface: compile, instruction reads/writes, instruction size.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/core/riscv-api.rkt")

(check-equal? (riscv-instruction-size '(add x8 x9 x10)) 4)
(check-equal? (riscv-instruction-size '(li x8 2048)) 8)
(check-equal? (riscv-instruction-size '(la-pcrel x8 (data table))) 8)

(check-equal? (riscv-instruction-reads '(add x8 x9 x10)) '(x9 x10))
(check-equal? (riscv-instruction-writes '(add x8 x9 x10)) '(x8))

(check-equal? (riscv-instruction-reads '(sd 8 x27 x8)) '(x27 x8))
(check-equal? (riscv-instruction-writes '(sd 8 x27 x8)) '())

(check-equal? (riscv-instruction-reads '(beq (L) x8 x9)) '(x8 x9))
(check-equal? (riscv-instruction-writes '(beq (L) x8 x9)) '())

(check-equal? (riscv-instruction-reads '(ecall)) '())
(check-equal? (riscv-instruction-writes '(ecall)) '())

(check-true (string? riscv-api-commit))

(printf "tests/core/riscv-interface: ok\n")
