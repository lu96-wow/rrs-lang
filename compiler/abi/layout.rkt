#lang racket/base

;; ABI facade: raw machine ABI + rt frame metadata constants.

(provide (all-from-out "raw.rkt")
         abi-layout-summary)

(require "raw.rkt")

;; ---------------------------------------------------------------------------
;; printable summary

(define (abi-layout-summary)
  (list
   (cons 'frame-header
         (list (cons 'bytes abi-frame-header-bytes)
               (cons 'alignment abi-frame-alignment)
               (cons 'return-offset abi-frame-return-offset)
               (cons 'parent-offset abi-frame-parent-offset)))
   (cons 'segment-header
         (list (cons 'bytes abi-segment-header-bytes)
               (cons 'link abi-segment-link-offset)
               (cons 'owner abi-segment-owner-offset)
               (cons 'limit abi-segment-limit-offset)
               (cons 'used abi-segment-used-offset)
               (cons 'flags abi-segment-flags-offset)
               (cons 'ur-ret-addr abi-segment-ur-ret-addr-offset)
               (cons 'ur-parent-sfp abi-segment-ur-parent-sfp-offset)
               (cons 'reserved abi-segment-reserved-offset)
               (cons 'first-frame abi-segment-first-frame-offset)))
   (cons 'code-desc
         (list (cons 'bytes abi-code-desc-bytes)
               (cons 'entry abi-code-desc-entry-offset)
               (cons 'frame-size abi-code-desc-frame-size-offset)
               (cons 'nparam abi-code-desc-nparam-offset)
               (cons 'param-slots abi-code-desc-param-slots-offset)
               (cons 'flags abi-code-desc-flags-offset)
               (cons 'reserved abi-code-desc-reserved-offset)
               (cons 'name abi-code-desc-name-offset)
               (cons 'frame-layout abi-code-desc-frame-layout-offset)))
   (cons 'frame-layout
         (list (cons 'bytes abi-frame-layout-bytes)
               (cons 'size abi-frame-layout-size-offset)
               (cons 'align abi-frame-layout-align-offset)
               (cons 'slot-count abi-frame-layout-slot-count-offset)
               (cons 'nparam abi-frame-layout-nparam-offset)
               (cons 'param-slots abi-frame-layout-param-slots-offset)
               (cons 'flags abi-frame-layout-flags-offset)
               (cons 'ptr-base abi-frame-layout-ptr-base-offset)
               (cons 'ptr-count abi-frame-layout-ptr-count-offset)
               (cons 'raw-base abi-frame-layout-raw-base-offset)
               (cons 'raw-count abi-frame-layout-raw-count-offset)
               (cons 'value-base abi-frame-layout-value-base-offset)
               (cons 'value-count abi-frame-layout-value-count-offset)
               (cons 'class-bitmap-ptr abi-frame-layout-class-bitmap-ptr-offset)
               (cons 'reserved abi-frame-layout-reserved-offset)))))
