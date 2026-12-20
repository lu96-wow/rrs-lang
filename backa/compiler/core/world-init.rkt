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
         rt-world-init-code-items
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

;; rt-only images have no scheme world and do not need the rt-written scheme
;; runtime init module.  Emit the small rt stack/context initialization inline
;; in `__init`, then use the same init-desc entry dispatch.
(define (rt-init-insns halt-label)
  (append
   (list
    ;; rt fixed stack segment header at x23.
    (i 'sd 'x0 abi-seg 0)                 ; link
    (i 'sd 'x0 abi-seg 8)                 ; owner
    (i 'sub 'x30 abi-slim abi-seg)
    (i 'sd 'x30 abi-seg 16)               ; limit
    (i 'sd 'x0 abi-seg 24)                ; used
    (i 'li 'x30 1)
    (i 'sd 'x30 abi-seg 32)               ; flags = bottom
    (i 'sd 'x0 abi-seg 40)                ; ur.ret
    (i 'sd 'x0 abi-seg 48)                ; ur.parent
    (i 'sd 'x0 abi-seg 56)                ; reserved
    ;; Fake rt caller frame at seg+64: return goes to halt.
    (i 'addi abi-sfp abi-seg 64)
    (i 'la 'x30 (asm-sym halt-label))
    (i 'sd 'x30 abi-sfp 0)
    (i 'sd 'x0 abi-sfp 8)                 ; no-scan marker
    (i 'sd 'x0 abi-sfp 16)                ; parent offset
    ;; Context rt fixed-register state.
    (i 'sd abi-seg abi-ctx (world-context-offset 'rt-seg))
    (i 'sd abi-slim abi-ctx (world-context-offset 'rt-slim))
    (i 'sd abi-sfp abi-ctx (world-context-offset 'rt-sfp))
    (i 'sd abi-seg-lim abi-ctx (world-context-offset 'rt-arena-lim))
    (i 'sd abi-seg-ap abi-ctx (world-context-offset 'rt-arena-ap)))))

(define (rt-world-init-code-items #:halt-label [halt-label 'halt])
  (append
   (list (asm-label '__init))
   (rt-init-insns halt-label)
   (dispatch-insns)))

;; init-desc pointer fields are offsets relative to init-desc itself,
;; so the descriptor remains valid regardless of the loader's image base.
(define (abs-word label)
  (data-rel-ref label 'init-desc))

(define (word n)
  (list 'value 8 n))

(define (world-init-desc-items #:entry-world [entry-world 'scheme]
                               #:entry-label [entry-label 'main]
                               #:halt-label [halt-label 'scheme-halt]
                               #:scheme? [scheme? #t])
  (define flags (if (eq? entry-world 'rt) 1 0))
  (define (scheme-abs label)
    (if scheme? (abs-word label) (word 0)))
  ;; Field order matches `init-desc-offsets` in boundary.rkt / abi.rt.
  ;; For an rt-only image the scheme-world pointer fields are fixed-width zeros.
  (list
   (asm-label 'init-desc)
   (word flags)
   (abs-word entry-label)
   (abs-word 'world-context)
   (scheme-abs 'scheme-runtime-state)
   (scheme-abs 'scheme-code-map)
   (scheme-abs 'underflow_entry)
   (scheme-abs 'scheme-global-roots)
   (scheme-abs 'scheme-seg-arena)
   (scheme-abs 'scheme-seg-arena-end)
   (scheme-abs 'scheme-heap-a)
   (scheme-abs 'scheme-heap-a-end)
   (scheme-abs 'scheme-heap-b)
   (scheme-abs 'scheme-heap-b-end)
   (abs-word halt-label)
   (abs-word 'rt-stack)
   (abs-word 'rt-stack-end)
   (abs-word 'rt-arena)
   (abs-word 'rt-arena-end)
   (scheme-abs 'scheme-seg-ap)
   (scheme-abs 'scheme-seg-lim)
   (scheme-abs 'scheme-snapshot-arena)
   (scheme-abs 'scheme-snapshot-arena-end)))
