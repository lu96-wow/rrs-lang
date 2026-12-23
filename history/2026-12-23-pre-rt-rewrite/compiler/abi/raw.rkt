#lang racket/base

;; Raw machine ABI constants for the rt world (RV64).
;;
;; Frame header, slot classes, frame metadata descriptors, and segmented-stack
;; layout for the rt world.

(provide raw-abi-version
         raw-frame-param-slot-offset
         abi-frame-header-bytes abi-frame-alignment
         abi-frame-return-offset abi-frame-parent-offset
         abi-segment-header-bytes
         abi-segment-link-offset abi-segment-owner-offset
         abi-segment-limit-offset abi-segment-used-offset abi-segment-flags-offset
         abi-segment-ur-ret-addr-offset abi-segment-ur-parent-sfp-offset
         abi-segment-reserved-offset abi-segment-first-frame-offset
         abi-segment-flag-frozen abi-segment-flag-bottom
         abi-segment-flags

 ;; slot classes used by frame metadata
         abi-slot-classes abi-slot-class?

 ;; raw code-desc / frame-layout / code-map metadata descriptors
         abi-code-desc-bytes
         abi-code-desc-entry-offset
         abi-code-desc-frame-size-offset
         abi-code-desc-nparam-offset
         abi-code-desc-param-slots-offset
         abi-code-desc-flags-offset
         abi-code-desc-flags-version-offset
         abi-code-desc-reserved-offset
         abi-code-desc-name-offset
         abi-code-desc-frame-layout-offset
         abi-frame-layout-bytes
         abi-frame-layout-size-offset
         abi-frame-layout-frame-size-offset
         abi-frame-layout-align-offset
         abi-frame-layout-slot-count-offset
         abi-frame-layout-nparam-offset
         abi-frame-layout-param-slots-offset
         abi-frame-layout-flags-offset
         abi-frame-layout-flags-version-offset
         abi-frame-layout-ptr-base-offset
         abi-frame-layout-ptr-count-offset
         abi-frame-layout-raw-base-offset
         abi-frame-layout-raw-count-offset
         abi-frame-layout-value-base-offset
         abi-frame-layout-value-count-offset
         abi-frame-layout-class-bitmap-ptr-offset
         abi-frame-layout-class-bitmap-offset
         abi-frame-layout-reserved-offset
         abi-code-map-count-bytes
         abi-code-map-entry-bytes
         abi-code-map-entry-pc-offset
         abi-code-map-entry-mask-offset
         abi-code-map-mask-word-bytes)

(require "riscv64.rkt")

(define raw-abi-version 'rv64-raw-abi-v1)

(define abi-frame-header-bytes 16)
(define abi-frame-alignment 16)
(define abi-frame-return-offset 0)
(define abi-frame-parent-offset 8)

(define abi-segment-header-bytes 64)
(define abi-segment-link-offset 0)
(define abi-segment-owner-offset 8)
(define abi-segment-limit-offset 16)
(define abi-segment-used-offset 24)
(define abi-segment-flags-offset 32)
(define abi-segment-ur-ret-addr-offset 40)
(define abi-segment-ur-parent-sfp-offset 48)
(define abi-segment-reserved-offset 56)
(define abi-segment-first-frame-offset 64)

(define abi-segment-flag-frozen 1)
(define abi-segment-flag-bottom 2)
(define abi-segment-flags
  (list (cons 'frozen abi-segment-flag-frozen)
        (cons 'bottom abi-segment-flag-bottom)))

;; slot classes (rt frames currently use raw slots; descriptor supports the
;; generalized class windows for backend metadata)
(define abi-slot-classes '(raw ptr value))
(define (abi-slot-class? x) (and (memq x abi-slot-classes) #t))

;; raw code metadata descriptors
(define abi-code-desc-bytes 64)
(define abi-code-desc-entry-offset 0)
(define abi-code-desc-frame-size-offset 8)
(define abi-code-desc-nparam-offset 16)
(define abi-code-desc-param-slots-offset 24)
(define abi-code-desc-flags-offset 32)
(define abi-code-desc-flags-version-offset 32)
(define abi-code-desc-reserved-offset 40)
(define abi-code-desc-name-offset 48)
(define abi-code-desc-frame-layout-offset 56)

(define abi-frame-layout-bytes 112)
(define abi-frame-layout-size-offset 0)
(define abi-frame-layout-frame-size-offset abi-frame-layout-size-offset)
(define abi-frame-layout-align-offset 8)
(define abi-frame-layout-slot-count-offset 16)
(define abi-frame-layout-nparam-offset 24)
(define abi-frame-layout-param-slots-offset 32)
(define abi-frame-layout-flags-offset 40)
(define abi-frame-layout-flags-version-offset 40)
(define abi-frame-layout-ptr-base-offset 48)
(define abi-frame-layout-ptr-count-offset 56)
(define abi-frame-layout-raw-base-offset 64)
(define abi-frame-layout-raw-count-offset 72)
(define abi-frame-layout-value-base-offset 80)
(define abi-frame-layout-value-count-offset 88)
(define abi-frame-layout-class-bitmap-ptr-offset 96)
(define abi-frame-layout-class-bitmap-offset 96)
(define abi-frame-layout-reserved-offset 104)

(define abi-code-map-count-bytes 8)
(define abi-code-map-entry-bytes 16)
(define abi-code-map-entry-pc-offset 0)
(define abi-code-map-entry-mask-offset 8)
(define abi-code-map-mask-word-bytes 8)

(define (raw-frame-param-slot-offset index)
  (unless (exact-nonnegative-integer? index)
    (raise-argument-error 'raw-frame-param-slot-offset
                          "nonnegative frame slot index" index))
  (+ abi-frame-header-bytes (* riscv64-word-bytes index)))
