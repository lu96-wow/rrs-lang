#lang racket/base

;; RV64 backend target profile: register aliases, emitter scratch set, and the
;; boot/image memory map.  Semantic ABI numbers come from compiler/abi.

(provide R-sfp R-seg R-slim R-lim R-ap R-ctx R-rv R-zero
         R-t0 R-t1 R-t2 R-t3 R-t4 R-t5 R-t6
         rv64-emitter-scratch-registers
         rv64-relax-scratch-registers
         rv64-reserved-registers
         rv64-relax-scratch-register
         rv64-register-number*
         rv64-canonical-preg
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
         rv64-image-code-start rv64-image-code-end
         rv64-image-rodata-start rv64-image-rodata-end
         rv64-image-data-start rv64-image-data-end
         rv64-image-bss-start rv64-image-bss-end)

(require "../../abi/api.rkt")

(define (role-register role)
  (riscv64-abi-name (riscv64-fixed-role-register role)))

(define (rv64-register-number* x)
  (cond
    [(exact-integer? x)
     (unless (<= 0 x 31)
       (raise-argument-error 'rv64-register-number* "register number 0..31" x))
     x]
    [(symbol? x)
     (riscv64-register-number x)]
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

;; Registers reserved for emitter templates; register allocation never assigns
;; them.  Inline asm fixed-regs may still pin them because materialization
;; chooses a disjoint scratch set at each asm site.
(define rv64-emitter-scratch-registers
  (list R-t0 R-t1 R-t2 R-t3 R-t4))

;; Registers reserved for the control-transfer relaxation layer.  A relaxed
;; conditional branch or unconditional jump may need one scratch/base register
;; (auipc + jalr), and that need is only known after layout.  Keeping this
;; register outside both emitter templates and the register allocator makes the
;; expansion valid at every PC without per-site liveness or "t0 is dead here"
;; assumptions.  R-t6 stays allocatable; R-t5 is the dedicated relax scratch.
(define rv64-relax-scratch-registers
  (list R-t5))

(define (rv64-relax-scratch-register)
  (car rv64-relax-scratch-registers))

;; Full reserved set: neither emitter templates nor relaxation scratch may be
;; assigned to a vreg.
(define rv64-reserved-registers
  (append rv64-emitter-scratch-registers rv64-relax-scratch-registers))

;; Boot segment and segmented-stack arena.
(define rv64-boot-stack-address #x80100000)
(define rv64-boot-stack-limit #x10000)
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

;; Flat image section map: code / rodata / data / bss.
;; Fixed VM address map; capacities are generous so code/runtime growth does
;; not force implementation compromises.  The image stops below the boot stack
;; at #x80100000.
(define rv64-image-code-start #x80000000)
(define rv64-image-code-end #x800D0000)   ; 832 KiB
(define rv64-image-rodata-start #x800D0000)
(define rv64-image-rodata-end #x800F0000) ; 128 KiB
(define rv64-image-data-start #x800F0000)
(define rv64-image-data-end #x800F8000)   ; 32 KiB
(define rv64-image-bss-start #x800F8000)
(define rv64-image-bss-end #x80100000)    ; 32 KiB
