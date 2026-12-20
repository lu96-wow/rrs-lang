#lang racket/base

;; Frozen raw cross-world ABI block layout used by the rt world.
;;
;; This module owns raw offsets only; it does not interpret any consumer value
;; or control semantics.  The blocks keep the v1 numeric shapes so a consumer
;; world can attach its own state fields at reserved offsets without changing
;; rt boot/init code.

(provide rt-context-label
         rt-stack-label rt-stack-end-label
         rt-arena-label rt-arena-end-label
         rt-context-size
         rt-stack-size rt-arena-size
         rt-context-offset
         rt-init-desc-offsets rt-init-desc-offset rt-init-desc-size)

(define rt-context-label 'world-context)
(define rt-stack-label 'rt-stack)
(define rt-stack-end-label 'rt-stack-end)
(define rt-arena-label 'rt-arena)
(define rt-arena-end-label 'rt-arena-end)

(define rt-context-size 208)
(define rt-stack-size 16384)
(define rt-arena-size 16384)

;; rt-owned slots inside the frozen 208B context block.
(define rt-context-offsets
  '((rt-seg . 48)
    (rt-slim . 56)
    (rt-sfp . 64)
    (rt-arena-lim . 72)
    (rt-arena-ap . 80)))

(define (rt-context-offset key)
  (define p (assq key rt-context-offsets))
  (unless p
    (raise-arguments-error 'rt-abi "unknown rt context field" "key" key))
  (cdr p))

;; Frozen 176B init-desc slot table.  Slots not used by the rt world stay zero
;; in rt-only images and remain reserved for other worlds.
(define rt-init-desc-offsets
  '((entry-world . 0)
    (entry . 8)
    (context . 16)
    (external-runtime-state . 24)
    (external-code-map . 32)
    (external-underflow-entry . 40)
    (external-global-roots . 48)
    (external-stack-arena . 56)
    (external-stack-arena-end . 64)
    (external-heap-a . 72)
    (external-heap-a-end . 80)
    (external-heap-b . 88)
    (external-heap-b-end . 96)
    (halt . 104)
    (rt-stack . 112)
    (rt-stack-end . 120)
    (rt-arena . 128)
    (rt-arena-end . 136)
    (external-snapshot-arena . 160)
    (external-snapshot-arena-end . 168)))

(define rt-init-desc-size 176)

(define (rt-init-desc-offset key)
  (define p (assq key rt-init-desc-offsets))
  (unless p
    (raise-arguments-error 'rt-abi "unknown init-desc field" "key" key))
  (cdr p))
