#lang racket/base

;; RV64 backend target profile: register aliases, boot memory map, trap output.

(provide R-sfp R-seg R-slim R-lim R-ap R-ctx R-rv R-zero
         R-t0 R-t1 R-t2 R-t3 R-t4 R-t5 R-t6
         rv64-boot-stack-address
         rv64-boot-stack-limit
         rv64-segment-size
         rv64-segment-arena-start
         rv64-segment-arena-end
         rv64-boot-trap-address
         rv64-boot-trap-magic
         rv64-emitter-scratch-registers
         rv64-register-number*
         rv64-canonical-preg
         rv64-boot-first-frame-offset
         rv64-boot-first-frame-parent-offset
         rv64-boot-initial-sfp-offset
         rv64-boot-initial-parent-sfp-offset
         rv64-scheme-boot-first-frame-offset
         rv64-scheme-boot-first-frame-parent-offset
         rv64-scheme-boot-first-frame-return-gc-info-offset
         rv64-scheme-boot-initial-sfp-offset
         rv64-scheme-boot-initial-parent-offset
         rv64-scheme-boot-initial-return-gc-info-offset
         rv64-image-code-start
         rv64-image-code-end
         rv64-image-rodata-start
         rv64-image-rodata-end
         rv64-image-data-start
         rv64-image-data-end
         rv64-image-bss-start
         rv64-image-bss-end
         rv64-scheme-semispace-bytes
         rv64-scheme-heap-start
         rv64-scheme-heap-end
         rv64-scheme-heap-a-start
         rv64-scheme-heap-a-end
         rv64-scheme-heap-b-start
         rv64-scheme-heap-b-end)

(require "../../abi/api.rkt")

(define (role-register role)
  (riscv64-abi-name (riscv64-fixed-role-register role)))

;; Accept ABI aliases plus explicit xN names in inline asm/backend input.
(define (rv64-register-number* x)
  (cond
    [(exact-integer? x)
     (unless (<= 0 x 31)
       (raise-argument-error 'rv64-register-number* "register number 0..31" x))
     x]
    [(symbol? x)
     (define s (symbol->string x))
     (cond
       [(and (>= (string-length s) 2)
             (char=? (string-ref s 0) #\x))
        (define n (string->number (substring s 1) 10))
        (unless (and (exact-integer? n) (<= 0 n 31))
          (raise-argument-error 'rv64-register-number* "rv64 register name" x))
        n]
       [else (riscv64-register-number x)])]
    [else (raise-argument-error 'rv64-register-number* "rv64 register name" x)]))

(define (rv64-canonical-preg x)
  (riscv64-abi-name (rv64-register-number* x)))

(define R-sfp (role-register 'sfp))
(define R-seg (role-register 'seg))
(define R-slim (role-register 'slim))
(define R-lim (role-register 'lim))
(define R-ap (role-register 'ap))
(define R-ctx (role-register 'ctx))
(define R-rv (role-register 'rv))
(define R-zero (role-register 'zero))

(define R-t0 (riscv64-abi-name 5))
(define R-t1 (riscv64-abi-name 6))
(define R-t2 (riscv64-abi-name 7))
(define R-t3 (riscv64-abi-name 28))
(define R-t4 (riscv64-abi-name 29))
(define R-t5 (riscv64-abi-name 30))
(define R-t6 (riscv64-abi-name 31))

;; Emitter-reserved scratch registers.  Register allocation never assigns
;; these; target templates (call/tailcall/overflow/branch/jump) may clobber
;; them freely.
(define rv64-emitter-scratch-registers
  (list R-t0 R-t1 R-t2 R-t3 R-t4))

;; Boot image memory map and trap adapter constants.  Values are kept here
;; rather than inline in the emitter so the target profile is easy to audit.
(define rv64-boot-stack-address #x80100000)
(define rv64-boot-stack-limit #x10000)

;; Segmented stack arena (design/rt-abi.md §1/§3).  Initial stack segment lives at
;; boot-stack-address; overflow allocates fixed-size segments from this arena.
(define rv64-segment-size #x10000)
(define rv64-segment-arena-start #x80200000)
(define rv64-segment-arena-end #x80600000)

(define rv64-boot-first-frame-offset abi-segment-first-frame-offset)
(define rv64-boot-first-frame-parent-offset
  (+ abi-segment-first-frame-offset 8))
(define rv64-boot-initial-sfp-offset
  (+ abi-segment-first-frame-offset abi-frame-header-bytes))
(define rv64-boot-initial-parent-sfp-offset
  (+ abi-segment-first-frame-offset abi-frame-header-bytes 8))

;; Scheme ABI v2 uses a 24-byte frame header carrying return_gc_info.
(define rv64-scheme-boot-first-frame-offset abi-segment-first-frame-offset)
(define rv64-scheme-boot-first-frame-parent-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-parent-offset))
(define rv64-scheme-boot-first-frame-return-gc-info-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-return-gc-info-offset))
(define rv64-scheme-boot-initial-sfp-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-header-bytes))
(define rv64-scheme-boot-initial-parent-offset
  (+ rv64-scheme-boot-initial-sfp-offset abi-scheme-frame-parent-offset))
(define rv64-scheme-boot-initial-return-gc-info-offset
  (+ rv64-scheme-boot-initial-sfp-offset abi-scheme-frame-return-gc-info-offset))

(define rv64-boot-trap-address #x100000)
(define rv64-boot-trap-magic #x5555)

;; Flat image memory map (design/backend.md §2).  Stack reserve stays at
;; 0x80100000; code/rodata/data/bss occupy the first 256 KiB.
(define rv64-image-code-start #x80000000)
(define rv64-image-code-end #x80010000)
(define rv64-image-rodata-start #x80010000)
(define rv64-image-rodata-end #x80020000)
(define rv64-image-data-start #x80020000)
(define rv64-image-data-end #x80030000)
(define rv64-image-bss-start #x80030000)
(define rv64-image-bss-end #x80040000)

;; Scheme heap region: two equal semispaces for stop-and-copy GC
;; (design/scheme-gc.md §1.1).  Kept outside the segmented-stack arena
;; (0x80200000..0x80600000).
(define rv64-scheme-semispace-bytes #x800000)
(define rv64-scheme-heap-a-start #x80700000)
(define rv64-scheme-heap-a-end
  (+ rv64-scheme-heap-a-start rv64-scheme-semispace-bytes))
(define rv64-scheme-heap-b-start rv64-scheme-heap-a-end)
(define rv64-scheme-heap-b-end
  (+ rv64-scheme-heap-b-start rv64-scheme-semispace-bytes))
(define rv64-scheme-heap-start rv64-scheme-heap-a-start)
(define rv64-scheme-heap-end rv64-scheme-heap-b-end)

