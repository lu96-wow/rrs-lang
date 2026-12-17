#lang racket/base

;; Scheme heap object types, sizes, and field offsets.
;;
;; These constants are the compiler-side mirror of the frozen raw object
;; layout in design/scheme-core-ir.md and runtime/rt/object.rt.  Keeping them
;; in one place makes the lowering code read like layout documentation and
;; makes drift against the rt GC/scanner easier to spot.

(provide type-pair type-string type-string-zero type-symbol
         type-vector type-bytevector type-closure type-box
         type-continuation type-prompt type-segment type-record
         type-winder type-mark
         object-header-word
         closure-header-size closure-code-desc-off closure-free-off
         box-size box-value-off
         continuation-stack-off continuation-top-off continuation-resume-off
         continuation-flags-off continuation-size
         prompt-size prompt-tag-off prompt-handler-off prompt-parent-off
         prompt-winders-off prompt-marks-off prompt-seg-off
         prompt-sfp-off prompt-resume-off prompt-flags-off
         winder-size winder-pre-off winder-post-off winder-parent-off
         winder-depth-off
         mark-size mark-key-off mark-val-off mark-parent-off)

;; Object header header layout:
;;   [63:40] size  [39:16] type  [15:8] gc  [7:3] flags  [2:0] 000
(define (object-header-word size type flags)
  (bitwise-ior (arithmetic-shift size 40)
               (arithmetic-shift type 16)
               (arithmetic-shift flags 3)))

;; Canonical object type codes (frozen; user records start at 32).
(define type-pair 1)
(define type-string 2)
(define type-string-zero 3)
(define type-symbol 4)
(define type-vector 5)
(define type-bytevector 6)
(define type-closure 7)
(define type-box 8)
(define type-continuation 9)
(define type-prompt 10)
(define type-segment 11)
(define type-record 12)
(define type-winder 13)
(define type-mark 14)

;; Closure: header, code-desc, free values...
(define closure-header-size 16)
(define closure-code-desc-off 8)
(define closure-free-off 16)

;; Box: header, value.
(define box-size 16)
(define box-value-off 8)

;; Continuation: control fields + frozen snapshot metadata.
(define continuation-stack-off 56)
(define continuation-top-off 64)
(define continuation-resume-off 72)
(define continuation-flags-off 80)
(define continuation-size 88)

;; Prompt: value fields + raw boundary snapshot fields.
(define prompt-size 80)
(define prompt-tag-off 8)
(define prompt-handler-off 16)
(define prompt-parent-off 24)
(define prompt-winders-off 32)
(define prompt-marks-off 40)
(define prompt-seg-off 48)
(define prompt-sfp-off 56)
(define prompt-resume-off 64)
(define prompt-flags-off 72)

;; Winder: pre/post thunks, parent chain, depth.
(define winder-size 40)
(define winder-pre-off 8)
(define winder-post-off 16)
(define winder-parent-off 24)
(define winder-depth-off 32)

;; Mark: key, value, parent chain.
(define mark-size 32)
(define mark-key-off 8)
(define mark-val-off 16)
(define mark-parent-off 24)
