#lang racket/base

;; Scheme-world boot/init composition (boot stub, dual-world __init asm,
;; init-desc, and boot-owned memory sections).
;;
;; This lives in scheme/state/compiler because the scheme world decides its
;; own init-desc slot contents, scheme arena/heap layout, and entry dispatch.
;; rt/compiler still owns generic image-plan/linker validation and the rt-only
;; boot/init-desc implementation.
;;
;; Layout offsets come from state/compiler/layout.rkt; fixed-register/asm
;; constructors come from rt/compiler.

(provide scheme-boot-items
         scheme-boot-data-sections
         scheme-world-init-code-items
         scheme-world-init-desc-items
         scheme-world-entry-world)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/core/emit/data.rkt"
         "../../../rt/compiler/core/rt-abi.rkt"
         "layout.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (char-insns ch)
  (list (asm-insn 'li 'x30 ch)
        (asm-insn 'sb 'x30 'x31 0)))

(define segment-arena-size 262144)
(define snapshot-arena-size 262144)
(define semispace-size 16384)

(define scheme-world-entry-world 0)

(define (expected-items expected)
  (if (not expected)
      '()
      (append
       (list (asm-insn 'li 'x31 (if (negative? expected)
                                    (+ expected (expt 2 64))
                                    expected))
             (asm-insn 'beq abi-rv 'x31 (asm-sym 'scheme-pass))
             (asm-insn 'li 'x31 #x10000000))
       (char-insns 70)
       (list (asm-insn 'j (asm-sym 'scheme-report))
             (asm-label 'scheme-pass)
             (asm-insn 'li 'x31 #x10000000))
       (char-insns 65))))

(define (report-items)
  (append
   (list (asm-label 'scheme-report)
         (asm-insn 'li 'x31 #x10000000))
   (char-insns 79)
   (char-insns 75)
   (char-insns 10)
   (list (asm-insn 'li 'x17 93)
         (asm-insn 'li 'x10 0)
         (asm-insn 'ecall)
         (asm-label 'scheme-spin)
         (asm-insn 'j (asm-sym 'scheme-spin)))))

(define (scheme-boot-items [entry-label '__scheme-start]
                           [halt-label 'scheme-halt]
                           #:expected [expected #f]
                           #:boot-label [boot-label 'scheme-boot])
  (append
   (list
    (asm-label boot-label)
    ;; Minimal boot: read context + rt fixed stack/arena pointers from
    ;; init-desc and enter compiler-generated dual-world __init.
    (i 'la 'x31 (asm-sym 'init-desc))
    (i 'ld abi-ctx 'x31 idesc-context)
    (i 'add abi-ctx 'x31 abi-ctx)
    (i 'ld abi-seg 'x31 idesc-rt-stack)
    (i 'add abi-seg 'x31 abi-seg)
    (i 'ld abi-slim 'x31 idesc-rt-stack-end)
    (i 'add abi-slim 'x31 abi-slim)
    (i 'addi abi-sfp abi-seg 64)
    (i 'ld abi-seg-lim 'x31 idesc-rt-arena-end)
    (i 'add abi-seg-lim 'x31 abi-seg-lim)
    (i 'ld abi-seg-ap 'x31 idesc-rt-arena)
    (i 'add abi-seg-ap 'x31 abi-seg-ap)
    (i 'j (asm-sym '__init))
    (asm-label halt-label))
   (expected-items expected)
   (report-items)))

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

;; ---------------------------------------------------------------------------
;; dual-world __init code

(define (call-init-seq frame-map label ret-label)
  (define layout (frame-map-layout frame-map label))
  (unless layout
    (raise-arguments-error 'scheme-world-init
                           "missing rt frame layout for init function"
                           "label" label))
  (define params (frame-layout-params layout))
  (unless (>= (length params) 2)
    (raise-arguments-error 'scheme-world-init
                           "world init function needs two raw params (ctx, desc)"
                           "label" label))
  (define ctx-off (cadr (list-ref params 0)))
  (define desc-off (cadr (list-ref params 1)))
  ;; Frame base is rt-stack+128: rt-world-init initializes the canonical
  ;; top-level fake frame at rt-stack+64, so __init's temporary call frames
  ;; must sit above that area.  x22 already holds the context pointer.
  (append
   (list (i 'la 'x30 (asm-sym rt-stack-label))
         (i 'addi 'x30 'x30 128)
         (i 'la 'x31 (asm-sym ret-label))
         (i 'sd 'x31 'x30 0)
         (i 'sd 'x0 'x30 8)
         (i 'sd 'x0 'x30 16)
         (i 'sd abi-ctx 'x30 ctx-off)
         (i 'la 'x29 (asm-sym 'init-desc))
         (i 'sd 'x29 'x30 desc-off)
         (i 'addi abi-sfp 'x30 0)
         (i 'j (asm-sym label))
         (asm-label ret-label))))

(define (dispatch-insns)
  (list
   (i 'la 'x31 (asm-sym 'init-desc))
   (i 'ld 'x30 'x31 idesc-entry-world)
   (i 'bne 'x30 'x0 (asm-sym '__init-dispatch-rt))
   ;; Scheme entry: restore scheme fixed roles from ctx and jump entry label.
   (i 'ld abi-seg abi-ctx wc-scheme-seg)
   (i 'ld abi-slim abi-ctx wc-scheme-slim)
   (i 'ld abi-sfp abi-ctx wc-scheme-sfp)
   (i 'ld abi-seg-lim abi-ctx wc-scheme-heap-lim)
   (i 'ld abi-seg-ap abi-ctx wc-scheme-heap-ap)
   (i 'ld 'x29 'x31 idesc-entry)
   (i 'add 'x29 'x31 'x29)
   (i 'jalr 'x0 'x29 0)
   (asm-label '__init-dispatch-rt)
   ;; Rt entry: restore rt fixed roles from ctx.
   (i 'ld abi-seg abi-ctx wc-rt-seg)
   (i 'ld abi-slim abi-ctx wc-rt-slim)
   (i 'ld abi-sfp abi-ctx wc-rt-sfp)
   (i 'ld abi-seg-lim abi-ctx wc-rt-arena-lim)
   (i 'ld abi-seg-ap abi-ctx wc-rt-arena-ap)
   (i 'ld 'x29 'x31 idesc-entry)
   (i 'add 'x29 'x31 'x29)
   (i 'jalr 'x0 'x29 0)))

(define (scheme-world-init-code-items rt-frame-map)
  (append
   (list (asm-label '__init))
   (call-init-seq rt-frame-map '(scheme.world-init rt-world-init)
                  '__init-after-rt-world-init)
   (call-init-seq rt-frame-map '(scheme.world-init scheme-world-init)
                  '__init-after-scheme-world-init)
   (dispatch-insns)))

;; ---------------------------------------------------------------------------
;; scheme-world init-desc (176B frozen layout, scheme-specific pointers)

(define (abs-word label) (data-rel-ref label 'init-desc))
(define (word n) (list 'value 8 n))

(define (scheme-world-init-desc-items
         #:entry-world [entry-world scheme-world-entry-world]
         #:entry-label [entry-label '__scheme-start]
         #:halt-label [halt-label 'scheme-halt]
         #:underflow-label [underflow-label 'underflow_entry])
  (unless (= entry-world scheme-world-entry-world)
    (raise-arguments-error 'scheme-world-init
                           "scheme init-desc requires scheme entry-world 0"
                           "entry-world" entry-world))
  (list
   (asm-label 'init-desc)
   (word scheme-world-entry-world)
   (abs-word entry-label)
   (abs-word 'world-context)
   (abs-word 'scheme-runtime-state)
   (abs-word 'scheme-code-map)
   (abs-word underflow-label)
   (abs-word 'scheme-global-roots)
   (abs-word 'scheme-seg-arena)
   (abs-word 'scheme-seg-arena-end)
   (abs-word 'scheme-heap-a)
   (abs-word 'scheme-heap-a-end)
   (abs-word 'scheme-heap-b)
   (abs-word 'scheme-heap-b-end)
   (abs-word halt-label)
   (abs-word rt-stack-label)
   (abs-word rt-stack-end-label)
   (abs-word rt-arena-label)
   (abs-word rt-arena-end-label)
   (abs-word 'scheme-seg-ap)
   (abs-word 'scheme-seg-lim)
   (abs-word 'scheme-snapshot-arena)
   (abs-word 'scheme-snapshot-arena-end)))
