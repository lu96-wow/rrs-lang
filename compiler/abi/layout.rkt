#lang racket/base

;; Value representation, object layout, frame and segment layout constants.
;;
;; Part of the single source of truth for design/abi.md.  All numbers here are
;; normative ABI constants; compiler/backend/runtime emitters must import them
;; rather than repeating literals.

(provide
 ;; tags / immediates
 abi-tag-bits abi-tag-mask abi-tag-shift
 abi-tag-heap-pointer abi-tag-fixnum abi-tag-char abi-tag-immediate
 abi-tag-foreign-pointer abi-tag-reserved-min abi-tag-reserved-max
 abi-reserved-tags
 abi-fixnum-shift abi-fixnum-least abi-fixnum-greatest
 abi-immediate-false abi-immediate-true abi-immediate-null
 abi-immediate-eof abi-immediate-undefined abi-immediate-unspecified
 abi-immediate-tombstone
 abi-immediates

 ;; object header
 abi-object-header-bytes abi-object-payload-offset
 abi-object-header-size-shift abi-object-header-size-mask
 abi-object-header-type-shift abi-object-header-type-mask
 abi-object-header-gc-shift abi-object-header-gc-mask
 abi-object-header-flags-shift abi-object-header-flags-mask
 abi-object-header-tag-mask
 abi-object-flags
 abi-make-object-header
 abi-object-header-size
 abi-object-header-type
 abi-object-header-gc
 abi-object-header-flags

 ;; type codes and type descriptors
 abi-type-codes
 abi-type-code
 abi-type-name
 abi-type-descriptors
 abi-type-descriptor
 abi-type-desc-kind-code
 abi-builtin-type-max

 ;; field offsets / sizes
 abi-pair-size abi-pair-car-offset abi-pair-cdr-offset
 abi-closure-header-size abi-closure-code-desc-offset abi-closure-free-offset
 abi-box-size abi-box-value-offset
 abi-string-length-offset abi-string-bytes-offset abi-string-zero-bytes-offset
 abi-symbol-name-offset abi-symbol-hash-offset
 abi-vector-data-offset abi-bytevector-data-offset
 abi-record-fields-offset
 abi-type-descriptor-name

 ;; slot classes
 abi-slot-classes abi-slot-class?

 ;; frame / segment
 abi-frame-header-bytes abi-frame-alignment
 abi-frame-return-offset abi-frame-parent-offset
 abi-segment-header-bytes
 abi-segment-link-offset abi-segment-owner-offset
 abi-segment-limit-offset abi-segment-used-offset abi-segment-flags-offset
 abi-segment-ur-ret-addr-offset abi-segment-ur-parent-sfp-offset
 abi-segment-reserved-offset abi-segment-first-frame-offset
 abi-segment-flag-frozen abi-segment-flag-bottom
 abi-segment-flags

 ;; code metadata descriptors (design/backend.md §4)
 abi-code-desc-bytes
 abi-code-desc-entry-offset
 abi-code-desc-frame-size-offset
 abi-code-desc-nparam-offset
 abi-code-desc-param-slots-offset
 abi-code-desc-flags-offset
 abi-code-desc-code-map-offset
 abi-code-desc-name-offset
 abi-code-desc-frame-layout-offset
 abi-frame-layout-bytes
 abi-frame-layout-size-offset
 abi-frame-layout-align-offset
 abi-frame-layout-ptr-base-offset
 abi-frame-layout-ptr-count-offset
 abi-frame-layout-raw-base-offset
 abi-frame-layout-raw-count-offset
 abi-frame-layout-value-base-offset
 abi-frame-layout-value-count-offset
 abi-frame-layout-nparam-offset
 abi-frame-layout-param-slots-offset
 abi-frame-layout-flags-offset
 abi-code-map-count-bytes
 abi-code-map-entry-bytes
 abi-code-map-entry-pc-offset
 abi-code-map-entry-mask-offset
 abi-code-map-mask-word-bytes
 abi-type-desc-bytes
 abi-type-desc-type-offset
 abi-type-desc-kind-offset
 abi-type-desc-ptr-off-offset
 abi-type-desc-n-ptr-offset
 abi-type-desc-name-offset
 abi-type-desc-kinds
 abi-type-desc-kind?
 abi-type-desc-kind-code
 abi-type-desc-nptr-dynamic
 abi-type-desc-nptr-nfree
 abi-type-desc-nptr-fields
 abi-type-desc-nptr-explicit
 abi-type-desc-ptr-explicit

 ;; summary
 abi-layout-summary)

;; ---------------------------------------------------------------------------
;; tags and immediates (design/abi.md §3)

(define abi-tag-bits 3)
(define abi-tag-mask #b111)
(define abi-tag-shift 0)

(define abi-tag-heap-pointer 0)
(define abi-tag-fixnum 1)
(define abi-tag-char 2)
(define abi-tag-immediate 3)
(define abi-tag-foreign-pointer 4)
(define abi-tag-reserved-min 5)
(define abi-tag-reserved-max 7)
(define abi-reserved-tags '(5 6 7))

(define abi-fixnum-shift abi-tag-bits)
(define abi-fixnum-least (- (expt 2 60)))
(define abi-fixnum-greatest (- (expt 2 60) 1))

;; Immediate payloads are encoded as (payload << 3) | 3.  These fixed values
;; match the historical backa value-abi table.
(define abi-immediate-false       3)
(define abi-immediate-true        11)
(define abi-immediate-null        19)
(define abi-immediate-eof         27)
(define abi-immediate-undefined   35)
(define abi-immediate-unspecified 43)
(define abi-immediate-tombstone   51)

(define abi-immediates
  (list (cons 'false abi-immediate-false)
        (cons 'true abi-immediate-true)
        (cons 'null abi-immediate-null)
        (cons 'eof abi-immediate-eof)
        (cons 'undefined abi-immediate-undefined)
        (cons 'unspecified abi-immediate-unspecified)
        (cons 'tombstone abi-immediate-tombstone)))

;; ---------------------------------------------------------------------------
;; object header (design/abi.md §4.1)
;;
;; [63:40] size, [39:16] type, [15:8] gc, [7:3] flags, [2:0] 000

(define abi-object-header-bytes 8)
(define abi-object-payload-offset 8)

(define abi-object-header-size-shift 40)
(define abi-object-header-size-mask #xffffff)
(define abi-object-header-type-shift 16)
(define abi-object-header-type-mask #xffffff)
(define abi-object-header-gc-shift 8)
(define abi-object-header-gc-mask #xff)
(define abi-object-header-flags-shift 3)
(define abi-object-header-flags-mask #x1f)
(define abi-object-header-tag-mask #x7)

(define abi-object-flags
  '((immutable . #b00001)
    (immobile  . #b00010)
    (forwarded . #b00100)
    (weak      . #b01000)
    (frozen    . #b10000)))

(define (check-field who v bits)
  (unless (and (exact-integer? v) (<= 0 v) (< v (expt 2 bits)))
    (raise-argument-error who (format "unsigned ~a-bit integer" bits) v))
  v)

(define (abi-make-object-header size type [gc 0] [flags 0])
  (check-field 'abi-make-object-header size 24)
  (check-field 'abi-make-object-header type 24)
  (check-field 'abi-make-object-header gc 8)
  (check-field 'abi-make-object-header flags 5)
  (unless (zero? (bitwise-and size 7))
    (raise-argument-error 'abi-make-object-header "8-byte aligned size" size))
  (bitwise-ior
   (arithmetic-shift size abi-object-header-size-shift)
   (arithmetic-shift type abi-object-header-type-shift)
   (arithmetic-shift gc abi-object-header-gc-shift)
   (arithmetic-shift flags abi-object-header-flags-shift)))

(define (header-field h shift mask)
  (bitwise-and (arithmetic-shift h (- shift)) mask))

(define (abi-object-header-size h) (header-field h abi-object-header-size-shift abi-object-header-size-mask))
(define (abi-object-header-type h) (header-field h abi-object-header-type-shift abi-object-header-type-mask))
(define (abi-object-header-gc h) (header-field h abi-object-header-gc-shift abi-object-header-gc-mask))
(define (abi-object-header-flags h) (header-field h abi-object-header-flags-shift abi-object-header-flags-mask))

;; ---------------------------------------------------------------------------
;; type codes and descriptors (design/abi.md §4.2)

(define abi-type-codes
  '((pair . 1)
    (utf-string . 2)
    (utf-string-zero . 3)
    (symbol . 4)
    (vector . 5)
    (bytevector . 6)
    (closure . 7)
    (box . 8)
    (continuation . 9)
    (prompt . 10)
    (segment . 11)
    (record . 12)
    ;; extended / reserved codes continue deterministically
    (winder . 13)
    (mark . 14)
    (bignum . 15)
    (hash . 16)
    (hash-storage . 17)
    (case-closure . 18)
    (flonum . 19)))

(define abi-builtin-type-max 31)

(define (abi-type-code name)
  (define hit (assq name abi-type-codes))
  (unless hit (raise-argument-error 'abi-type-code "ABI type name" name))
  (cdr hit))

(define (abi-type-name code)
  (for/first ([kv (in-list abi-type-codes)] #:when (= (cdr kv) code))
    (car kv)))

;; Descriptors describe the generic GC scan window.  Special types
;; (continuation/prompt/segment/winder/mark) have explicit layouts in their
;; runtime sections; their entries here only record the kind and base window.
(define abi-type-descriptors
  (list
   (list 'pair 'kind 'pair 'ptr-off 0 'n-ptr 2)
   (list 'utf-string 'kind 'utf-string 'ptr-off 0 'n-ptr 0)
   (list 'utf-string-zero 'kind 'utf-string-zero 'ptr-off 0 'n-ptr 0)
   (list 'symbol 'kind 'symbol 'ptr-off 0 'n-ptr 1)
   (list 'vector 'kind 'vector 'ptr-off 0 'n-ptr 'dynamic)
   (list 'bytevector 'kind 'bytevector 'ptr-off 0 'n-ptr 0)
   (list 'closure 'kind 'closure 'ptr-off 1 'n-ptr 'n-free)
   (list 'box 'kind 'box 'ptr-off 0 'n-ptr 1)
   (list 'continuation 'kind 'continuation 'ptr-off 'explicit 'n-ptr 'explicit)
   (list 'prompt 'kind 'prompt 'ptr-off 'explicit 'n-ptr 'explicit)
   (list 'segment 'kind 'segment 'ptr-off 'explicit 'n-ptr 'explicit)
   (list 'record 'kind 'record 'ptr-off 0 'n-ptr 'fields)))

(define (abi-type-descriptor name)
  (or (for/first ([d (in-list abi-type-descriptors)] #:when (eq? (car d) name)) d)
      (raise-argument-error 'abi-type-descriptor "built-in ABI type name" name)))

(define (abi-type-descriptor-name d)
  (car d))

;; ---------------------------------------------------------------------------
;; field offsets and sizes (design/abi.md §4.2)

(define abi-pair-size 24)
(define abi-pair-car-offset 8)
(define abi-pair-cdr-offset 16)

(define abi-closure-header-size 16)
(define abi-closure-code-desc-offset 8)
(define abi-closure-free-offset 16)

(define abi-box-size 16)
(define abi-box-value-offset 8)

(define abi-string-length-offset 8)
(define abi-string-bytes-offset 12)
(define abi-string-zero-bytes-offset 8)

(define abi-symbol-name-offset 8)
(define abi-symbol-hash-offset 16)

(define abi-vector-data-offset 8)
(define abi-bytevector-data-offset 8)
(define abi-record-fields-offset 8)

;; ---------------------------------------------------------------------------
;; slot classes (design/abi.md §5)

(define abi-slot-classes '(raw ptr value))

(define (abi-slot-class? x) (and (memq x abi-slot-classes) #t))

;; ---------------------------------------------------------------------------
;; frame and segment layout (design/abi.md §6, §7)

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

;; ---------------------------------------------------------------------------
;; code metadata descriptors (design/backend.md §4)

(define abi-code-desc-bytes 64)
(define abi-code-desc-entry-offset 0)
(define abi-code-desc-frame-size-offset 8)
(define abi-code-desc-nparam-offset 16)
(define abi-code-desc-param-slots-offset 24)
(define abi-code-desc-flags-offset 32)
(define abi-code-desc-code-map-offset 40)
(define abi-code-desc-name-offset 48)
(define abi-code-desc-frame-layout-offset 56)

;; frame-layout descriptor (design/abi.md §6.1, design/backend.md §4.3)
;; +0 size, +8 align, +16 ptr-base, +24 ptr-n, +32 raw-base, +40 raw-n,
;; +48 value-base, +56 value-n, +64 n-param, +72 param-slots ptr, +80 flags
(define abi-frame-layout-bytes 88)
(define abi-frame-layout-size-offset 0)
(define abi-frame-layout-align-offset 8)
(define abi-frame-layout-ptr-base-offset 16)
(define abi-frame-layout-ptr-count-offset 24)
(define abi-frame-layout-raw-base-offset 32)
(define abi-frame-layout-raw-count-offset 40)
(define abi-frame-layout-value-base-offset 48)
(define abi-frame-layout-value-count-offset 56)
(define abi-frame-layout-nparam-offset 64)
(define abi-frame-layout-param-slots-offset 72)
(define abi-frame-layout-flags-offset 80)

(define abi-code-map-count-bytes 8)
(define abi-code-map-entry-bytes 16)
(define abi-code-map-entry-pc-offset 0)
(define abi-code-map-entry-mask-offset 8)
(define abi-code-map-mask-word-bytes 8)

;; type-desc descriptor (design/abi.md §4.1, design/backend.md §4.4)
(define abi-type-desc-bytes 40)
(define abi-type-desc-type-offset 0)
(define abi-type-desc-kind-offset 8)
(define abi-type-desc-ptr-off-offset 16)
(define abi-type-desc-n-ptr-offset 24)
(define abi-type-desc-name-offset 32)

;; kind encodings
(define abi-type-desc-kinds
  '((normal . 0)
    (pair . 1)
    (string . 2)
    (utf-string . 2)
    (utf-string-zero . 2)
    (symbol . 3)
    (vector . 4)
    (bytevector . 5)
    (closure . 6)
    (box . 7)
    (continuation . 8)
    (prompt . 9)
    (segment . 10)
    (record . 11)))
(define (abi-type-desc-kind? x) (and (assq x abi-type-desc-kinds) #t))
(define (abi-type-desc-kind-code name)
  (define hit (assq name abi-type-desc-kinds))
  (unless hit (raise-argument-error 'abi-type-desc-kind-code "type-desc kind" name))
  (cdr hit))

;; dynamic n-ptr / explicit encodings
(define abi-type-desc-nptr-dynamic -1)
(define abi-type-desc-nptr-nfree -2)
(define abi-type-desc-nptr-fields -3)
(define abi-type-desc-nptr-explicit -4)
(define abi-type-desc-ptr-explicit -1)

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
               (cons 'code-map abi-code-desc-code-map-offset)
               (cons 'name abi-code-desc-name-offset)
               (cons 'frame-layout abi-code-desc-frame-layout-offset)))
   (cons 'frame-layout
         (list (cons 'bytes abi-frame-layout-bytes)
               (cons 'size abi-frame-layout-size-offset)
               (cons 'align abi-frame-layout-align-offset)
               (cons 'ptr-base abi-frame-layout-ptr-base-offset)
               (cons 'ptr-count abi-frame-layout-ptr-count-offset)
               (cons 'raw-base abi-frame-layout-raw-base-offset)
               (cons 'raw-count abi-frame-layout-raw-count-offset)
               (cons 'value-base abi-frame-layout-value-base-offset)
               (cons 'value-count abi-frame-layout-value-count-offset)
               (cons 'nparam abi-frame-layout-nparam-offset)
               (cons 'param-slots abi-frame-layout-param-slots-offset)
               (cons 'flags abi-frame-layout-flags-offset)))
   (cons 'type-desc
         (list (cons 'bytes abi-type-desc-bytes)
               (cons 'type abi-type-desc-type-offset)
               (cons 'kind abi-type-desc-kind-offset)
               (cons 'ptr-off abi-type-desc-ptr-off-offset)
               (cons 'n-ptr abi-type-desc-n-ptr-offset)
               (cons 'name abi-type-desc-name-offset)))))
