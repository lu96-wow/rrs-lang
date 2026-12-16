#lang racket/base

;; Fixed boot stub for the scheme consumer's QEMU smoke tests.
;;
;; Scheme world owns its own segment chain and GC semispace registers:
;;   x23 seg, x24 slim, x27 sfp, x25 lim, x26 ap, x10 rv.
;; The initial segment has the standard 64-byte header and a fake caller frame
;; with the scheme 2-word header (SFP[0]=scheme-halt, SFP[1]=0).
;; At scheme-halt rv holds main's tagged value.  If an expected immediate is
;; supplied the stub writes 'A' on match and 'F' on mismatch, then "OK\n".

(provide scheme-boot-items
         scheme-boot-data-items)

(require "asm.rkt"
         "registers.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (char-insns ch)
  (list (asm-insn 'li 'x30 ch)
        (asm-insn 'sb 'x30 'x31 0)))

(define (scheme-boot-items [entry-label 'main]
                           [halt-label 'scheme-halt]
                           #:expected [expected #f])
  (define expected-items
    (if expected
        (append
         (list
          (asm-insn 'li 'x31 (if (negative? expected)
                                 (+ expected (expt 2 64))
                                 expected))
          (asm-insn 'beq abi-rv 'x31 (asm-sym 'scheme-pass))
          ;; mismatch: 'F' then report
          (asm-insn 'li 'x31 #x10000000))
         (char-insns 70)
         (list (asm-insn 'j (asm-sym 'scheme-report))
               (asm-label 'scheme-pass)
               (asm-insn 'li 'x31 #x10000000))
         (char-insns 65))
        '()))
  (append
   (list
    (asm-label 'scheme-boot)
    (asm-insn 'la abi-seg (asm-sym 'scheme-arena))
    (asm-insn 'addi abi-sfp abi-seg 64)
    (asm-insn 'la abi-slim (asm-sym 'scheme-arena-end))
    ;; Scheme world x25/x26 are GC allocation limit/pointer (semispace).
    (asm-insn 'la 'x25 (asm-sym 'scheme-heap-end))
    (asm-insn 'la 'x26 (asm-sym 'scheme-heap))
    ;; segment header: link=0, limit=4096, flags=bottom
    (asm-insn 'sd 'x0 abi-seg 0)
    (asm-insn 'li 'x31 4096)
    (asm-insn 'sd 'x31 abi-seg 16)
    (asm-insn 'li 'x31 1)
    (asm-insn 'sd 'x31 abi-seg 32)
    ;; fake caller frame with scheme 2-word header
    (asm-insn 'la 'x31 (asm-sym halt-label))
    (asm-insn 'sd 'x31 abi-sfp 0)
    (asm-insn 'sd 'x0 abi-sfp 8)
    (asm-insn 'j (asm-sym entry-label))
    (asm-label halt-label))
   expected-items
   (list
    (asm-label 'scheme-report)
    ;; UART0 "OK\n"
    (asm-insn 'li 'x31 #x10000000))
   (char-insns 79)
   (char-insns 75)
   (char-insns 10)
   (list
    (asm-insn 'li 'x17 93)
    (asm-insn 'li 'x10 0)
    (asm-insn 'ecall)
    (asm-label 'scheme-spin)
    (asm-insn 'j (asm-sym 'scheme-spin)))))

(define (scheme-boot-data-items)
  (list
   (list 'align 8)
   (asm-label 'scheme-arena)
   (list 'reserve 4096)
   (asm-label 'scheme-arena-end)
   (list 'align 8)
   (asm-label 'scheme-heap)
   (list 'reserve 65536)
   (asm-label 'scheme-heap-end)))
