#lang racket/base

;; Scheme value/object/frame-metadata ABI constants (RV64).
;;
;; rt has its own raw ABI in raw.rkt / design/rt-abi.md.  This module is the
;; scheme world's ABI source; shared legacy layout.rkt re-exports both sides.

(provide scheme-abi-version
         scheme-make-fixnum scheme-fixnum? scheme-fixnum-value
         scheme-make-char scheme-char? scheme-char-code
         scheme-make-symbol-id scheme-symbol-id? scheme-symbol-id-value
         scheme-make-foreign-pointer scheme-foreign-pointer?
         scheme-foreign-address
 ;; tags / immediates
 abi-tag-bits abi-tag-mask abi-tag-shift
 abi-tag-heap-pointer abi-tag-fixnum abi-tag-char abi-tag-immediate
 abi-tag-foreign-pointer abi-tag-symbol abi-tag-reserved-min abi-tag-reserved-max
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
 abi-object-flags abi-object-flag-immutable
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
 abi-string-header-bytes abi-string-length-offset abi-string-bytes-offset
 abi-string-data-offset abi-string-zero-bytes-offset
 abi-symbol-name-offset abi-symbol-hash-offset
 abi-vector-data-offset
 abi-bytevector-header-bytes abi-bytevector-length-offset
 abi-bytevector-data-offset
 abi-hash-size abi-hash-buckets-offset abi-hash-count-offset abi-hash-mode-offset
 abi-record-fields-offset
 abi-type-descriptor-name
 abi-prompt-size abi-prompt-tag-offset abi-prompt-handler-offset
 abi-prompt-parent-offset abi-prompt-outer-k-offset
 abi-prompt-entry-winders-offset abi-prompt-reserved-value-offset
 abi-prompt-boundary-flags-offset
 abi-prompt-barrier-frame-bytes abi-prompt-barrier-prompt-offset
 abi-mark-size abi-mark-key-offset abi-mark-val-offset abi-mark-next-offset
 abi-values-header-bytes abi-values-count-offset abi-values-data-offset
 abi-winder-size abi-winder-before-offset abi-winder-after-offset
 abi-winder-parent-offset abi-winder-origin-offset abi-winder-depth-offset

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
 abi-code-desc-reserved-offset
 abi-code-desc-arity-flags-offset
 abi-code-desc-min-nparam-offset
 abi-code-desc-arity-normal
 abi-code-desc-arity-variadic
 abi-code-desc-name-offset
 abi-code-desc-reserved-tail-offset
 abi-max-extra-args
 abi-gc-info-bytes
 abi-gc-info-live-mask-ptr-offset
 abi-gc-info-live-mask-offset
 abi-gc-info-slot-count-offset
 abi-gc-info-site-kind-offset
 abi-gc-info-resume-pc-offset
 abi-gc-info-reserved-offset
 abi-gc-info-aux-base-offset
 abi-live-mask-word-bytes
 abi-frame-aux-slot-count
 abi-frame-mark-slot-delta
 abi-frame-frame-id-slot-delta
 abi-type-desc-bytes
 abi-type-desc-type-offset
 abi-type-desc-kind-offset
 abi-type-desc-ptr-off-offset
 abi-type-desc-n-ptr-offset
 abi-type-desc-name-offset
 abi-type-desc-layout-ptr-offset
 abi-type-desc-layout-offset
 abi-type-desc-reserved-offset
 abi-object-layout-bytes
 abi-object-layout-reserved-offset
 abi-object-layout-field-count-offset
 abi-object-layout-bitmap-ptr-offset
 abi-type-desc-kinds
 abi-type-desc-kind?
 abi-type-desc-kind-code
 abi-type-desc-kind-normal
 abi-type-desc-kind-pair
 abi-type-desc-kind-string
 abi-type-desc-kind-symbol
 abi-type-desc-kind-vector
 abi-type-desc-kind-bytevector
 abi-type-desc-kind-closure
 abi-type-desc-kind-box
 abi-type-desc-kind-continuation
 abi-type-desc-kind-prompt
 abi-type-desc-kind-stack-snapshot
 abi-type-desc-kind-record
 abi-type-desc-kind-winder
 abi-type-desc-kind-mark
 abi-type-desc-kind-values
 abi-type-desc-nptr-dynamic
 abi-type-desc-nptr-nfree
 abi-type-desc-nptr-fields
 abi-type-desc-nptr-explicit
 abi-type-desc-ptr-explicit
 abi-gc-info-site-kind-call-return
 abi-gc-info-site-kind-alloc-slow-resume
 abi-gc-info-site-kind-continuation-capture
 abi-gc-info-site-kind-interrupt-polling
 abi-gc-info-site-kind-ffi-boundary
 abi-gc-info-site-kind-prompt-boundary
 abi-scheme-frame-slot-offset
 abi-scheme-frame-size-for-slots

 ;; continuation / stack-snapshot layout (design/scheme-abi.md §7.2/§10.1)
 abi-continuation-fixed-bytes
 abi-continuation-kind-flags-offset
 abi-continuation-resume-pc-offset
 abi-continuation-resume-gc-info-offset
 abi-continuation-top-snapshot-offset
 abi-continuation-top-sfp-offset
 abi-continuation-fields-offset
 abi-continuation-dynamic-state-offset
 abi-continuation-prompt-chain-offset
 abi-continuation-winders-offset
 abi-continuation-boundary-tag-offset
 abi-continuation-reserved-state-offset
 abi-continuation-capture-bytes
 abi-continuation-flag-callcc
 abi-continuation-flag-composable
 abi-continuation-flag-escape
 abi-continuation-flag-full-boundary
 abi-continuation-flag-delimited-boundary
 abi-snapshot-link-offset
 abi-snapshot-limit-offset
 abi-snapshot-used-offset
 abi-snapshot-flags-offset
 abi-snapshot-ur-ret-addr-offset
 abi-snapshot-ur-parent-sfp-offset
 abi-snapshot-reserved-offset
 abi-snapshot-cut-sfp-offset
 abi-snapshot-flag-cut
 abi-snapshot-first-frame-offset

 ;; dead segment free-list link (stored in segment header reserved word)
 abi-segment-free-next-offset

 ;; runtime context / semispace / roots / fatal exits
 abi-scheme-context-bytes
 abi-ctx-from-start-offset abi-ctx-from-end-offset
 abi-ctx-to-start-offset abi-ctx-to-end-offset
 abi-ctx-globals-start-offset abi-ctx-globals-end-offset
 abi-ctx-constants-start-offset abi-ctx-constants-end-offset
 abi-ctx-extra-roots-start-offset abi-ctx-extra-roots-end-offset
 abi-ctx-runtime-roots-start-offset abi-ctx-runtime-roots-end-offset
 abi-ctx-symbol-table-offset abi-ctx-current-exception-offset
 abi-ctx-current-parameters-offset abi-ctx-gc-count-offset
 abi-ctx-type-desc-table-offset abi-ctx-current-prompt-offset
 abi-ctx-current-winders-offset abi-ctx-reserved-root-offset
 abi-exit-type abi-exit-arity abi-exit-arithmetic-overflow
 abi-exit-alloc-exhausted abi-exit-heap-corrupt abi-exit-invalid-tag
 abi-exit-no-prompt abi-exit-result-arity)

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
;; S4.2 interned symbol IDs: immediate payload is the unique symbol number.
;; Frame/continuation identity uses these so snapshot copying needs no heap
;; allocation and identity is a direct word comparison; human-readable names
;; live in the symbol table.
(define abi-tag-symbol 5)
(define abi-tag-reserved-min 6)
(define abi-tag-reserved-max 7)
(define abi-reserved-tags '(6 7))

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
(define abi-object-flag-immutable #b00001)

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
    (stack-snapshot . 11)
    (record . 12)
    ;; extended / reserved codes continue deterministically
    (winder . 13)
    (mark . 14)
    (bignum . 15)
    (hash . 16)
    (hash-storage . 17)
    (case-closure . 18)
    (flonum . 19)
    (values . 20)
    (mark-set . 21)))

(define abi-builtin-type-max 31)

(define (abi-type-code name)
  (define hit (assq name abi-type-codes))
  (unless hit (raise-argument-error 'abi-type-code "ABI type name" name))
  (cdr hit))

(define (abi-type-name code)
  (for/first ([kv (in-list abi-type-codes)] #:when (= (cdr kv) code))
    (car kv)))

;; Descriptors describe the generic GC scan window.  Explicit types have
;; layout-specific scanners in the runtime; their descriptor kind routes them
;; there.  Active stack segments are raw arena memory and have no type code.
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
   (list 'stack-snapshot 'kind 'stack-snapshot 'ptr-off 'explicit 'n-ptr 'explicit)
   (list 'record 'kind 'record 'ptr-off 0 'n-ptr 'fields)
   (list 'winder 'kind 'winder 'ptr-off 'explicit 'n-ptr 'explicit)
   (list 'mark 'kind 'mark 'ptr-off 'explicit 'n-ptr 'explicit)
   ;; Reserved numeric/closure extension codes keep the table 1-based
   ;; contiguous (type_desc_table[type_code-1]); they are not allocated yet.
   (list 'bignum 'kind 'normal 'ptr-off 0 'n-ptr 0)
   (list 'hash 'kind 'normal 'ptr-off 0 'n-ptr 3)
   (list 'hash-storage 'kind 'normal 'ptr-off 0 'n-ptr 0)
   (list 'case-closure 'kind 'normal 'ptr-off 0 'n-ptr 0)
   (list 'flonum 'kind 'normal 'ptr-off 0 'n-ptr 0)
   (list 'values 'kind 'values 'ptr-off 'explicit 'n-ptr 'explicit)
   ;; Mark sets use the same explicit +16..size value scanner layout as values
   ;; bundles, but are a distinct ordinary object type (never a multi-value).
   (list 'mark-set 'kind 'values 'ptr-off 'explicit 'n-ptr 'explicit)))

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

(define abi-string-header-bytes 16)
(define abi-string-length-offset 8)
(define abi-string-bytes-offset 16)
(define abi-string-data-offset 16)
(define abi-string-zero-bytes-offset 8)

(define abi-symbol-name-offset 8)
(define abi-symbol-hash-offset 16)

(define abi-vector-data-offset 8)
(define abi-bytevector-header-bytes 16)
(define abi-bytevector-length-offset 8)
(define abi-bytevector-data-offset 16)

;; Hash table object: all three payload words are scheme values (buckets vector,
;; tagged fixnum count, tagged fixnum mode).  GC generic window scans +8..+24.
(define abi-hash-size 32)
(define abi-hash-buckets-offset 8)
(define abi-hash-count-offset 16)
(define abi-hash-mode-offset 24)
(define abi-record-fields-offset 8)

;; S4 dynamic-state/control objects (design/scheme-continuation.md §2).
;; Mark objects are immutable nodes; Racket continuation marks are frame-indexed
;; (stored in per-frame metadata), so a mark node carries only key/val/next.
(define abi-prompt-size 64)
(define abi-prompt-tag-offset 8)
(define abi-prompt-handler-offset 16)
(define abi-prompt-parent-offset 24)
(define abi-prompt-outer-k-offset 32)
(define abi-prompt-entry-winders-offset 40)
(define abi-prompt-reserved-value-offset 48)
(define abi-prompt-boundary-flags-offset 56)
;; S4.2 prompt barrier frame: ordinary 24B scheme header + fixed slot0 prompt
;; object (frame size align16(24 + 8*1) = 32; slot0 at +24).
(define abi-prompt-barrier-frame-bytes 32)
(define abi-prompt-barrier-prompt-offset 24)

(define abi-mark-size 32)
(define abi-mark-key-offset 8)
(define abi-mark-val-offset 16)
(define abi-mark-next-offset 24)

;; values bundle (design/scheme-continuation.md §5.3): +8 raw count, +16 values...
(define abi-values-header-bytes 16)
(define abi-values-count-offset 8)
(define abi-values-data-offset 16)
(define abi-winder-size 48)
(define abi-winder-before-offset 8)
(define abi-winder-after-offset 16)
(define abi-winder-parent-offset 24)
;; origin preserves dynamic-extent identity when a relative chain node is
;; cloned for a continuation (null on ordinary winders).
(define abi-winder-origin-offset 32)
(define abi-winder-depth-offset 40)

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

;; code metadata descriptors (design/scheme-abi.md §6.2/§6.3)
(define abi-code-desc-bytes 64)
(define abi-code-desc-entry-offset 0)
(define abi-code-desc-frame-size-offset 8)
(define abi-code-desc-nparam-offset 16)
(define abi-code-desc-param-slots-offset 24)
;; Reserved code-desc words are now assigned: +32 arity flags, +40 minimum
;; nparam for variadic closures.  Normal closures keep flags=0 and exact arity.
(define abi-code-desc-reserved-offset 32)
(define abi-code-desc-arity-flags-offset 32)
(define abi-code-desc-min-nparam-offset 40)
(define abi-code-desc-arity-normal 0)
(define abi-code-desc-arity-variadic 1)
(define abi-max-extra-args 8)
(define abi-code-desc-name-offset 48)
(define abi-code-desc-reserved-tail-offset 56)

;; gc_info descriptor (48B, per safepoint; design/scheme-gc.md §3.3)
;; +0 live_mask_ptr, +8 slot_count, +16 site_kind, +24 resume_pc, +32..47 reserved
(define abi-gc-info-bytes 48)
(define abi-gc-info-live-mask-ptr-offset 0)
(define abi-gc-info-live-mask-offset 0)
(define abi-gc-info-slot-count-offset 8)
(define abi-gc-info-site-kind-offset 16)
(define abi-gc-info-resume-pc-offset 24)
(define abi-gc-info-reserved-offset 32)
;; S4.2 frame metadata: +32 reserved word carries aux_slot_base = nparams so
;; frame walkers can locate the hidden mark_map / frame_id slots.
(define abi-gc-info-aux-base-offset 32)
(define abi-live-mask-word-bytes 8)

;; S4.2 hidden frame slots (design/scheme-continuation.md §2.4):
;; slot nparams = mark_map value root; slot nparams+1 = frame_id interned symbol ID.
(define abi-frame-aux-slot-count 2)
(define abi-frame-mark-slot-delta 0)
(define abi-frame-frame-id-slot-delta 1)

(define abi-gc-info-site-kind-call-return 1)
(define abi-gc-info-site-kind-alloc-slow-resume 2)
(define abi-gc-info-site-kind-continuation-capture 3)
(define abi-gc-info-site-kind-interrupt-polling 4)
(define abi-gc-info-site-kind-ffi-boundary 5)
(define abi-gc-info-site-kind-prompt-boundary 6)

;; type-desc descriptor (56B; design/scheme-gc.md §2.2)
(define abi-type-desc-bytes 56)
(define abi-type-desc-type-offset 0)
(define abi-type-desc-kind-offset 8)
(define abi-type-desc-ptr-off-offset 16)
(define abi-type-desc-n-ptr-offset 24)
(define abi-type-desc-name-offset 32)
(define abi-type-desc-layout-ptr-offset 40)
(define abi-type-desc-layout-offset 40)
(define abi-type-desc-reserved-offset 48)

;; object_layout descriptor (24B; design/scheme-gc.md §2.2)
(define abi-object-layout-bytes 24)
(define abi-object-layout-reserved-offset 0)
(define abi-object-layout-field-count-offset 8)
(define abi-object-layout-bitmap-ptr-offset 16)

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
    (stack-snapshot . 10)
    (record . 11)
    (winder . 12)
    (mark . 13)
    (values . 14)))
(define (abi-type-desc-kind? x) (and (assq x abi-type-desc-kinds) #t))
(define (abi-type-desc-kind-code name)
  (define hit (assq name abi-type-desc-kinds))
  (unless hit (raise-argument-error 'abi-type-desc-kind-code "type-desc kind" name))
  (cdr hit))
(define abi-type-desc-kind-normal (abi-type-desc-kind-code 'normal))
(define abi-type-desc-kind-pair (abi-type-desc-kind-code 'pair))
(define abi-type-desc-kind-string (abi-type-desc-kind-code 'utf-string))
(define abi-type-desc-kind-symbol (abi-type-desc-kind-code 'symbol))
(define abi-type-desc-kind-vector (abi-type-desc-kind-code 'vector))
(define abi-type-desc-kind-bytevector (abi-type-desc-kind-code 'bytevector))
(define abi-type-desc-kind-closure (abi-type-desc-kind-code 'closure))
(define abi-type-desc-kind-box (abi-type-desc-kind-code 'box))
(define abi-type-desc-kind-continuation (abi-type-desc-kind-code 'continuation))
(define abi-type-desc-kind-prompt (abi-type-desc-kind-code 'prompt))
(define abi-type-desc-kind-stack-snapshot (abi-type-desc-kind-code 'stack-snapshot))
(define abi-type-desc-kind-record (abi-type-desc-kind-code 'record))
(define abi-type-desc-kind-winder (abi-type-desc-kind-code 'winder))
(define abi-type-desc-kind-mark (abi-type-desc-kind-code 'mark))
(define abi-type-desc-kind-values (abi-type-desc-kind-code 'values))

;; dynamic n-ptr / explicit encodings
(define abi-type-desc-nptr-dynamic -1)
(define abi-type-desc-nptr-nfree -2)
(define abi-type-desc-nptr-fields -3)
(define abi-type-desc-nptr-explicit -4)
(define abi-type-desc-ptr-explicit -1)

;; ---------------------------------------------------------------------------
;; continuation / stack-snapshot layouts (design/scheme-abi.md §7.2/§10.1)

(define abi-continuation-fixed-bytes 48)
(define abi-continuation-kind-flags-offset 8)
(define abi-continuation-resume-pc-offset 16)
(define abi-continuation-resume-gc-info-offset 24)
(define abi-continuation-top-snapshot-offset 32)
(define abi-continuation-top-sfp-offset 40)
(define abi-continuation-fields-offset 48)
;; S4 dynamic state: trailing value fields hold the captured prompt state,
;; captured winder state, the delimiter/boundary tag, and one reserved value.
;; Captured continuations allocate fixed fields + four value words; GC scans
;; +48..size as values.  Marks are frame-indexed (stored in frames), not here.
(define abi-continuation-dynamic-state-offset 48)
(define abi-continuation-prompt-chain-offset 48)
(define abi-continuation-winders-offset 56)
(define abi-continuation-boundary-tag-offset 64)
(define abi-continuation-reserved-state-offset 72)
(define abi-continuation-capture-bytes 80)

(define abi-continuation-flag-callcc 1)
(define abi-continuation-flag-composable 2)
(define abi-continuation-flag-escape 4)
(define abi-continuation-flag-full-boundary 8)
(define abi-continuation-flag-delimited-boundary 16)

(define abi-snapshot-link-offset 8)
(define abi-snapshot-limit-offset 16)
(define abi-snapshot-used-offset 24)
(define abi-snapshot-flags-offset 32)
(define abi-snapshot-ur-ret-addr-offset 40)
(define abi-snapshot-ur-parent-sfp-offset 48)
(define abi-snapshot-reserved-offset 56)
(define abi-snapshot-cut-sfp-offset 56)
(define abi-snapshot-first-frame-offset 64)
;; Snapshot flags share the segment flags word layout; cut snapshots are the
;; bottom of a delimited slice and never carry the boot bottom flag (2).
(define abi-snapshot-flag-cut 4)

;; Free dead segments are linked through their reserved header word (56).
;; The word is cleared when a segment is allocated as an active frame segment.
(define abi-segment-free-next-offset 56)

;; ---------------------------------------------------------------------------
;; runtime context, semispace GC roots (design/scheme-gc.md)

(define abi-scheme-context-bytes 160)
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
(define abi-ctx-runtime-roots-start-offset 80)
(define abi-ctx-runtime-roots-end-offset 88)
(define abi-ctx-symbol-table-offset 96)
(define abi-ctx-current-exception-offset 104)
(define abi-ctx-current-parameters-offset 112)
(define abi-ctx-gc-count-offset 120)
(define abi-ctx-type-desc-table-offset 128)
(define abi-ctx-current-prompt-offset 136)
(define abi-ctx-current-winders-offset 144)
(define abi-ctx-reserved-root-offset 152)

;; Fatal exit codes written through the boot trap adapter (R-rv = status).
(define abi-exit-type 12)
(define abi-exit-arity 13)
(define abi-exit-arithmetic-overflow 14)
(define abi-exit-alloc-exhausted 16)
(define abi-exit-heap-corrupt 17)
(define abi-exit-invalid-tag 18)
;; Language-level control error until the Scheme condition system lands.
(define abi-exit-no-prompt 19)
;; Single-value context received a zero/multiple-values bundle.
(define abi-exit-result-arity 20)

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

(define (scheme-make-symbol-id id)
  (unless (and (exact-nonnegative-integer? id)
               (< id (expt 2 61)))
    (raise-argument-error 'scheme-make-symbol-id
                          "nonnegative 61-bit symbol id" id))
  (bitwise-ior (arithmetic-shift id abi-tag-bits) abi-tag-symbol))

(define (scheme-symbol-id? v)
  (and (exact-integer? v)
       (= (bitwise-and v abi-tag-mask) abi-tag-symbol)))

(define (scheme-symbol-id-value v)
  (unless (scheme-symbol-id? v)
    (raise-argument-error 'scheme-symbol-id-value "interned symbol id" v))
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
