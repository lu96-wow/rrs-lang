#lang racket/base

;; Scheme ABI facade over the shared raw machine layout and the local scheme
;; ABI.  The dependency direction is strictly one-way:
;;   compiler-scheme -> compiler (shared raw ABI)
;;
;; rt has its own raw ABI in ../compiler/abi/raw.rkt; this module only
;; aggregates the raw machine facts needed by the scheme world with the
;; scheme-specific ABI in scheme.rkt.

(provide (all-from-out "../../compiler/abi/raw.rkt")
         (all-from-out "scheme.rkt")
         abi-layout-summary)

(require "../../compiler/abi/raw.rkt"
         "scheme.rkt")

;; ---------------------------------------------------------------------------
;; printable summary

(define (abi-layout-summary)
  (list
   (cons 'tags
         (list (cons 'heap-pointer abi-tag-heap-pointer)
               (cons 'fixnum abi-tag-fixnum)
               (cons 'char abi-tag-char)
               (cons 'immediate abi-tag-immediate)
               (cons 'foreign-pointer abi-tag-foreign-pointer)))
   (cons 'immediates abi-immediates)
   (cons 'object-header
         (list (cons 'bytes abi-object-header-bytes)
               (cons 'size-shift abi-object-header-size-shift)
               (cons 'type-shift abi-object-header-type-shift)
               (cons 'gc-shift abi-object-header-gc-shift)
               (cons 'flags-shift abi-object-header-flags-shift)))
   (cons 'types abi-type-codes)
   (cons 'frame-header
         (list (cons 'bytes abi-frame-header-bytes)
               (cons 'alignment abi-frame-alignment)
               (cons 'return-offset abi-frame-return-offset)
               (cons 'parent-offset abi-frame-parent-offset)
               (cons 'scheme-bytes abi-scheme-frame-header-bytes)
               (cons 'scheme-return-gc-info-offset
                     abi-scheme-frame-return-gc-info-offset)))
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
               (cons 'reserved abi-frame-layout-reserved-offset)))
   (cons 'type-desc
         (list (cons 'bytes abi-type-desc-bytes)
               (cons 'type abi-type-desc-type-offset)
               (cons 'kind abi-type-desc-kind-offset)
               (cons 'ptr-off abi-type-desc-ptr-off-offset)
               (cons 'n-ptr abi-type-desc-n-ptr-offset)
               (cons 'name abi-type-desc-name-offset)
               (cons 'layout-ptr abi-type-desc-layout-ptr-offset)
               (cons 'reserved abi-type-desc-reserved-offset)))))
