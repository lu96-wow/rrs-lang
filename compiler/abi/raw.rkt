#lang racket/base

;; Raw machine ABI constants for the rt world (RV64).
;;
;; This is the single source of truth for the raw/no-scan frame header,
;; segmented-stack header, and raw primitive sizes shared by lowering,
;; backend frame layout, emission, and runtime helpers.

(provide raw-abi-version
         abi-frame-header-bytes abi-frame-alignment
         abi-frame-return-offset abi-frame-parent-offset
         abi-segment-header-bytes
         abi-segment-link-offset abi-segment-owner-offset
         abi-segment-limit-offset abi-segment-used-offset
         abi-segment-flags-offset
         abi-segment-ur-ret-addr-offset abi-segment-ur-parent-sfp-offset
         abi-segment-reserved-offset abi-segment-first-frame-offset
         abi-segment-flag-frozen abi-segment-flag-bottom
         abi-segment-flags)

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
