#lang racket/base

;; Frozen raw cross-world ABI block layout used by the rt world.
;;
;; This module is the canonical owner of the cross-world raw blocks shared by
;; the rt world and any consumer world (currently the scheme world):
;;   - the rt stack/arena sizes;
;;   - the shared world-context raw block size and rt-owned slots;
;;   - the full init-desc slot table (neutral slot names, no scheme policy).
;;
;; Consumer worlds derive their own field aliases/values from these tables
;; instead of restating numeric offsets; the state layout golden test checks
;; that consumer extensions fit the frozen block and do not overlap rt slots.

(provide rt-context-label
         rt-stack-label rt-stack-end-label
         rt-arena-label rt-arena-end-label
         rt-context-size
         rt-stack-size rt-arena-size
         rt-context-offsets rt-context-offset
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
    (runtime-state . 24)
    (code-map . 32)
    (underflow-entry . 40)
    (global-roots . 48)
    (stack-arena . 56)
    (stack-arena-end . 64)
    (heap-a . 72)
    (heap-a-end . 80)
    (heap-b . 88)
    (heap-b-end . 96)
    (halt . 104)
    (rt-stack . 112)
    (rt-stack-end . 120)
    (rt-arena . 128)
    (rt-arena-end . 136)
    (seg-ap . 144)
    (seg-lim . 152)
    (snapshot-arena . 160)
    (snapshot-arena-end . 168)))

(define rt-init-desc-size 176)

(define (rt-init-desc-offset key)
  (define p (assq key rt-init-desc-offsets))
  (unless p
    (raise-arguments-error 'rt-abi "unknown init-desc field" "key" key))
  (cdr p))
