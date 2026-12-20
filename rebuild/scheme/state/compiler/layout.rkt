#lang racket/base

;; Scheme state layout constants (compiler side single source).
;;
;; Mirrors the frozen raw layout in `../runtime/state-abi.rt` and the GC/state
;; metadata consumed by `scheme/state/runtime`.  This module owns only layout
;; and flag constants; it does not implement control/GC/snapshot policy.

(provide
 ;; state/runtime labels
 scheme-boundary-state-cell-label
 ;; value immediates / tagging
 scheme-imm-false scheme-imm-true scheme-imm-null
 scheme-imm-eof scheme-imm-undefined scheme-imm-unspecified
 scheme-tag-fixnum scheme-tag-char scheme-tag-immediate
 ;; object header + canonical type codes
 object-header-word
 type-pair type-string type-string-zero type-symbol type-vector
 type-bytevector type-closure type-box type-continuation type-prompt
 type-segment type-record type-winder type-mark type-bignum type-hash
 type-hash-storage type-case-closure
 ;; closure/symbol/box layouts
 closure-header-size closure-code-desc-off closure-free-off
 symbol-size symbol-name-off symbol-hash-off
 box-size box-value-off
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
 bs-scheme-heap-lim bs-scheme-heap-ap bs-reserved
 ;; world-context (192B)
 world-context-size world-context-offsets world-context-offset
 wc-scheme-seg wc-scheme-slim wc-scheme-sfp wc-scheme-heap-lim
 wc-scheme-heap-ap wc-scheme-live-map wc-rt-seg wc-rt-slim wc-rt-sfp
 wc-rt-arena-lim wc-rt-arena-ap wc-scheme-resume wc-scheme-snapshot-base
 wc-rt-entry wc-rt-rv wc-argc wc-flags wc-rt-desc wc-scheme-code-map
 wc-scheme-underflow-entry wc-scheme-global-roots wc-scheme-runtime-state
 wc-scheme-stack-a wc-scheme-stack-b wc-scheme-stack-size
 ;; init-desc (176B)
 init-desc-size init-desc-offsets init-desc-offset
 idesc-entry-world idesc-entry idesc-context idesc-scheme-runtime-state
 idesc-scheme-code-map idesc-scheme-underflow-entry idesc-scheme-global-roots
 idesc-scheme-seg-arena idesc-scheme-seg-arena-end
 idesc-scheme-heap-a idesc-scheme-heap-a-end
 idesc-scheme-heap-b idesc-scheme-heap-b-end idesc-scheme-halt
 idesc-rt-stack idesc-rt-stack-end idesc-rt-arena idesc-rt-arena-end
 idesc-scheme-seg-ap idesc-scheme-seg-lim
 idesc-scheme-snapshot-arena idesc-scheme-snapshot-arena-end
 ;; runtime-state (64B)
 runtime-state-size runtime-state-offsets runtime-state-offset
 state-heap-from state-heap-from-end state-heap-to state-heap-to-end
 state-seg-arena-ap state-seg-arena-lim state-gc-alloc
 state-snapshot-free-list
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
 null-immediate pair-header-word
 ;; printable registries for golden comparison
 state-layout-constants
 state-abi-constants)

(require racket/list)

;; Scheme-owned raw cell holding the active per-call boundary-state pointer.
(define scheme-boundary-state-cell-label
  '(%scheme-runtime boundary-state-ptr))

;; ---------------------------------------------------------------------------
;; value immediates / tagging (v1 fixed immediate codes)

(define scheme-imm-false 3)       ; #x03
(define scheme-imm-true 11)       ; #x0b
(define scheme-imm-null 19)       ; #x13
(define scheme-imm-eof 27)        ; #x1b
(define scheme-imm-undefined 35)  ; #x23
(define scheme-imm-unspecified 43) ; #x2b

(define (scheme-tag-immediate i) (bitwise-ior (arithmetic-shift i 3) 3))
(define (scheme-tag-fixnum n) (bitwise-ior (arithmetic-shift n 3) 1))
(define (scheme-tag-char cp) (bitwise-ior (arithmetic-shift cp 3) 2))

;; ---------------------------------------------------------------------------
;; object header / type codes

(define (object-header-word size type flags)
  (bitwise-ior (arithmetic-shift size 40)
               (arithmetic-shift type 16)
               (arithmetic-shift flags 3)))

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
(define type-bignum 15)
(define type-hash 16)
(define type-hash-storage 17)
(define type-case-closure 18)

(define closure-header-size 16)
(define closure-code-desc-off 8)
(define closure-free-off 16)
(define symbol-size 24)
(define symbol-name-off 8)
(define symbol-hash-off 16)
(define box-size 16)
(define box-value-off 8)

;; ---------------------------------------------------------------------------
;; control state objects

(define continuation-size 96)
(define continuation-tag-off 8)
(define continuation-prompt-chain-off 16)
(define continuation-winders-off 24)
(define continuation-marks-off 32)
(define continuation-mark-splice-off 40)
(define continuation-kind-off 48)
(define continuation-stack-off 56)
(define continuation-off-off 64)
(define continuation-top-off 72)
(define continuation-resume-off 80)
(define continuation-flags-off 88)
(define cont-flag-root-boundary 1)
(define cont-flag-used 2)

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

(define winder-size 40)
(define winder-pre-off 8)
(define winder-post-off 16)
(define winder-parent-off 24)
(define winder-depth-off 32)

(define mark-size 32)
(define mark-key-off 8)
(define mark-val-off 16)
(define mark-parent-off 24)

;; ---------------------------------------------------------------------------
;; segment / snapshot headers

(define segment-header-size 64)
(define segment-link-off 0)
(define segment-owner-off 8)
(define segment-limit-off 16)
(define segment-used-off 24)
(define segment-flags-off 32)
(define segment-ur-ret-off 40)
(define segment-ur-parent-off 48)
(define segment-first-frame-off 64)
(define segment-flag-bottom 1)
(define segment-flag-frozen 2)

(define snapshot-header-size 64)
(define snapshot-link-off 0)
(define snapshot-owner-off 8)
(define snapshot-limit-off 16)
(define snapshot-used-off 24)
(define snapshot-flags-off 32)
(define snapshot-free-next 40)
(define snapshot-live-flag 4)
(define snapshot-default-flags
  (bitwise-ior segment-flag-bottom segment-flag-frozen))
;; Reserved header words after free-next; kept zero by snapshot capture.
(define snapshot-reserved0-off 48)
(define snapshot-reserved1-off 56)

;; Runtime-facing aliases for the segment header names used by state-abi.rt.
(define seg-link segment-link-off)
(define seg-owner segment-owner-off)
(define seg-limit segment-limit-off)
(define seg-used segment-used-off)
(define seg-flags segment-flags-off)
(define seg-ur-ret segment-ur-ret-off)
(define seg-ur-parent segment-ur-parent-off)
(define seg-first-frame segment-first-frame-off)

;; ---------------------------------------------------------------------------
;; raw state blocks (mirror runtime macros)

(define boundary-state-size 64)
(define boundary-state-type '(array (bnum 64 #f) 8))
(define bs-size boundary-state-size)
(define boundary-state-offsets
  '((bs-live-map . 0)
    (bs-ctx . 8)
    (bs-scheme-seg . 16)
    (bs-scheme-slim . 24)
    (bs-scheme-sfp . 32)
    (bs-scheme-heap-lim . 40)
    (bs-scheme-heap-ap . 48)
    (bs-reserved . 56)))
(define (boundary-state-offset key)
  (let ([p (assq key boundary-state-offsets)])
    (unless p (raise-arguments-error 'state-layout "unknown boundary-state field"
                                     "key" key))
    (cdr p)))
(define bs-live-map 0)
(define bs-ctx 8)
(define bs-scheme-seg 16)
(define bs-scheme-slim 24)
(define bs-scheme-sfp 32)
(define bs-scheme-heap-lim 40)
(define bs-scheme-heap-ap 48)
(define bs-reserved 56)

(define world-context-size 192)
(define wc-size world-context-size)
(define world-context-offsets
  '((wc-scheme-seg . 0)
    (wc-scheme-slim . 8)
    (wc-scheme-sfp . 16)
    (wc-scheme-heap-lim . 24)
    (wc-scheme-heap-ap . 32)
    (wc-scheme-live-map . 40)
    (wc-rt-seg . 48)
    (wc-rt-slim . 56)
    (wc-rt-sfp . 64)
    (wc-rt-arena-lim . 72)
    (wc-rt-arena-ap . 80)
    (wc-scheme-resume . 88)
    (wc-scheme-snapshot-base . 88)
    (wc-rt-entry . 96)
    (wc-rt-rv . 104)
    (wc-argc . 112)
    (wc-flags . 120)
    (wc-rt-desc . 128)
    (wc-scheme-code-map . 136)
    (wc-scheme-underflow-entry . 144)
    (wc-scheme-global-roots . 152)
    (wc-scheme-runtime-state . 160)
    (wc-scheme-stack-a . 168)
    (wc-scheme-stack-b . 176)
    (wc-scheme-stack-size . 184)))
(define (world-context-offset key)
  (let ([p (assq key world-context-offsets)])
    (unless p (raise-arguments-error 'state-layout "unknown world-context field"
                                     "key" key))
    (cdr p)))
(define wc-scheme-seg 0)
(define wc-scheme-slim 8)
(define wc-scheme-sfp 16)
(define wc-scheme-heap-lim 24)
(define wc-scheme-heap-ap 32)
(define wc-scheme-live-map 40)
(define wc-rt-seg 48)
(define wc-rt-slim 56)
(define wc-rt-sfp 64)
(define wc-rt-arena-lim 72)
(define wc-rt-arena-ap 80)
(define wc-scheme-resume 88)
(define wc-scheme-snapshot-base 88)
(define wc-rt-entry 96)
(define wc-rt-rv 104)
(define wc-argc 112)
(define wc-flags 120)
(define wc-rt-desc 128)
(define wc-scheme-code-map 136)
(define wc-scheme-underflow-entry 144)
(define wc-scheme-global-roots 152)
(define wc-scheme-runtime-state 160)
(define wc-scheme-stack-a 168)
(define wc-scheme-stack-b 176)
(define wc-scheme-stack-size 184)

(define init-desc-size 176)
(define idesc-size init-desc-size)
(define init-desc-offsets
  '((idesc-entry-world . 0)
    (idesc-entry . 8)
    (idesc-context . 16)
    (idesc-scheme-runtime-state . 24)
    (idesc-scheme-code-map . 32)
    (idesc-scheme-underflow-entry . 40)
    (idesc-scheme-global-roots . 48)
    (idesc-scheme-seg-arena . 56)
    (idesc-scheme-seg-arena-end . 64)
    (idesc-scheme-heap-a . 72)
    (idesc-scheme-heap-a-end . 80)
    (idesc-scheme-heap-b . 88)
    (idesc-scheme-heap-b-end . 96)
    (idesc-scheme-halt . 104)
    (idesc-rt-stack . 112)
    (idesc-rt-stack-end . 120)
    (idesc-rt-arena . 128)
    (idesc-rt-arena-end . 136)
    (idesc-scheme-seg-ap . 144)
    (idesc-scheme-seg-lim . 152)
    (idesc-scheme-snapshot-arena . 160)
    (idesc-scheme-snapshot-arena-end . 168)))
(define (init-desc-offset key)
  (let ([p (assq key init-desc-offsets)])
    (unless p (raise-arguments-error 'state-layout "unknown init-desc field"
                                     "key" key))
    (cdr p)))
(define idesc-entry-world 0)
(define idesc-entry 8)
(define idesc-context 16)
(define idesc-scheme-runtime-state 24)
(define idesc-scheme-code-map 32)
(define idesc-scheme-underflow-entry 40)
(define idesc-scheme-global-roots 48)
(define idesc-scheme-seg-arena 56)
(define idesc-scheme-seg-arena-end 64)
(define idesc-scheme-heap-a 72)
(define idesc-scheme-heap-a-end 80)
(define idesc-scheme-heap-b 88)
(define idesc-scheme-heap-b-end 96)
(define idesc-scheme-halt 104)
(define idesc-rt-stack 112)
(define idesc-rt-stack-end 120)
(define idesc-rt-arena 128)
(define idesc-rt-arena-end 136)
(define idesc-scheme-seg-ap 144)
(define idesc-scheme-seg-lim 152)
(define idesc-scheme-snapshot-arena 160)
(define idesc-scheme-snapshot-arena-end 168)

(define runtime-state-size 64)
(define state-size runtime-state-size)
(define runtime-state-offsets
  '((state-heap-from . 0)
    (state-heap-from-end . 8)
    (state-heap-to . 16)
    (state-heap-to-end . 24)
    (state-seg-arena-ap . 32)
    (state-seg-arena-lim . 40)
    (state-gc-alloc . 48)
    (state-snapshot-free-list . 56)))
(define (runtime-state-offset key)
  (let ([p (assq key runtime-state-offsets)])
    (unless p (raise-arguments-error 'state-layout "unknown runtime-state field"
                                     "key" key))
    (cdr p)))
(define state-heap-from 0)
(define state-heap-from-end 8)
(define state-heap-to 16)
(define state-heap-to-end 24)
(define state-seg-arena-ap 32)
(define state-seg-arena-lim 40)
(define state-gc-alloc 48)
(define state-snapshot-free-list 56)

;; ---------------------------------------------------------------------------
;; GC/frame/code metadata binary layouts

(define lm-frame-layout-off 0)
(define lm-frame-size 8)
(define lm-nslots 16)
(define lm-mask-words 24)
(define lm-mask 32)

(define fl-size 0)
(define fl-align 8)
(define fl-header 16)
(define fl-n-param 24)
(define fl-n-slots 32)
(define fl-params 40)
(define fl-param-entry-size 32)
(define fl-slot-entry-size 40)
(define fl-slot-id-off 0)
(define fl-slot-offset-off 8)
(define fl-slot-kind-off 16)

(define cm-count 0)
(define cm-entries 8)
(define cm-entry-size 16)
(define cm-point-off 0)
(define cm-lm-off 8)

(define gr-count 0)
(define gr-entries 8)
(define gr-entry-size 8)

(define cd-entry-off 0)
(define cd-frame-size-off 8)
(define cd-frame-layout-off 16)
(define cd-n-param-off 24)
(define cd-n-env-off 32)
(define cd-arity-flags-off 40)
(define cd-required-arity-off 48)
(define cd-n-live-maps-off 56)
(define cd-live-maps-off 64)
(define cd-live-map-entry-size 16)

(define case-desc-count-off 0)
(define case-desc-entries-off 8)
(define case-desc-entry-min-arity-off 0)
(define case-desc-entry-flags-off 8)
(define case-desc-entry-desc-off 16)
(define case-desc-entry-size 24)
(define case-arity-fixed 0)
(define case-arity-rest 1)

(define app-args-count-off 0)
(define app-args-entries-off 8)
(define app-args-entry-size 8)

(define null-immediate 19)
(define pair-header-word
  (bitwise-ior (arithmetic-shift 24 40)
               (arithmetic-shift type-pair 16)))

;; Canonical printable registry (`(name . value)` in stable order) used by the
;; compiler/runtime golden test.  Keep additions deterministic.
(define state-layout-constants
  (append
   (list
    (cons 'scheme-imm-false scheme-imm-false)
    (cons 'scheme-imm-true scheme-imm-true)
    (cons 'scheme-imm-null scheme-imm-null)
    (cons 'scheme-imm-eof scheme-imm-eof)
    (cons 'scheme-imm-undefined scheme-imm-undefined)
    (cons 'scheme-imm-unspecified scheme-imm-unspecified)
    (cons 'type-pair type-pair)
    (cons 'type-string type-string)
    (cons 'type-string-zero type-string-zero)
    (cons 'type-symbol type-symbol)
    (cons 'type-vector type-vector)
    (cons 'type-bytevector type-bytevector)
    (cons 'type-closure type-closure)
    (cons 'type-box type-box)
    (cons 'type-continuation type-continuation)
    (cons 'type-prompt type-prompt)
    (cons 'type-segment type-segment)
    (cons 'type-record type-record)
    (cons 'type-winder type-winder)
    (cons 'type-mark type-mark)
    (cons 'type-bignum type-bignum)
    (cons 'type-hash type-hash)
    (cons 'type-hash-storage type-hash-storage)
    (cons 'type-case-closure type-case-closure)
    (cons 'closure-header-size closure-header-size)
    (cons 'closure-code-desc-off closure-code-desc-off)
    (cons 'closure-free-off closure-free-off)
    (cons 'symbol-size symbol-size)
    (cons 'symbol-name-off symbol-name-off)
    (cons 'symbol-hash-off symbol-hash-off)
    (cons 'box-size box-size)
    (cons 'box-value-off box-value-off)
    (cons 'continuation-size continuation-size)
    (cons 'continuation-tag-off continuation-tag-off)
    (cons 'continuation-prompt-chain-off continuation-prompt-chain-off)
    (cons 'continuation-winders-off continuation-winders-off)
    (cons 'continuation-marks-off continuation-marks-off)
    (cons 'continuation-mark-splice-off continuation-mark-splice-off)
    (cons 'continuation-kind-off continuation-kind-off)
    (cons 'continuation-stack-off continuation-stack-off)
    (cons 'continuation-off-off continuation-off-off)
    (cons 'continuation-top-off continuation-top-off)
    (cons 'continuation-resume-off continuation-resume-off)
    (cons 'continuation-flags-off continuation-flags-off)
    (cons 'cont-flag-root-boundary cont-flag-root-boundary)
    (cons 'cont-flag-used cont-flag-used)
    (cons 'prompt-size prompt-size)
    (cons 'prompt-tag-off prompt-tag-off)
    (cons 'prompt-handler-off prompt-handler-off)
    (cons 'prompt-parent-off prompt-parent-off)
    (cons 'prompt-winders-off prompt-winders-off)
    (cons 'prompt-marks-off prompt-marks-off)
    (cons 'prompt-seg-off prompt-seg-off)
    (cons 'prompt-sfp-off prompt-sfp-off)
    (cons 'prompt-resume-off prompt-resume-off)
    (cons 'prompt-flags-off prompt-flags-off)
    (cons 'winder-size winder-size)
    (cons 'winder-pre-off winder-pre-off)
    (cons 'winder-post-off winder-post-off)
    (cons 'winder-parent-off winder-parent-off)
    (cons 'winder-depth-off winder-depth-off)
    (cons 'mark-size mark-size)
    (cons 'mark-key-off mark-key-off)
    (cons 'mark-val-off mark-val-off)
    (cons 'mark-parent-off mark-parent-off)
    (cons 'segment-header-size segment-header-size)
    (cons 'segment-link-off segment-link-off)
    (cons 'segment-owner-off segment-owner-off)
    (cons 'segment-limit-off segment-limit-off)
    (cons 'segment-used-off segment-used-off)
    (cons 'segment-flags-off segment-flags-off)
    (cons 'segment-ur-ret-off segment-ur-ret-off)
    (cons 'segment-ur-parent-off segment-ur-parent-off)
    (cons 'segment-first-frame-off segment-first-frame-off)
    (cons 'seg-link seg-link)
    (cons 'seg-owner seg-owner)
    (cons 'seg-limit seg-limit)
    (cons 'seg-used seg-used)
    (cons 'seg-flags seg-flags)
    (cons 'seg-ur-ret seg-ur-ret)
    (cons 'seg-ur-parent seg-ur-parent)
    (cons 'seg-first-frame seg-first-frame)
    (cons 'segment-flag-bottom segment-flag-bottom)
    (cons 'segment-flag-frozen segment-flag-frozen)
    (cons 'snapshot-header-size snapshot-header-size)
    (cons 'snapshot-link-off snapshot-link-off)
    (cons 'snapshot-owner-off snapshot-owner-off)
    (cons 'snapshot-limit-off snapshot-limit-off)
    (cons 'snapshot-used-off snapshot-used-off)
    (cons 'snapshot-flags-off snapshot-flags-off)
    (cons 'snapshot-free-next snapshot-free-next)
    (cons 'snapshot-live-flag snapshot-live-flag)
    (cons 'snapshot-default-flags snapshot-default-flags)
    (cons 'snapshot-reserved0-off snapshot-reserved0-off)
    (cons 'snapshot-reserved1-off snapshot-reserved1-off)
    (cons 'boundary-state-size boundary-state-size)
    (cons 'bs-size bs-size)
    (cons 'world-context-size world-context-size)
    (cons 'wc-size wc-size)
    (cons 'init-desc-size init-desc-size)
    (cons 'idesc-size idesc-size)
    (cons 'runtime-state-size runtime-state-size)
    (cons 'state-size state-size)
    (cons 'lm-frame-layout-off lm-frame-layout-off)
    (cons 'lm-frame-size lm-frame-size)
    (cons 'lm-nslots lm-nslots)
    (cons 'lm-mask-words lm-mask-words)
    (cons 'lm-mask lm-mask)
    (cons 'fl-size fl-size)
    (cons 'fl-align fl-align)
    (cons 'fl-header fl-header)
    (cons 'fl-n-param fl-n-param)
    (cons 'fl-n-slots fl-n-slots)
    (cons 'fl-params fl-params)
    (cons 'fl-param-entry-size fl-param-entry-size)
    (cons 'fl-slot-entry-size fl-slot-entry-size)
    (cons 'fl-slot-id-off fl-slot-id-off)
    (cons 'fl-slot-offset-off fl-slot-offset-off)
    (cons 'fl-slot-kind-off fl-slot-kind-off)
    (cons 'cm-count cm-count)
    (cons 'cm-entries cm-entries)
    (cons 'cm-entry-size cm-entry-size)
    (cons 'cm-point-off cm-point-off)
    (cons 'cm-lm-off cm-lm-off)
    (cons 'gr-count gr-count)
    (cons 'gr-entries gr-entries)
    (cons 'gr-entry-size gr-entry-size)
    (cons 'cd-entry-off cd-entry-off)
    (cons 'cd-frame-size-off cd-frame-size-off)
    (cons 'cd-frame-layout-off cd-frame-layout-off)
    (cons 'cd-n-param-off cd-n-param-off)
    (cons 'cd-n-env-off cd-n-env-off)
    (cons 'cd-arity-flags-off cd-arity-flags-off)
    (cons 'cd-required-arity-off cd-required-arity-off)
    (cons 'cd-n-live-maps-off cd-n-live-maps-off)
    (cons 'cd-live-maps-off cd-live-maps-off)
    (cons 'cd-live-map-entry-size cd-live-map-entry-size)
    (cons 'case-desc-count-off case-desc-count-off)
    (cons 'case-desc-entries-off case-desc-entries-off)
    (cons 'case-desc-entry-min-arity-off case-desc-entry-min-arity-off)
    (cons 'case-desc-entry-flags-off case-desc-entry-flags-off)
    (cons 'case-desc-entry-desc-off case-desc-entry-desc-off)
    (cons 'case-desc-entry-size case-desc-entry-size)
    (cons 'case-arity-fixed case-arity-fixed)
    (cons 'case-arity-rest case-arity-rest)
    (cons 'app-args-count-off app-args-count-off)
    (cons 'app-args-entries-off app-args-entries-off)
    (cons 'app-args-entry-size app-args-entry-size)
    (cons 'null-immediate null-immediate)
    (cons 'pair-header-word pair-header-word))
   boundary-state-offsets
   world-context-offsets
   init-desc-offsets
   runtime-state-offsets))

(define state-abi-constants
  (list
    (cons 'type-pair type-pair) (cons 'type-string type-string)
    (cons 'type-string-zero type-string-zero) (cons 'type-symbol type-symbol)
    (cons 'type-vector type-vector) (cons 'type-bytevector type-bytevector)
    (cons 'type-closure type-closure) (cons 'type-box type-box)
    (cons 'type-continuation type-continuation) (cons 'type-prompt type-prompt)
    (cons 'type-segment type-segment) (cons 'type-record type-record)
    (cons 'type-winder type-winder) (cons 'type-mark type-mark)
    (cons 'type-bignum type-bignum) (cons 'type-hash type-hash)
    (cons 'type-hash-storage type-hash-storage)
    (cons 'type-case-closure type-case-closure)
    (cons 'idesc-entry-world idesc-entry-world) (cons 'idesc-entry idesc-entry) (cons 'idesc-context idesc-context)
    (cons 'idesc-scheme-runtime-state idesc-scheme-runtime-state) (cons 'idesc-scheme-code-map idesc-scheme-code-map) (cons 'idesc-scheme-underflow-entry idesc-scheme-underflow-entry)
    (cons 'idesc-scheme-global-roots idesc-scheme-global-roots) (cons 'idesc-scheme-seg-arena idesc-scheme-seg-arena) (cons 'idesc-scheme-seg-arena-end idesc-scheme-seg-arena-end)
    (cons 'idesc-scheme-heap-a idesc-scheme-heap-a) (cons 'idesc-scheme-heap-a-end idesc-scheme-heap-a-end) (cons 'idesc-scheme-heap-b idesc-scheme-heap-b)
    (cons 'idesc-scheme-heap-b-end idesc-scheme-heap-b-end) (cons 'idesc-scheme-halt idesc-scheme-halt) (cons 'idesc-rt-stack idesc-rt-stack)
    (cons 'idesc-rt-stack-end idesc-rt-stack-end) (cons 'idesc-rt-arena idesc-rt-arena) (cons 'idesc-rt-arena-end idesc-rt-arena-end)
    (cons 'idesc-scheme-seg-ap idesc-scheme-seg-ap) (cons 'idesc-scheme-seg-lim idesc-scheme-seg-lim) (cons 'idesc-scheme-snapshot-arena idesc-scheme-snapshot-arena)
    (cons 'idesc-scheme-snapshot-arena-end idesc-scheme-snapshot-arena-end) (cons 'idesc-size idesc-size) (cons 'wc-scheme-seg wc-scheme-seg)
    (cons 'wc-scheme-slim wc-scheme-slim) (cons 'wc-scheme-sfp wc-scheme-sfp) (cons 'wc-scheme-heap-lim wc-scheme-heap-lim)
    (cons 'wc-scheme-heap-ap wc-scheme-heap-ap) (cons 'wc-scheme-live-map wc-scheme-live-map) (cons 'wc-rt-seg wc-rt-seg)
    (cons 'wc-rt-slim wc-rt-slim) (cons 'wc-rt-sfp wc-rt-sfp) (cons 'wc-rt-arena-lim wc-rt-arena-lim)
    (cons 'wc-rt-arena-ap wc-rt-arena-ap) (cons 'wc-scheme-resume wc-scheme-resume) (cons 'wc-scheme-snapshot-base wc-scheme-snapshot-base)
    (cons 'wc-rt-entry wc-rt-entry) (cons 'wc-rt-rv wc-rt-rv) (cons 'wc-argc wc-argc)
    (cons 'wc-flags wc-flags) (cons 'wc-rt-desc wc-rt-desc) (cons 'wc-scheme-code-map wc-scheme-code-map)
    (cons 'wc-scheme-underflow-entry wc-scheme-underflow-entry) (cons 'wc-scheme-global-roots wc-scheme-global-roots) (cons 'wc-scheme-runtime-state wc-scheme-runtime-state)
    (cons 'wc-scheme-stack-a wc-scheme-stack-a) (cons 'wc-scheme-stack-b wc-scheme-stack-b) (cons 'wc-scheme-stack-size wc-scheme-stack-size)
    (cons 'wc-size wc-size) (cons 'bs-live-map bs-live-map) (cons 'bs-ctx bs-ctx)
    (cons 'bs-scheme-seg bs-scheme-seg) (cons 'bs-scheme-slim bs-scheme-slim) (cons 'bs-scheme-sfp bs-scheme-sfp)
    (cons 'bs-scheme-heap-lim bs-scheme-heap-lim) (cons 'bs-scheme-heap-ap bs-scheme-heap-ap) (cons 'bs-reserved bs-reserved)
    (cons 'bs-size bs-size) (cons 'state-heap-from state-heap-from) (cons 'state-heap-from-end state-heap-from-end)
    (cons 'state-heap-to state-heap-to) (cons 'state-heap-to-end state-heap-to-end) (cons 'state-seg-arena-ap state-seg-arena-ap)
    (cons 'state-seg-arena-lim state-seg-arena-lim) (cons 'state-gc-alloc state-gc-alloc) (cons 'state-snapshot-free-list state-snapshot-free-list)
    (cons 'state-size state-size) (cons 'lm-frame-layout-off lm-frame-layout-off) (cons 'lm-frame-size lm-frame-size)
    (cons 'lm-nslots lm-nslots) (cons 'lm-mask-words lm-mask-words) (cons 'lm-mask lm-mask)
    (cons 'fl-size fl-size) (cons 'fl-align fl-align) (cons 'fl-header fl-header)
    (cons 'fl-n-param fl-n-param) (cons 'fl-n-slots fl-n-slots) (cons 'fl-params fl-params)
    (cons 'fl-param-entry-size fl-param-entry-size) (cons 'fl-slot-entry-size fl-slot-entry-size) (cons 'fl-slot-id-off fl-slot-id-off)
    (cons 'fl-slot-offset-off fl-slot-offset-off) (cons 'fl-slot-kind-off fl-slot-kind-off) (cons 'cm-count cm-count)
    (cons 'cm-entries cm-entries) (cons 'cm-entry-size cm-entry-size) (cons 'cm-point-off cm-point-off)
    (cons 'cm-lm-off cm-lm-off) (cons 'gr-count gr-count) (cons 'gr-entries gr-entries)
    (cons 'gr-entry-size gr-entry-size) (cons 'seg-link seg-link) (cons 'seg-owner seg-owner)
    (cons 'seg-limit seg-limit) (cons 'seg-used seg-used) (cons 'seg-flags seg-flags)
    (cons 'seg-ur-ret seg-ur-ret) (cons 'seg-ur-parent seg-ur-parent) (cons 'seg-first-frame seg-first-frame)
    (cons 'snapshot-free-next snapshot-free-next) (cons 'snapshot-live-flag snapshot-live-flag) (cons 'segment-flag-bottom segment-flag-bottom)
    (cons 'snapshot-header-size snapshot-header-size) (cons 'segment-header-size segment-header-size)
    (cons 'segment-flag-frozen segment-flag-frozen) (cons 'snapshot-default-flags snapshot-default-flags)
    (cons 'cont-flag-root-boundary cont-flag-root-boundary) (cons 'cont-flag-used cont-flag-used)))
