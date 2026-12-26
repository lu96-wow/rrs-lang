#lang racket/base

;; Scheme RV64 target profile.  General machine constants and the flat-image
;; section map are borrowed one-way from the rt compiler's RV64 target; this
;; module only adds the scheme ABI v2 boot frames and semispace heap regions.

(provide (all-from-out "../../../compiler/backend/rv64/target.rkt")
         rv64-scheme-boot-first-frame-offset
         rv64-scheme-boot-first-frame-parent-offset
         rv64-scheme-boot-first-frame-return-gc-info-offset
         rv64-scheme-boot-initial-sfp-offset
         rv64-scheme-boot-initial-parent-offset
         rv64-scheme-boot-initial-return-gc-info-offset
         rv64-scheme-semispace-bytes
         rv64-scheme-heap-start
         rv64-scheme-heap-end
         rv64-scheme-heap-a-start
         rv64-scheme-heap-a-end
         rv64-scheme-heap-b-start
         rv64-scheme-heap-b-end
         rv64-runtime-stack-address
         rv64-runtime-stack-size
         rv64-runtime-stack-limit
         rv64-runtime-helper-frame-offset
         rv64-runtime-sentinel-offset)

(require "../../abi/api.rkt"
         "../../../compiler/backend/rv64/target.rkt")

;; Scheme ABI v2 uses a 24-byte frame header carrying return_gc_info.
(define rv64-scheme-boot-first-frame-offset abi-segment-first-frame-offset)
(define rv64-scheme-boot-first-frame-parent-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-parent-offset))
(define rv64-scheme-boot-first-frame-return-gc-info-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-return-gc-info-offset))
(define rv64-scheme-boot-initial-sfp-offset
  (+ rv64-scheme-boot-first-frame-offset abi-scheme-frame-header-bytes))
(define rv64-scheme-boot-initial-parent-offset
  (+ rv64-scheme-boot-initial-sfp-offset abi-scheme-frame-parent-offset))
(define rv64-scheme-boot-initial-return-gc-info-offset
  (+ rv64-scheme-boot-initial-sfp-offset abi-scheme-frame-return-gc-info-offset))

;; Scheme heap region: two equal semispaces for stop-and-copy GC
;; (design/scheme-gc.md §1.1), outside the segmented-stack arena.
(define rv64-scheme-semispace-bytes #x800000)
(define rv64-scheme-heap-a-start #x82E00000)
(define rv64-scheme-heap-a-end
  (+ rv64-scheme-heap-a-start rv64-scheme-semispace-bytes))
(define rv64-scheme-heap-b-start rv64-scheme-heap-a-end)
(define rv64-scheme-heap-b-end
  (+ rv64-scheme-heap-b-start rv64-scheme-semispace-bytes))
(define rv64-scheme-heap-start rv64-scheme-heap-a-start)
(define rv64-scheme-heap-end rv64-scheme-heap-b-end)

;; Dedicated runtime/GC stack.  srt helpers (GC, capture, restore) run here
;; instead of on the scheme segmented active stack, so GC stack frames and
;; program frames never share bytes.  The region sits between the segmented
;; stack arena and the semispace heap.
(define rv64-runtime-stack-address #x82D00000)
(define rv64-runtime-stack-size #x10000)
(define rv64-runtime-stack-limit
  (+ rv64-runtime-stack-address rv64-runtime-stack-size))
;; First helper frame base offset inside the runtime stack (8-byte aligned,
;; matching the scheme frame convention where the frame base follows a 24B
;; sentinel/header region).
(define rv64-runtime-helper-frame-offset 64)
;; Nonzero sentinel parent offset for the helper return frame.  srt return
;; jumps back to the scheme stub's return label after setting sfp to this
;; offset; the stub then restores the scheme stack registers from raw scratch.
(define rv64-runtime-sentinel-offset 8)
