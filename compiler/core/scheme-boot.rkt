#lang racket/base

;; Fixed boot stub for the scheme consumer's QEMU smoke tests.
;;
;; The scheme world owns two independent memory regions:
;;   - an immobile stack-segment arena (scheme-seg-arena/ap/lim);
;;   - two GC semispaces (scheme-heap-a/b) selected by from/to variables.
;; Fixed roles: x23 seg, x24 slim, x27 sfp, x25 heap lim, x26 heap ap, x10 rv.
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

(define segment-arena-size 131072)
(define semispace-size 16384)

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
    ;; Initial immobile segment.
    (asm-insn 'la abi-seg (asm-sym 'scheme-seg-arena))
    (asm-insn 'addi abi-sfp abi-seg 64)
    (asm-insn 'li 'x31 4096)
    (asm-insn 'add abi-slim abi-seg 'x31)
    ;; Segment-arena bump pointer/limit live in data memory.
    (asm-insn 'la 'x31 (asm-sym 'scheme-seg-arena))
    (asm-insn 'li 'x30 4096)
    (asm-insn 'add 'x31 'x31 'x30)
    (asm-insn 'la 'x29 (asm-sym 'scheme-seg-ap))
    (asm-insn 'sd 'x31 'x29 0)
    (asm-insn 'la 'x31 (asm-sym 'scheme-seg-arena-end))
    (asm-insn 'la 'x29 (asm-sym 'scheme-seg-lim))
    (asm-insn 'sd 'x31 'x29 0)
    ;; Initial GC semispaces: from = A, to = B.
    (asm-insn 'la 'x31 (asm-sym 'scheme-heap-a))
    (asm-insn 'la 'x30 (asm-sym 'scheme-heap-a-end))
    (asm-insn 'la 'x29 (asm-sym 'scheme-heap-from))
    (asm-insn 'sd 'x31 'x29 0)
    (asm-insn 'la 'x29 (asm-sym 'scheme-heap-from-end))
    (asm-insn 'sd 'x30 'x29 0)
    (asm-insn 'la 'x31 (asm-sym 'scheme-heap-b))
    (asm-insn 'la 'x30 (asm-sym 'scheme-heap-b-end))
    (asm-insn 'la 'x29 (asm-sym 'scheme-heap-to))
    (asm-insn 'sd 'x31 'x29 0)
    (asm-insn 'la 'x29 (asm-sym 'scheme-heap-to-end))
    (asm-insn 'sd 'x30 'x29 0)
    ;; Heap allocation pointer/limit for the mutator.
    (asm-insn 'la 'x26 (asm-sym 'scheme-heap-a))
    (asm-insn 'la 'x25 (asm-sym 'scheme-heap-a-end))
    (asm-insn 'la 'x29 (asm-sym 'scheme-current-live-map))
    (asm-insn 'sd 'x0 'x29 0)
    ;; Segment header: link=0, limit=4096, flags=bottom.
    (asm-insn 'sd 'x0 abi-seg 0)
    (asm-insn 'li 'x31 4096)
    (asm-insn 'sd 'x31 abi-seg 16)
    (asm-insn 'li 'x31 1)
    (asm-insn 'sd 'x31 abi-seg 32)
    ;; Fake caller frame with scheme 2-word header.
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
   (asm-label 'scheme-seg-arena)
   (list 'reserve segment-arena-size)
   (asm-label 'scheme-seg-arena-end)
   (list 'align 8)
   (asm-label 'scheme-heap-a)
   (list 'reserve semispace-size)
   (asm-label 'scheme-heap-a-end)
   (list 'align 8)
   (asm-label 'scheme-heap-b)
   (list 'reserve semispace-size)
   (asm-label 'scheme-heap-b-end)
   (list 'align 8)
   (asm-label 'scheme-seg-ap) (list 'reserve 8)
   (asm-label 'scheme-seg-lim) (list 'reserve 8)
   (asm-label 'scheme-heap-from) (list 'reserve 8)
   (asm-label 'scheme-heap-from-end) (list 'reserve 8)
   (asm-label 'scheme-heap-to) (list 'reserve 8)
   (asm-label 'scheme-heap-to-end) (list 'reserve 8)
   (asm-label 'scheme-current-live-map) (list 'reserve 8)
   (asm-label 'scheme-gc-ret) (list 'reserve 8)
   (asm-label 'scheme-gc-subret) (list 'reserve 8)))
