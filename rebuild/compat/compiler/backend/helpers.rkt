#lang racket/base

;; rt world runtime helper labels emitted with each rt module.

(provide rt-runtime-helpers)

(require racket/list
         "../core/asm.rkt"
         "../core/registers.rkt")

(define (char-insns ch)
  (list (asm-insn 'li 'x30 ch)
        (asm-insn 'sb 'x30 'x31 0)))

(define (rt-runtime-helpers _profile)
  (append
   (list
    (asm-label 'underflow_entry)
    (asm-insn 'ld 'x30 abi-seg 40)
    (asm-insn 'ld 'x31 abi-seg 48)
    (asm-insn 'ld 'x29 abi-seg 0)
    (asm-insn 'beq 'x29 'x0 (asm-sym 'stack-fault))
    (asm-insn 'addi abi-seg 'x29 0)
    (asm-insn 'ld 'x29 abi-seg 16)
    (asm-insn 'add abi-slim abi-seg 'x29)
    (asm-insn 'add abi-sfp abi-seg 'x31)
    (asm-insn 'jalr 'x0 'x30 0)
    (asm-label 'stack-fault)
    (asm-insn 'li 'x31 #x10000000))
   (append*
    (for/list ([ch (in-list (string->list "STACK OVERFLOW\n"))])
      (char-insns (char->integer ch))))
   (list
    (asm-insn 'li 'x17 93)
    (asm-insn 'li 'x10 0)
    (asm-insn 'ecall)
    (asm-label 'stack-fault-spin)
    (asm-insn 'j (asm-sym 'stack-fault-spin)))))
