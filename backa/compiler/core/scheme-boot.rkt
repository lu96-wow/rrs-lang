#lang racket/base

;; Fixed boot stub and boot-owned memory sections for scheme images.
;;
;; Boot only establishes the minimal rt fixed-register state from `init-desc`
;; and jumps to the compiler-generated rt `__init`.  All world initialization
;; (stack headers, semispaces, context, runtime-state) is performed by
;; `runtime/scheme/world_init.rt`; entry dispatch also happens after `__init`.
;;
;; At `scheme-halt` rv holds main's tagged value.  If an expected immediate is
;; supplied the stub writes 'A' on match and 'F' on mismatch, then "OK\n".

(provide scheme-boot-items
         scheme-boot-data-sections
         scheme-boot-data-items
         rt-boot-data-sections)

(require racket/list
         "asm.rkt"
         "registers.rkt"
         "boundary.rkt"
         "world.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (char-insns ch)
  (list (asm-insn 'li 'x30 ch)
        (asm-insn 'sb 'x30 'x31 0)))

(define segment-arena-size 262144)
(define snapshot-arena-size 262144)
(define semispace-size 16384)

(define (expected-items expected)
  (if (not expected)
      '()
      (append
       (list (asm-insn 'li 'x31 (if (negative? expected)
                                    (+ expected (expt 2 64))
                                    expected))
             (asm-insn 'beq abi-rv 'x31 (asm-sym 'scheme-pass))
             ;; mismatch: 'F' then report
             (asm-insn 'li 'x31 #x10000000))
       (char-insns 70)
       (list (asm-insn 'j (asm-sym 'scheme-report))
             (asm-label 'scheme-pass)
             (asm-insn 'li 'x31 #x10000000))
       (char-insns 65))))

(define (report-items)
  (append
   (list (asm-label 'scheme-report)
         ;; UART0 "OK\n"
         (asm-insn 'li 'x31 #x10000000))
   (char-insns 79)
   (char-insns 75)
   (char-insns 10)
   (list (asm-insn 'li 'x17 93)
         (asm-insn 'li 'x10 0)
         (asm-insn 'ecall)
         (asm-label 'scheme-spin)
         (asm-insn 'j (asm-sym 'scheme-spin)))))

(define (scheme-boot-items [entry-label 'main]
                           [halt-label 'scheme-halt]
                           #:expected [expected #f]
                           #:boot-label [boot-label 'scheme-boot])
  ;; entry-label is carried by init-desc; accepted here so callers can keep
  ;; passing the same boot descriptor.
  (append
   (list
    (asm-label boot-label)
    ;; Minimal boot: read context + rt fixed stack/arena pointers from init-desc
    ;; and enter compiler-generated rt __init.
    (i 'la 'x31 (asm-sym 'init-desc))
    (i 'ld abi-ctx 'x31 (init-desc-offset 'context))
    (i 'add abi-ctx 'x31 abi-ctx)
    (i 'ld abi-seg 'x31 (init-desc-offset 'rt-stack))
    (i 'add abi-seg 'x31 abi-seg)
    (i 'ld abi-slim 'x31 (init-desc-offset 'rt-stack-end))
    (i 'add abi-slim 'x31 abi-slim)
    (i 'addi abi-sfp abi-seg 64)
    (i 'ld abi-seg-lim 'x31 (init-desc-offset 'rt-arena-end))
    (i 'add abi-seg-lim 'x31 abi-seg-lim)
    (i 'ld abi-seg-ap 'x31 (init-desc-offset 'rt-arena))
    (i 'add abi-seg-ap 'x31 abi-seg-ap)
    (i 'j (asm-sym '__init))
    (asm-label halt-label))
   (expected-items expected)
   (report-items)))

;; Boot-owned fixed memory is split into independent sections; the linker
;; places each section deterministically and resolves all label references.
(define (world-context-section)
  (make-section 'world-context 'data 16
                (list (asm-label boundary-context-label)
                      (list 'reserve boundary-context-size))))

(define (rt-stack-section)
  (make-section 'rt-stack 'data 16
                (list (asm-label boundary-rt-stack-label)
                      (list 'reserve boundary-rt-stack-size)
                      (asm-label boundary-rt-stack-end-label))))

(define (rt-arena-section)
  (make-section 'rt-arena 'data 16
                (list (asm-label boundary-rt-arena-label)
                      (list 'reserve boundary-rt-arena-size)
                      (asm-label boundary-rt-arena-end-label))))

(define (scheme-boot-data-sections)
  (list
   (make-section 'scheme-stack-arena 'data 16
                 (list (asm-label 'scheme-seg-arena)
                       (list 'reserve segment-arena-size)
                       (asm-label 'scheme-seg-arena-end)))
   (make-section 'scheme-snapshot-arena 'data 16
                 (list (asm-label 'scheme-snapshot-arena)
                       (list 'reserve snapshot-arena-size)
                       (asm-label 'scheme-snapshot-arena-end)))
   (make-section 'scheme-heap-a 'data 16
                 (list (asm-label 'scheme-heap-a)
                       (list 'reserve semispace-size)
                       (asm-label 'scheme-heap-a-end)))
   (make-section 'scheme-heap-b 'data 16
                 (list (asm-label 'scheme-heap-b)
                       (list 'reserve semispace-size)
                       (asm-label 'scheme-heap-b-end)))
   (make-section 'scheme-runtime-state 'data 8
                 (list (asm-label 'scheme-seg-ap)
                       (list 'reserve 8)
                       (asm-label 'scheme-seg-lim)
                       (list 'reserve 8)
                       (asm-label 'scheme-runtime-state)
                       (list 'reserve 64)))
   (world-context-section)
   (rt-stack-section)
   (rt-arena-section)))

;; rt-only images need only the per-process context and rt stack/arena.
(define (rt-boot-data-sections)
  (list (world-context-section)
        (rt-stack-section)
        (rt-arena-section)))

(define (scheme-boot-data-items)
  (append* (map section-items (scheme-boot-data-sections))))
