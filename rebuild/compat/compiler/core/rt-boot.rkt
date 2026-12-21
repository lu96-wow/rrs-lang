#lang racket/base

;; Minimal rt-only boot stub and boot-owned raw memory sections.

(provide rt-boot-items
         rt-boot-data-sections)

(require racket/list
         "asm.rkt"
         "registers.rkt"
         "rt-abi.rkt"
         "world.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (char-insns ch)
  (list (asm-insn 'li 'x30 ch)
        (asm-insn 'sb 'x30 'x31 0)))

(define (rt-boot-items [entry-label 'main]
                       [halt-label 'halt]
                       #:boot-label [boot-label 'boot])
  (append
   (list
    (asm-label boot-label)
    ;; x22 = world-context from init-desc
    (i 'la 'x31 (asm-sym 'init-desc))
    (i 'ld abi-ctx 'x31 (rt-init-desc-offset 'context))
    (i 'add abi-ctx 'x31 abi-ctx)
    ;; fixed rt stack and raw arena roles from init-desc
    (i 'ld abi-seg 'x31 (rt-init-desc-offset 'rt-stack))
    (i 'add abi-seg 'x31 abi-seg)
    (i 'ld abi-slim 'x31 (rt-init-desc-offset 'rt-stack-end))
    (i 'add abi-slim 'x31 abi-slim)
    (i 'addi abi-sfp abi-seg 64)
    (i 'ld abi-seg-lim 'x31 (rt-init-desc-offset 'rt-arena-end))
    (i 'add abi-seg-lim 'x31 abi-seg-lim)
    (i 'ld abi-seg-ap 'x31 (rt-init-desc-offset 'rt-arena))
    (i 'add abi-seg-ap 'x31 abi-seg-ap)
    (i 'j (asm-sym '__init))
    (asm-label halt-label)
    (i 'li 'x31 #x10000000))
   (append*
    (for/list ([ch (in-list (string->list "OK\n"))])
      (char-insns (char->integer ch))))
   (list
    (i 'li 'x17 93)
    (i 'li 'x10 0)
    (i 'ecall)
    (asm-label 'rt-boot-spin)
    (i 'j (asm-sym 'rt-boot-spin)))))

(define (world-context-section)
  (make-section 'world-context 'data 16
                (list (asm-label rt-context-label)
                      (list 'reserve rt-context-size))))

(define (rt-stack-section)
  (make-section 'rt-stack 'data 16
                (list (asm-label rt-stack-label)
                      (list 'reserve rt-stack-size)
                      (asm-label rt-stack-end-label))))

(define (rt-arena-section)
  (make-section 'rt-arena 'data 16
                (list (asm-label rt-arena-label)
                      (list 'reserve rt-arena-size)
                      (asm-label rt-arena-end-label))))

(define (rt-boot-data-sections)
  (list (world-context-section)
        (rt-stack-section)
        (rt-arena-section)))
