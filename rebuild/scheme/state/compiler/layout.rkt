#lang racket/base

;; Scheme runtime/state layout ABI (compiler-side single source).
;;
;; Every layout fact is declared once in the tables below.  The table macros
;; expand them into ordinary bindings, offset lookup alists/procedures, and
;; printable registry entries.  The runtime ABI headers (`value-abi.rt`,
;; `state-abi.rt`) are generated from these tables by `layout-runtime.rkt`
;; and checked by the golden test; the frozen cross-world raw block layout
;; (world-context / init-desc) is owned by `rt/compiler/core/rt-abi.rkt` and
;; imported here rather than restated numerically.

(provide
 ;; value immediates / tagging
 scheme-imm-false scheme-imm-true scheme-imm-null
 scheme-imm-eof scheme-imm-undefined scheme-imm-unspecified
 scheme-imm-tombstone scheme-fixnum-tag scheme-char-tag
 scheme-immediate-tag scheme-fixnum-zero scheme-fixnum-one
 scheme-tag-bits scheme-tag-mask
 scheme-tag-fixnum scheme-tag-char scheme-tag-immediate
 ;; object header + canonical type codes
 object-header-size object-header-word
 object-size-shift object-type-shift object-type-mask
 type-pair type-string type-string-zero type-symbol type-vector
 type-bytevector type-closure type-box type-continuation type-prompt
 type-segment type-record type-winder type-mark type-bignum type-hash
 type-hash-storage type-case-closure
 pair-size pair-car-off pair-cdr-off pair-header-word
 vector-data-off bytevector-data-off record-fields-off
 string-length-off string-bytes-off string-zero-bytes-off
 ;; closure/symbol/box/bignum/hash layouts
 closure-header-size closure-code-desc-off closure-free-off
 symbol-size symbol-name-off symbol-hash-off
 box-size box-value-off
 bignum-sign-off bignum-length-off bignum-limbs-off
 hash-handle-size hash-handle-mode-off hash-handle-storage-off
 hash-storage-capacity-off hash-storage-live-off hash-storage-entries-off
 hash-entry-size hash-entry-key-off hash-entry-val-off
 hash-mode-mask hash-immutable-bit
 ;; control state objects
 continuation-size continuation-kind-off continuation-stack-off
 continuation-off-off continuation-top-off continuation-resume-off
 continuation-flags-off continuation-tag-off continuation-prompt-chain-off
 continuation-winders-off continuation-marks-off continuation-mark-splice-off
 cont-flag-root-boundary cont-flag-used
 prompt-size prompt-tag-off prompt-handler-off prompt-parent-off
 prompt-winders-off prompt-marks-off prompt-seg-off prompt-sfp-off
 prompt-resume-off prompt-flags-off
 winder-size winder-pre-off winder-post-off winder-parent-off winder-depth-off
 mark-size mark-key-off mark-val-off mark-parent-off
 compose-entry-size compose-entry-target-off compose-entry-cont-off
 compose-entry-prev-off
 ;; segment / snapshot headers
 segment-header-size segment-link-off segment-owner-off segment-limit-off
 segment-used-off segment-flags-off segment-ur-ret-off segment-ur-parent-off
 segment-first-frame-off segment-flag-bottom segment-flag-frozen
 snapshot-header-size snapshot-link-off snapshot-owner-off
 snapshot-limit-off snapshot-used-off snapshot-flags-off
 snapshot-free-next snapshot-live-flag snapshot-default-flags
 snapshot-reserved0-off snapshot-reserved1-off
 ;; per-call boundary-state (64B)
 boundary-state-size boundary-state-type boundary-state-offsets boundary-state-offset
 bs-live-map bs-ctx bs-scheme-seg bs-scheme-slim bs-scheme-sfp
 bs-scheme-heap-lim bs-scheme-heap-ap bs-reserved bs-size
 ;; world-context (208B; trailing 8B pad keeps 16B alignment)
 world-context-size world-context-offsets world-context-offset
 wc-scheme-seg wc-scheme-slim wc-scheme-sfp wc-scheme-heap-lim
 wc-scheme-heap-ap wc-scheme-live-map wc-rt-seg wc-rt-slim wc-rt-sfp
 wc-rt-arena-lim wc-rt-arena-ap wc-scheme-resume wc-scheme-snapshot-base
 wc-rt-entry wc-rt-rv wc-argc wc-flags wc-rt-desc wc-scheme-code-map
 wc-scheme-underflow-entry wc-scheme-global-roots wc-scheme-runtime-state
 wc-scheme-stack-a wc-scheme-stack-b wc-scheme-stack-size
 wc-boundary-state wc-size
 ;; init-desc (176B)
 init-desc-size init-desc-offsets init-desc-offset
 idesc-entry-world idesc-entry idesc-context idesc-scheme-runtime-state
 idesc-scheme-code-map idesc-scheme-underflow-entry idesc-scheme-global-roots
 idesc-scheme-seg-arena idesc-scheme-seg-arena-end
 idesc-scheme-heap-a idesc-scheme-heap-a-end
 idesc-scheme-heap-b idesc-scheme-heap-b-end idesc-scheme-halt
 idesc-rt-stack idesc-rt-stack-end idesc-rt-arena idesc-rt-arena-end
 idesc-scheme-seg-ap idesc-scheme-seg-lim
 idesc-scheme-snapshot-arena idesc-scheme-snapshot-arena-end idesc-size
 ;; runtime-state (64B)
 runtime-state-size runtime-state-offsets runtime-state-offset
 state-heap-from state-heap-from-end state-heap-to state-heap-to-end
 state-seg-arena-ap state-seg-arena-lim state-gc-alloc
 state-snapshot-free-list state-size
 ;; GC/frame metadata binary layouts
 lm-frame-layout-off lm-frame-size lm-nslots lm-mask-words lm-mask
 fl-size fl-align fl-header fl-n-param fl-n-slots fl-params
 fl-param-entry-size fl-slot-entry-size
 fl-slot-id-off fl-slot-offset-off fl-slot-kind-off
 cm-count cm-entries cm-entry-size cm-point-off cm-lm-off
 gr-count gr-entries gr-entry-size
 cd-entry-off cd-frame-size-off cd-frame-layout-off cd-n-param-off
 cd-n-env-off cd-arity-flags-off cd-required-arity-off
 cd-n-live-maps-off cd-live-maps-off cd-live-map-entry-size
 case-desc-count-off case-desc-entries-off
 case-desc-entry-min-arity-off case-desc-entry-flags-off
 case-desc-entry-desc-off case-desc-entry-size
 case-arity-fixed case-arity-rest
 app-args-count-off app-args-entries-off app-args-entry-size
 null-immediate
 ;; printable registries for golden comparison / ABI generation
 state-layout-constants
 state-abi-constants
 value-abi-constants)

(require racket/list
         "../../../rt/compiler/core/rt-abi.rkt"
         "layout-table.rkt")

;; ---------------------------------------------------------------------------
;; value immediates / tagging helpers

(define (scheme-tag-immediate i) (bitwise-ior (arithmetic-shift i 3) 3))
(define (scheme-tag-fixnum n) (bitwise-ior (arithmetic-shift n 3) 1))
(define (scheme-tag-char cp) (bitwise-ior (arithmetic-shift cp 3) 2))

;; Object header word: [63:40] size, [39:16] type, [15:8] gc,
;; [7:3] flags, [2:0] 000.
(define (object-header-word size type flags)
  (bitwise-ior (arithmetic-shift size 40)
               (arithmetic-shift type 16)
               (arithmetic-shift flags 3)))

;; ---------------------------------------------------------------------------
;; scalar layout constants (one canonical declaration table)

(define-layout-scalars layout-scalar-table
  ;; value immediates / tags
  (scheme-imm-false 3)
  (scheme-imm-true 11)
  (scheme-imm-null 19)
  (scheme-imm-eof 27)
  (scheme-imm-undefined 35)
  (scheme-imm-unspecified 43)
  (scheme-imm-tombstone 51)
  (null-immediate scheme-imm-null)
  (scheme-fixnum-tag 1)
  (scheme-char-tag 2)
  (scheme-immediate-tag 3)
  (scheme-fixnum-zero 1)
  (scheme-fixnum-one 9)
  (scheme-tag-bits 3)
  (scheme-tag-mask 7)
  ;; object header / type codes
  (object-header-size 8)
  (object-size-shift 40)
  (object-type-shift 16)
  (object-type-mask #xffffff)
  (type-pair 1)
  (type-string 2)
  (type-string-zero 3)
  (type-symbol 4)
  (type-vector 5)
  (type-bytevector 6)
  (type-closure 7)
  (type-box 8)
  (type-continuation 9)
  (type-prompt 10)
  (type-segment 11)
  (type-record 12)
  (type-winder 13)
  (type-mark 14)
  (type-bignum 15)
  (type-hash 16)
  (type-hash-storage 17)
  (type-case-closure 18)
  ;; object layouts
  (pair-size 24)
  (pair-car-off 8)
  (pair-cdr-off 16)
  (pair-header-word (object-header-word pair-size type-pair 0))
  (vector-data-off 8)
  (bytevector-data-off 8)
  (record-fields-off 8)
  (string-length-off 8)
  (string-bytes-off 12)
  (string-zero-bytes-off 8)
  (closure-header-size 16)
  (closure-code-desc-off 8)
  (closure-free-off 16)
  (symbol-size 24)
  (symbol-name-off 8)
  (symbol-hash-off 16)
  (box-size 16)
  (box-value-off 8)
  (bignum-sign-off 8)
  (bignum-length-off 16)
  (bignum-limbs-off 24)
  (hash-handle-size 24)
  (hash-handle-mode-off 8)
  (hash-handle-storage-off 16)
  (hash-storage-capacity-off 8)
  (hash-storage-live-off 16)
  (hash-storage-entries-off 24)
  (hash-entry-size 16)
  (hash-entry-key-off 0)
  (hash-entry-val-off 8)
  (hash-mode-mask 3)
  (hash-immutable-bit 256)
  ;; control state objects
  (continuation-size 96)
  (continuation-tag-off 8)
  (continuation-prompt-chain-off 16)
  (continuation-winders-off 24)
  (continuation-marks-off 32)
  (continuation-mark-splice-off 40)
  (continuation-kind-off 48)
  (continuation-stack-off 56)
  (continuation-off-off 64)
  (continuation-top-off 72)
  (continuation-resume-off 80)
  (continuation-flags-off 88)
  (cont-flag-root-boundary 1)
  (cont-flag-used 2)
  (prompt-size 80)
  (prompt-tag-off 8)
  (prompt-handler-off 16)
  (prompt-parent-off 24)
  (prompt-winders-off 32)
  (prompt-marks-off 40)
  (prompt-seg-off 48)
  (prompt-sfp-off 56)
  (prompt-resume-off 64)
  (prompt-flags-off 72)
  (winder-size 40)
  (winder-pre-off 8)
  (winder-post-off 16)
  (winder-parent-off 24)
  (winder-depth-off 32)
  (mark-size 32)
  (mark-key-off 8)
  (mark-val-off 16)
  (mark-parent-off 24)
  (compose-entry-size 32)
  (compose-entry-target-off 8)
  (compose-entry-cont-off 16)
  (compose-entry-prev-off 24)
  ;; segment / snapshot headers
  (segment-header-size 64)
  (segment-link-off 0)
  (segment-owner-off 8)
  (segment-limit-off 16)
  (segment-used-off 24)
  (segment-flags-off 32)
  (segment-ur-ret-off 40)
  (segment-ur-parent-off 48)
  (segment-first-frame-off 64)
  (segment-flag-bottom 1)
  (segment-flag-frozen 2)
  (snapshot-header-size 64)
  (snapshot-link-off 0)
  (snapshot-owner-off 8)
  (snapshot-limit-off 16)
  (snapshot-used-off 24)
  (snapshot-flags-off 32)
  (snapshot-free-next 40)
  (snapshot-live-flag 4)
  (snapshot-default-flags
   (bitwise-ior segment-flag-bottom segment-flag-frozen))
  (snapshot-reserved0-off 48)
  (snapshot-reserved1-off 56)
  ;; runtime-facing segment aliases
  (seg-link segment-link-off)
  (seg-owner segment-owner-off)
  (seg-limit segment-limit-off)
  (seg-used segment-used-off)
  (seg-flags segment-flags-off)
  (seg-ur-ret segment-ur-ret-off)
  (seg-ur-parent segment-ur-parent-off)
  (seg-first-frame segment-first-frame-off)
  ;; GC/frame/code metadata binary layouts
  (lm-frame-layout-off 0)
  (lm-frame-size 8)
  (lm-nslots 16)
  (lm-mask-words 24)
  (lm-mask 32)
  (fl-size 0)
  (fl-align 8)
  (fl-header 16)
  (fl-n-param 24)
  (fl-n-slots 32)
  (fl-params 40)
  (fl-param-entry-size 32)
  (fl-slot-entry-size 40)
  (fl-slot-id-off 0)
  (fl-slot-offset-off 8)
  (fl-slot-kind-off 16)
  (cm-count 0)
  (cm-entries 8)
  (cm-entry-size 16)
  (cm-point-off 0)
  (cm-lm-off 8)
  (gr-count 0)
  (gr-entries 8)
  (gr-entry-size 8)
  (cd-entry-off 0)
  (cd-frame-size-off 8)
  (cd-frame-layout-off 16)
  (cd-n-param-off 24)
  (cd-n-env-off 32)
  (cd-arity-flags-off 40)
  (cd-required-arity-off 48)
  (cd-n-live-maps-off 56)
  (cd-live-maps-off 64)
  (cd-live-map-entry-size 16)
  (case-desc-count-off 0)
  (case-desc-entries-off 8)
  (case-desc-entry-min-arity-off 0)
  (case-desc-entry-flags-off 8)
  (case-desc-entry-desc-off 16)
  (case-desc-entry-size 24)
  (case-arity-fixed 0)
  (case-arity-rest 1)
  (app-args-count-off 0)
  (app-args-entries-off 8)
  (app-args-entry-size 8))

;; ---------------------------------------------------------------------------
;; raw state blocks.  Shared rt-owned fields/sizes derive from rt-abi.rkt.

(define boundary-state-type '(array (bnum 64 #f) 8))

(define-layout-block
  boundary-state
  boundary-state-offsets
  boundary-state-offset
  64
  (bs-size)
  ((bs-live-map 0)
   (bs-ctx 8)
   (bs-scheme-seg 16)
   (bs-scheme-slim 24)
   (bs-scheme-sfp 32)
   (bs-scheme-heap-lim 40)
   (bs-scheme-heap-ap 48)
   (bs-reserved 56))
  ())

(define-layout-block
  world-context
  world-context-offsets
  world-context-offset
  rt-context-size
  (wc-size)
  ((wc-scheme-seg 0)
   (wc-scheme-slim 8)
   (wc-scheme-sfp 16)
   (wc-scheme-heap-lim 24)
   (wc-scheme-heap-ap 32)
   (wc-scheme-live-map 40)
   (wc-rt-seg (rt-context-offset 'rt-seg))
   (wc-rt-slim (rt-context-offset 'rt-slim))
   (wc-rt-sfp (rt-context-offset 'rt-sfp))
   (wc-rt-arena-lim (rt-context-offset 'rt-arena-lim))
   (wc-rt-arena-ap (rt-context-offset 'rt-arena-ap))
   (wc-scheme-resume 88)
   (wc-rt-entry 96)
   (wc-rt-rv 104)
   (wc-argc 112)
   (wc-flags 120)
   (wc-rt-desc 128)
   (wc-scheme-code-map 136)
   (wc-scheme-underflow-entry 144)
   (wc-scheme-global-roots 152)
   (wc-scheme-runtime-state 160)
   (wc-scheme-stack-a 168)
   (wc-scheme-stack-b 176)
   (wc-scheme-stack-size 184)
   (wc-boundary-state 192))
  ((wc-scheme-snapshot-base wc-scheme-resume)))

(define-layout-block
  init-desc
  init-desc-offsets
  init-desc-offset
  rt-init-desc-size
  (idesc-size)
  ((idesc-entry-world (rt-init-desc-offset 'entry-world))
   (idesc-entry (rt-init-desc-offset 'entry))
   (idesc-context (rt-init-desc-offset 'context))
   (idesc-scheme-runtime-state (rt-init-desc-offset 'runtime-state))
   (idesc-scheme-code-map (rt-init-desc-offset 'code-map))
   (idesc-scheme-underflow-entry (rt-init-desc-offset 'underflow-entry))
   (idesc-scheme-global-roots (rt-init-desc-offset 'global-roots))
   (idesc-scheme-seg-arena (rt-init-desc-offset 'stack-arena))
   (idesc-scheme-seg-arena-end (rt-init-desc-offset 'stack-arena-end))
   (idesc-scheme-heap-a (rt-init-desc-offset 'heap-a))
   (idesc-scheme-heap-a-end (rt-init-desc-offset 'heap-a-end))
   (idesc-scheme-heap-b (rt-init-desc-offset 'heap-b))
   (idesc-scheme-heap-b-end (rt-init-desc-offset 'heap-b-end))
   (idesc-scheme-halt (rt-init-desc-offset 'halt))
   (idesc-rt-stack (rt-init-desc-offset 'rt-stack))
   (idesc-rt-stack-end (rt-init-desc-offset 'rt-stack-end))
   (idesc-rt-arena (rt-init-desc-offset 'rt-arena))
   (idesc-rt-arena-end (rt-init-desc-offset 'rt-arena-end))
   (idesc-scheme-seg-ap (rt-init-desc-offset 'seg-ap))
   (idesc-scheme-seg-lim (rt-init-desc-offset 'seg-lim))
   (idesc-scheme-snapshot-arena (rt-init-desc-offset 'snapshot-arena))
   (idesc-scheme-snapshot-arena-end (rt-init-desc-offset 'snapshot-arena-end)))
  ())

(define-layout-block
  runtime-state
  runtime-state-offsets
  runtime-state-offset
  64
  (state-size)
  ((state-heap-from 0)
   (state-heap-from-end 8)
   (state-heap-to 16)
   (state-heap-to-end 24)
   (state-seg-arena-ap 32)
   (state-seg-arena-lim 40)
   (state-gc-alloc 48)
   (state-snapshot-free-list 56))
  ())

;; ---------------------------------------------------------------------------
;; printable registries.  `state-layout-constants` covers every declared
;; scalar and block field/alias/size; the ABI subsets are projections by name
;; only (no numeric values are restated).

(define state-layout-constants
  (append layout-scalar-table
          boundary-state-layout-entries
          world-context-layout-entries
          init-desc-layout-entries
          runtime-state-layout-entries))

(define (registry-project names [renames '()])
  (define table
    (for/hash ([p (in-list state-layout-constants)]) (values (car p) (cdr p))))
  (for/list ([name (in-list names)])
    (define target (let ([p (assq name renames)]) (if p (cdr p) name)))
    (unless (hash-has-key? table target)
      (raise-arguments-error 'state-layout
                             "ABI constant missing from layout registry"
                             "name" name "layout-name" target))
    (cons name (hash-ref table target))))

(define value-abi-renames
  '((imm-false . scheme-imm-false)
    (imm-true . scheme-imm-true)
    (imm-null . scheme-imm-null)
    (imm-eof . scheme-imm-eof)
    (imm-undefined . scheme-imm-undefined)
    (imm-unspecified . scheme-imm-unspecified)
    (imm-tombstone . scheme-imm-tombstone)
    (imm-zero . scheme-fixnum-zero)
    (imm-one . scheme-fixnum-one)
    (fixnum-tag . scheme-fixnum-tag)
    (char-tag . scheme-char-tag)
    (immediate-tag . scheme-immediate-tag)
    (tag-bits . scheme-tag-bits)
    (tag-mask . scheme-tag-mask)))

(define value-abi-constants
  (registry-project
   '(imm-false imm-true imm-null imm-eof imm-undefined imm-unspecified
     imm-tombstone imm-zero imm-one fixnum-tag char-tag immediate-tag
     tag-bits tag-mask
     type-pair type-string type-string-zero type-symbol type-vector
     type-bytevector type-closure type-box type-continuation type-prompt
     type-segment type-record type-winder type-mark type-bignum type-hash
     type-hash-storage type-case-closure
     object-header-size object-size-shift object-type-shift object-type-mask
     pair-size pair-car-off pair-cdr-off
     vector-data-off bytevector-data-off record-fields-off
     string-length-off string-bytes-off string-zero-bytes-off
     closure-header-size closure-code-desc-off closure-free-off
     symbol-size symbol-name-off symbol-hash-off
     box-size box-value-off
     bignum-sign-off bignum-length-off bignum-limbs-off
     hash-handle-size hash-handle-mode-off hash-handle-storage-off
     hash-storage-capacity-off hash-storage-live-off hash-storage-entries-off
     hash-entry-size hash-entry-key-off hash-entry-val-off
     hash-mode-mask hash-immutable-bit)
   value-abi-renames))

(define state-abi-constants
  (registry-project
   '(idesc-entry-world idesc-entry idesc-context idesc-scheme-runtime-state
     idesc-scheme-code-map idesc-scheme-underflow-entry idesc-scheme-global-roots
     idesc-scheme-seg-arena idesc-scheme-seg-arena-end idesc-scheme-heap-a
     idesc-scheme-heap-a-end idesc-scheme-heap-b idesc-scheme-heap-b-end
     idesc-scheme-halt idesc-rt-stack idesc-rt-stack-end idesc-rt-arena
     idesc-rt-arena-end idesc-scheme-seg-ap idesc-scheme-seg-lim
     idesc-scheme-snapshot-arena idesc-scheme-snapshot-arena-end idesc-size
     wc-scheme-seg wc-scheme-slim wc-scheme-sfp wc-scheme-heap-lim
     wc-scheme-heap-ap wc-scheme-live-map wc-rt-seg wc-rt-slim wc-rt-sfp
     wc-rt-arena-lim wc-rt-arena-ap wc-scheme-resume wc-scheme-snapshot-base
     wc-rt-entry wc-rt-rv wc-argc wc-flags wc-rt-desc wc-scheme-code-map
     wc-scheme-underflow-entry wc-scheme-global-roots wc-scheme-runtime-state
     wc-scheme-stack-a wc-scheme-stack-b wc-scheme-stack-size
     wc-boundary-state wc-size
     bs-live-map bs-ctx bs-scheme-seg bs-scheme-slim bs-scheme-sfp
     bs-scheme-heap-lim bs-scheme-heap-ap bs-reserved bs-size
     state-heap-from state-heap-from-end state-heap-to state-heap-to-end
     state-seg-arena-ap state-seg-arena-lim state-gc-alloc
     state-snapshot-free-list state-size
     lm-frame-layout-off lm-frame-size lm-nslots lm-mask-words lm-mask
     fl-size fl-align fl-header fl-n-param fl-n-slots fl-params
     fl-param-entry-size fl-slot-entry-size
     fl-slot-id-off fl-slot-offset-off fl-slot-kind-off
     cm-count cm-entries cm-entry-size cm-point-off cm-lm-off
     gr-count gr-entries gr-entry-size
     seg-link seg-owner seg-limit seg-used seg-flags
     seg-ur-ret seg-ur-parent seg-first-frame
     snapshot-free-next snapshot-live-flag
     segment-flag-bottom segment-flag-frozen snapshot-default-flags
     snapshot-header-size segment-header-size
     continuation-size continuation-tag-off continuation-prompt-chain-off
     continuation-winders-off continuation-marks-off
     continuation-mark-splice-off continuation-kind-off
     continuation-stack-off continuation-off-off continuation-top-off
     continuation-resume-off continuation-flags-off
     prompt-size prompt-tag-off prompt-handler-off prompt-parent-off
     prompt-winders-off prompt-marks-off prompt-seg-off prompt-sfp-off
     prompt-resume-off prompt-flags-off
     winder-size winder-pre-off winder-post-off winder-parent-off
     winder-depth-off
     mark-size mark-key-off mark-val-off mark-parent-off
     compose-entry-size compose-entry-target-off compose-entry-cont-off
     compose-entry-prev-off
     cont-flag-root-boundary cont-flag-used)))
