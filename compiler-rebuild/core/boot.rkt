#lang racket/base

;; Fixed boot stub for the rebuilt backend's QEMU smoke tests.
;;
;; It initializes the ABI fixed registers, creates a fake caller frame for
;; `main`, jumps to main, and prints "OK\n" on the virt UART after main returns.
;; The arena/heap labels are the minimal segmented-stack arena for this smoke
;; test; rt has no GC and no per-frame layout data.

(provide boot-items
         boot-data-items)

(require "asm.rkt"
         "registers.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (boot-items [main 'main] [halt 'halt]
                   #:image-init? [image-init? #f])
  (list
   (asm-label 'boot)

   ;; s7 = seg = arena
   (i 'la abi-seg (asm-sym 'arena))
   ;; s11 = sfp = arena + 64 (leaves room for the fake caller frame)
   (i 'addi abi-sfp abi-seg 64)
   ;; s8 = slim = current segment limit (arena-end)
   ;; s9 = seg-lim = arena-end, s10 = seg-ap = arena (overflow smoke bump area)
   (i 'la abi-slim (asm-sym 'arena-end))
   (i 'la abi-seg-lim (asm-sym 'heap-end))
   (i 'la abi-seg-ap (asm-sym 'heap))

   ;; initial segment header: link=0, limit=4096, flags=bottom(1)
   (i 'sd 'x0 abi-seg 0)
   (i 'li 'x31 4096)
   (i 'sd 'x31 abi-seg 16)
   (i 'li 'x31 1)
   (i 'sd 'x31 abi-seg 32)

   ;; fake caller frame for main:
   ;;   SFP[0] = halt, SFP[1] = 0 (no-scan marker), SFP[2] = 0
   (i 'la 'x31 (asm-sym halt))
   (i 'sd 'x31 abi-sfp 0)
   (i 'li 'x31 0)
   (i 'sd 'x31 abi-sfp 8)
   (i 'sd 'x31 abi-sfp 16)

   (i 'j (asm-sym (if image-init? '#%image-init main)))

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
   (asm-label 'arena-end)
   (list 'align 8)
   (asm-label 'heap)
   (list 'reserve 16384)
   (asm-label 'heap-end)))
