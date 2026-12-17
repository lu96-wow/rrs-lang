#lang racket/base

;; Compiler-generated dual-world `__init` code and raw `init-desc` table.
;;
;; `__init` is an rt-ABI-callable asm sequence emitted into the boot section.
;; It calls the rt world init and scheme world init functions with
;; `(ctx, init-desc)` using ordinary rt frames, then performs entry dispatch
;; from `init-desc`.  The init functions themselves are written in rt
;; (`runtime/scheme/world_init.rt`); no Scheme tagged objects are constructed
;; during init.

(provide world-init-code-items
         world-init-desc-items
         init-world-label)

(require racket/list
         "asm.rkt"
         "asm-upstream.rkt"
         "frame.rkt"
         "boundary.rkt"
         "registers.rkt"
         "emit/data.rkt")

(define init-world-label '(scheme.world-init rt-world-init))
(define init-scheme-label '(scheme.world-init scheme-world-init))

(define (i mnemonic . operands) (apply asm-insn mnemonic operands))

(define (call-init-seq frame-map label ret-label arg0-desc?)
  (define layout (frame-map-layout frame-map label))
  (unless layout
    (raise-arguments-error 'world-init
                           "missing rt frame layout for init function"
                           "label" label))
  (define params (frame-layout-params layout))
  (unless (>= (length params) 2)
    (raise-arguments-error 'world-init
                           "world init function needs two raw params (ctx, desc)"
                           "label" label))
  (define ctx-off (cadr (list-ref params 0)))
  (define desc-off (cadr (list-ref params 1)))
  ;; Frame base is rt-stack+128: rt-world-init initializes the canonical
  ;; top-level fake frame at rt-stack+64, so __init's temporary call frames
  ;; must sit above that area.  x22 already holds the context pointer.
  (append
   (list (i 'la 'x30 (asm-sym boundary-rt-stack-label))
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
   (i 'ld 'x30 'x31 (init-desc-offset 'entry-world))
   (i 'bne 'x30 'x0 (asm-sym '__init-dispatch-rt))
   ;; Scheme entry: restore scheme fixed roles from ctx and jump entry label.
   (i 'ld abi-seg abi-ctx (world-context-offset 'scheme-seg))
   (i 'ld abi-slim abi-ctx (world-context-offset 'scheme-slim))
   (i 'ld abi-sfp abi-ctx (world-context-offset 'scheme-sfp))
   (i 'ld abi-seg-lim abi-ctx (world-context-offset 'scheme-heap-lim))
   (i 'ld abi-seg-ap abi-ctx (world-context-offset 'scheme-heap-ap))
   (i 'ld 'x29 'x31 (init-desc-offset 'entry))
   (i 'add 'x29 'x31 'x29)
   (i 'jalr 'x0 'x29 0)
   (asm-label '__init-dispatch-rt)
   ;; Rt entry: restore rt fixed roles from ctx.
   (i 'ld abi-seg abi-ctx (world-context-offset 'rt-seg))
   (i 'ld abi-slim abi-ctx (world-context-offset 'rt-slim))
   (i 'ld abi-sfp abi-ctx (world-context-offset 'rt-sfp))
   (i 'ld abi-seg-lim abi-ctx (world-context-offset 'rt-arena-lim))
   (i 'ld abi-seg-ap abi-ctx (world-context-offset 'rt-arena-ap))
   (i 'ld 'x29 'x31 (init-desc-offset 'entry))
   (i 'add 'x29 'x31 'x29)
   (i 'jalr 'x0 'x29 0)))

(define (world-init-code-items rt-frame-map)
  (append
   (list (asm-label '__init))
   (call-init-seq rt-frame-map init-world-label
                  '__init-after-rt-world-init #f)
   (call-init-seq rt-frame-map init-scheme-label
                  '__init-after-scheme-world-init #f)
   (dispatch-insns)))

;; init-desc pointer fields are offsets relative to init-desc itself,
;; so the descriptor remains valid regardless of the loader's image base.
(define (abs-word label)
  (data-rel-ref label 'init-desc))

(define (word n)
  (list 'value 8 n))

(define (world-init-desc-items #:entry-world [entry-world 'scheme]
                               #:entry-label [entry-label 'main]
                               #:halt-label [halt-label 'scheme-halt])
  (define flags (if (eq? entry-world 'rt) 1 0))
  ;; Field order matches `init-desc-offsets` in boundary.rkt / abi.rt.
  (list
   (asm-label 'init-desc)
   (word flags)
   (abs-word entry-label)
   (abs-word 'world-context)
   (abs-word 'scheme-runtime-state)
   (abs-word 'scheme-code-map)
   (abs-word 'underflow_entry)
   (abs-word 'scheme-global-roots)
   (abs-word 'scheme-seg-arena)
   (abs-word 'scheme-seg-arena-end)
   (abs-word 'scheme-heap-a)
   (abs-word 'scheme-heap-a-end)
   (abs-word 'scheme-heap-b)
   (abs-word 'scheme-heap-b-end)
   (abs-word halt-label)
   (abs-word 'rt-stack)
   (abs-word 'rt-stack-end)
   (abs-word 'rt-arena)
   (abs-word 'rt-arena-end)
   (abs-word 'scheme-seg-ap)
   (abs-word 'scheme-seg-lim)))
