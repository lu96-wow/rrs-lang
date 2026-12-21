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
         rv64-boot-first-frame-offset
         rv64-boot-first-frame-parent-offset
         rv64-boot-initial-sfp-offset
         rv64-boot-initial-parent-sfp-offset
         rv64-image-code-start
         rv64-image-code-end
         rv64-image-rodata-start
         rv64-image-rodata-end
         rv64-image-data-start
         rv64-image-data-end
         rv64-image-bss-start
         rv64-image-bss-end
         rv64-scheme-heap-start
         rv64-scheme-heap-end)

(require "../../abi/api.rkt")

(define (role-register role)
  (riscv64-abi-name (riscv64-fixed-role-register role)))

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

(define (align-up n align)
  (let* ([a (max 1 align)]
         [r (modulo n a)])
    (if (zero? r) n (+ n (- a r)))))


;; Boot image memory map and trap adapter constants.  Values are kept here
;; rather than inline in codegen so the target profile is easy to audit.
(define rv64-boot-stack-address #x80100000)
(define rv64-boot-stack-limit #x10000)

;; Segmented stack arena (design/abi.md §7-§8).  Initial stack segment lives at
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

;; scheme bump-allocation heap region (no GC yet in M2 baseline).
(define rv64-scheme-heap-start #x80040000)
(define rv64-scheme-heap-end #x800f0000)
