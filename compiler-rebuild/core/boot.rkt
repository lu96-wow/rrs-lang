#lang racket/base

;; Fixed boot stub for the rebuilt backend's QEMU smoke tests.
;;
;; It initializes the ABI fixed registers, creates a fake caller frame for
;; `main`, jumps to main, and prints "OK\n" on the virt UART after main returns.
;; Layout/data are still fixed for this smoke test; a real boot/layout comes
;; later.

(provide boot-items
         boot-data-items)

(require "asm.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (boot-items [main 'main] [halt 'halt])
  (list
   (asm-label 'boot)

   ;; s7 = seg = arena
   (i 'la 'x23 (asm-sym 'arena))
   ;; s11 = sfp = arena + 64 (leaves room for the fake caller frame)
   (i 'addi 'x27 'x23 64)
   ;; s8 = slim = heap-end, s9 = lim = heap-end, s10 = ap = heap
   (i 'la 'x24 (asm-sym 'heap-end))
   (i 'la 'x25 (asm-sym 'heap-end))
   (i 'la 'x26 (asm-sym 'heap))

   ;; fake caller frame for main:
   ;;   SFP[0] = halt, SFP[1] = 0, SFP[2] = 0
   (i 'la 'x31 (asm-sym halt))
   (i 'sd 'x31 'x27 0)
   (i 'li 'x31 0)
   (i 'sd 'x31 'x27 8)
   (i 'sd 'x31 'x27 16)

   (i 'j (asm-sym main))

   (asm-label halt)

   ;; UART0 at 0x10000000: print "OK\n"
   (i 'li 'x31 #x10000000)
   (i 'li 'x30 79)                 ; 'O'
   (i 'sb 'x30 'x31 0)
   (i 'li 'x30 75)                 ; 'K'
   (i 'sb 'x30 'x31 0)
   (i 'li 'x30 10)                 ; '\n'
   (i 'sb 'x30 'x31 0)

   ;; Best-effort SBI exit; if ecall is not serviced, spin forever.
   (i 'li 'x17 93)                 ; a7 = SYS_exit
   (i 'li 'x10 0)                  ; a0 = 0
   (i 'ecall)
   (asm-label 'spin)
   (i 'j (asm-sym 'spin))))

(define (boot-data-items)
  (list
   (list 'align 8)
   (asm-label 'arena)
   (list 'reserve 4096)
   (list 'align 8)
   (asm-label 'heap)
   (list 'reserve 4096)
   (asm-label 'heap-end)))
