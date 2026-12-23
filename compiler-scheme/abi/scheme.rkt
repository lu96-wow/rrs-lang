#lang racket/base

;; Scheme value/object/frame-metadata ABI constants (RV64).
;;
;; rt has its own raw ABI in raw.rkt / design/rt-abi.md.  This module is the
;; scheme world's ABI source; shared legacy layout.rkt re-exports both sides.

(provide scheme-abi-version
         scheme-make-fixnum scheme-fixnum? scheme-fixnum-value
         scheme-make-char scheme-char? scheme-char-code
         scheme-make-foreign-pointer scheme-foreign-pointer?
         scheme-foreign-address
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

 ;; scheme v2 frame header (design/scheme-abi.md §6.1, design/scheme-gc.md §3)
 abi-scheme-frame-header-bytes
 abi-scheme-frame-return-offset
 abi-scheme-frame-parent-offset
 abi-scheme-frame-return-gc-info-offset

 ;; code metadata descriptors (design/scheme-abi.md §6.2/§6.3)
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
 abi-gc-info-bytes
 abi-gc-info-flags-version-offset
 abi-gc-info-flags-offset
 abi-gc-info-live-mask-ptr-offset
 abi-gc-info-live-mask-offset
 abi-gc-info-frame-layout-ptr-offset
 abi-gc-info-frame-layout-offset
 abi-gc-info-aux-ptr-offset
 abi-gc-info-aux-offset
 abi-gc-info-resume-pc-offset
 abi-gc-info-reserved-offset
 abi-live-mask-word-bytes
 abi-code-map-count-bytes
 abi-code-map-entry-bytes
 abi-code-map-entry-pc-offset
 abi-code-map-entry-mask-offset
 abi-code-map-mask-word-bytes
 abi-type-desc-bytes
 abi-type-desc-type-offset
 abi-type-desc-kind-offset
 abi-type-desc-kind-flags-version-offset
 abi-type-desc-ptr-off-offset
 abi-type-desc-n-ptr-offset
 abi-type-desc-name-offset
 abi-type-desc-layout-ptr-offset
 abi-type-desc-layout-offset
 abi-type-desc-reserved-offset
 abi-object-layout-bytes
 abi-object-layout-flags-version-offset
 abi-object-layout-field-count-offset
 abi-object-layout-bitmap-ptr-offset
 abi-type-desc-kinds
 abi-type-desc-kind?
 abi-type-desc-kind-code
 abi-type-desc-nptr-dynamic
 abi-type-desc-nptr-nfree
 abi-type-desc-nptr-fields
 abi-type-desc-nptr-explicit
 abi-type-desc-ptr-explicit
 abi-scheme-metadata-version
 abi-gc-info-version
 abi-type-desc-version
 abi-object-layout-version
 abi-gc-info-site-kind-call-return
 abi-gc-info-site-kind-alloc-slow-resume
 abi-gc-info-site-kind-continuation-capture
 abi-gc-info-site-kind-interrupt-polling
 abi-gc-info-site-kind-ffi-boundary
 abi-make-gc-info-flags-version
 abi-make-type-desc-kind-flags-version
 abi-scheme-frame-slot-offset
 abi-scheme-frame-size-for-slots

 ;; runtime context / semispace / roots / fatal exits
 abi-scheme-context-bytes
 abi-ctx-from-start-offset abi-ctx-from-end-offset
 abi-ctx-to-start-offset abi-ctx-to-end-offset
 abi-ctx-globals-start-offset abi-ctx-globals-end-offset
 abi-ctx-constants-start-offset abi-ctx-constants-end-offset
 abi-ctx-extra-roots-start-offset abi-ctx-extra-roots-end-offset
 abi-ctx-symbol-table-offset abi-ctx-current-exception-offset
 abi-ctx-current-parameters-offset abi-ctx-gc-count-offset
 abi-ctx-type-desc-table-offset abi-ctx-metadata-version-offset
 abi-scheme-code-table-entry-bytes
 abi-scheme-code-table-start-offset
 abi-scheme-code-table-end-offset
 abi-scheme-code-table-code-desc-offset
 abi-scheme-code-table-flags-offset
 abi-exit-type abi-exit-arity abi-exit-arithmetic-overflow
 abi-exit-alloc-exhausted abi-exit-heap-corrupt abi-exit-invalid-tag)

(define scheme-abi-version 'scheme-abi-v1)

;; ---------------------------------------------------------------------------
;; tags and immediates (design/scheme-abi.md §3)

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
;; object header (design/scheme-abi.md §4.1)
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
;; type codes and descriptors (design/scheme-abi.md §4.2)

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
;; field offsets and sizes (design/scheme-abi.md §4.2)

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
;; slot classes (design/scheme-abi.md §5)

(define abi-slot-classes '(raw ptr value))

(define (abi-slot-class? x) (and (memq x abi-slot-classes) #t))

;; ---------------------------------------------------------------------------
;; scheme v2 frame header (design/scheme-abi.md §6.1, design/scheme-gc.md §3.1)
;; rt keeps abi-frame-header-bytes = 16; scheme uses these constants.
(define abi-scheme-frame-header-bytes 24)
(define abi-scheme-frame-return-offset 0)
(define abi-scheme-frame-parent-offset 8)
(define abi-scheme-frame-return-gc-info-offset 16)

;; version tags for v2 metadata
(define abi-scheme-metadata-version 2)
(define abi-gc-info-version 2)
(define abi-type-desc-version 2)
(define abi-object-layout-version 2)

;; code metadata descriptors (design/scheme-abi.md §6.2/§6.3)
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

;; frame-layout descriptor (design/scheme-gc.md §4.3, 112B)
;; +0 frame-size, +8 align, +16 slot-count, +24 n-param, +32 param-slots ptr,
;; +40 flags_version, +48 ptr-base, +56 ptr-count, +64 raw-base, +72 raw-count,
;; +80 value-base, +88 value-count, +96 class-bitmap ptr, +104 reserved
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

;; gc_info descriptor (48B, per safepoint; design/scheme-gc.md §4.1)
(define abi-gc-info-bytes 48)
(define abi-gc-info-flags-version-offset 0)
(define abi-gc-info-flags-offset 0)
(define abi-gc-info-live-mask-ptr-offset 8)
(define abi-gc-info-live-mask-offset 8)
(define abi-gc-info-frame-layout-ptr-offset 16)
(define abi-gc-info-frame-layout-offset 16)
(define abi-gc-info-aux-ptr-offset 24)
(define abi-gc-info-aux-offset 24)
(define abi-gc-info-resume-pc-offset 32)
(define abi-gc-info-reserved-offset 40)
(define abi-live-mask-word-bytes 8)

(define abi-gc-info-site-kind-call-return 1)
(define abi-gc-info-site-kind-alloc-slow-resume 2)
(define abi-gc-info-site-kind-continuation-capture 3)
(define abi-gc-info-site-kind-interrupt-polling 4)
(define abi-gc-info-site-kind-ffi-boundary 5)

;; low 32 bits = metadata version, bits 32..39 = site kind, upper bits flags.
(define (abi-make-gc-info-flags-version kind [flags 0])
  (unless (and (exact-integer? kind) (<= 0 kind 255))
    (raise-argument-error 'abi-make-gc-info-flags-version "site kind 0..255" kind))
  (unless (and (exact-integer? flags) (<= 0 flags #xffffff))
    (raise-argument-error 'abi-make-gc-info-flags-version "24-bit flags" flags))
  (bitwise-ior abi-gc-info-version
               (arithmetic-shift kind 32)
               (arithmetic-shift flags 40)))

(define abi-code-map-count-bytes 8)
(define abi-code-map-entry-bytes 16)
(define abi-code-map-entry-pc-offset 0)
(define abi-code-map-entry-mask-offset 8)
(define abi-code-map-mask-word-bytes 8)

;; type-desc descriptor (56B; design/scheme-gc.md §4.5)
(define abi-type-desc-bytes 56)
(define abi-type-desc-type-offset 0)
(define abi-type-desc-kind-offset 8)
(define abi-type-desc-kind-flags-version-offset 8)
(define abi-type-desc-ptr-off-offset 16)
(define abi-type-desc-n-ptr-offset 24)
(define abi-type-desc-name-offset 32)
(define abi-type-desc-layout-ptr-offset 40)
(define abi-type-desc-layout-offset 40)
(define abi-type-desc-reserved-offset 48)

;; object_layout descriptor (24B; design/scheme-gc.md §4.5)
(define abi-object-layout-bytes 24)
(define abi-object-layout-flags-version-offset 0)
(define abi-object-layout-field-count-offset 8)
(define abi-object-layout-bitmap-ptr-offset 16)

;; low 32 bits = kind code, upper 32 bits = type-desc version.
(define (abi-make-type-desc-kind-flags-version kind)
  (unless (and (exact-integer? kind) (<= 0 kind #xffffffff))
    (raise-argument-error 'abi-make-type-desc-kind-flags-version "kind code" kind))
  (bitwise-ior kind (arithmetic-shift abi-type-desc-version 32)))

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
;; runtime context, semispace GC roots and code table (design/scheme-gc.md)

(define abi-scheme-context-bytes 128)
(define abi-ctx-from-start-offset 0)
(define abi-ctx-from-end-offset 8)
(define abi-ctx-to-start-offset 16)
(define abi-ctx-to-end-offset 24)
(define abi-ctx-globals-start-offset 32)
(define abi-ctx-globals-end-offset 40)
(define abi-ctx-constants-start-offset 48)
(define abi-ctx-constants-end-offset 56)
(define abi-ctx-extra-roots-start-offset 64)
(define abi-ctx-extra-roots-end-offset 72)
(define abi-ctx-symbol-table-offset 80)
(define abi-ctx-current-exception-offset 88)
(define abi-ctx-current-parameters-offset 96)
(define abi-ctx-gc-count-offset 104)
(define abi-ctx-type-desc-table-offset 112)
(define abi-ctx-metadata-version-offset 120)

;; scheme code table: count b64, then entries sorted by start PC.
;; entry: +0 start_pc, +8 end_pc, +16 code_desc, +24 flags
(define abi-scheme-code-table-entry-bytes 32)
(define abi-scheme-code-table-start-offset 0)
(define abi-scheme-code-table-end-offset 8)
(define abi-scheme-code-table-code-desc-offset 16)
(define abi-scheme-code-table-flags-offset 24)

;; Fatal exit codes written through the boot trap adapter (R-rv = status).
(define abi-exit-type 12)
(define abi-exit-arity 13)
(define abi-exit-arithmetic-overflow 14)
(define abi-exit-alloc-exhausted 16)
(define abi-exit-heap-corrupt 17)
(define abi-exit-invalid-tag 18)

;; scheme v2 frame slot addressing helpers (slot i = 24 + 8*i, frame 16-aligned)
(define (abi-scheme-frame-slot-offset index)
  (unless (exact-nonnegative-integer? index)
    (raise-argument-error 'abi-scheme-frame-slot-offset
                          "nonnegative frame slot index" index))
  (+ abi-scheme-frame-header-bytes (* 8 index)))

(define (abi-scheme-frame-size-for-slots slot-count)
  (unless (exact-nonnegative-integer? slot-count)
    (raise-argument-error 'abi-scheme-frame-size-for-slots
                          "nonnegative slot count" slot-count))
  (define raw (+ abi-scheme-frame-header-bytes (* 8 slot-count)))
  (define r (modulo raw 16))
  (if (zero? r) raw (+ raw (- 16 r))))


;; ---------------------------------------------------------------------------
;; scheme value constructors/predicates

(define (scheme-make-fixnum n)
  (unless (and (exact-integer? n)
               (>= n abi-fixnum-least)
               (<= n abi-fixnum-greatest))
    (raise-argument-error 'scheme-make-fixnum "signed 61-bit fixnum" n))
  (bitwise-ior (arithmetic-shift n abi-tag-bits) abi-tag-fixnum))

(define (scheme-fixnum? v)
  (and (exact-integer? v)
       (= (bitwise-and v abi-tag-mask) abi-tag-fixnum)))

(define (scheme-fixnum-value v)
  (unless (scheme-fixnum? v)
    (raise-argument-error 'scheme-fixnum-value "tagged scheme fixnum" v))
  (arithmetic-shift v (- abi-tag-bits)))

(define (scheme-make-char code)
  (unless (and (exact-integer? code)
               (<= 0 code #x10FFFF)
               (not (<= #xD800 code #xDFFF)))
    (raise-argument-error 'scheme-make-char
                          "Unicode scalar value 0..0x10FFFF (non-surrogate)" code))
  (bitwise-ior (arithmetic-shift code abi-tag-bits) abi-tag-char))

(define (scheme-char? v)
  (and (exact-integer? v)
       (= (bitwise-and v abi-tag-mask) abi-tag-char)))

(define (scheme-char-code v)
  (unless (scheme-char? v)
    (raise-argument-error 'scheme-char-code "tagged scheme char" v))
  (arithmetic-shift v (- abi-tag-bits)))

(define (scheme-make-foreign-pointer addr)
  (unless (and (exact-integer? addr)
               (positive? addr)
               (zero? (modulo addr 8)))
    (raise-argument-error 'scheme-make-foreign-pointer
                          "positive 8-byte aligned raw address" addr))
  (bitwise-ior addr abi-tag-foreign-pointer))

(define (scheme-foreign-pointer? v)
  (and (exact-integer? v)
       (= (bitwise-and v abi-tag-mask) abi-tag-foreign-pointer)))

(define (scheme-foreign-address v)
  (unless (scheme-foreign-pointer? v)
    (raise-argument-error 'scheme-foreign-address
                          "tagged scheme foreign pointer" v))
  (bitwise-and v (bitwise-not abi-tag-mask)))
