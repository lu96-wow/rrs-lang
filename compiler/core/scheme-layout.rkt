#lang racket/base

;; Binary layout constants for scheme runtime metadata emitted by
;; `emit/scheme-data.rkt` and consumed by `emit/scheme-app.rkt`.
;; Design reference: design/scheme-core-ir.md §5.
;;
;; Keeping the offsets in one module makes emitter/data drift impossible:
;; code-desc, case-desc, app-arg tables and closure/object type codes are
;; named here instead of repeated as raw integers.

(provide
 ;; object header type codes used by scheme codegen (mirror of
 ;; compiler/lang/scheme/objects.rkt; runtime GC uses the same canonical codes)
 scheme-type-pair
 scheme-type-closure
 scheme-type-case-closure

 ;; closure layout
 scheme-closure-header-size
 scheme-closure-code-desc-off
 scheme-closure-free-off

 ;; code-desc
 scheme-cd-entry-off
 scheme-cd-frame-size-off
 scheme-cd-frame-layout-off
 scheme-cd-n-param-off
 scheme-cd-n-env-off
 scheme-cd-arity-flags-off
 scheme-cd-required-arity-off
 scheme-cd-n-live-maps-off
 scheme-cd-live-maps-off
 scheme-cd-live-map-entry-size

 ;; frame-layout binary layout (scheme variant)
 scheme-fl-params-off
 scheme-fl-param-entry-size

 ;; case-desc
 scheme-case-desc-count-off
 scheme-case-desc-entries-off
 scheme-case-desc-entry-min-arity-off
 scheme-case-desc-entry-flags-off
 scheme-case-desc-entry-desc-off
 scheme-case-desc-entry-size
 scheme-case-arity-fixed
 scheme-case-arity-rest

 ;; app call-site argument slot offset table
 scheme-app-args-count-off
 scheme-app-args-entries-off
 scheme-app-args-entry-size

 ;; immediates/headers used directly by scheme emitter helpers
 scheme-null-immediate
 scheme-pair-header-word)

(define scheme-type-pair 1)
(define scheme-type-closure 7)
(define scheme-type-case-closure 18)

(define scheme-closure-header-size 16)
(define scheme-closure-code-desc-off 8)
(define scheme-closure-free-off 16)

(define scheme-cd-entry-off 0)
(define scheme-cd-frame-size-off 8)
(define scheme-cd-frame-layout-off 16)
(define scheme-cd-n-param-off 24)
(define scheme-cd-n-env-off 32)
(define scheme-cd-arity-flags-off 40)
(define scheme-cd-required-arity-off 48)
(define scheme-cd-n-live-maps-off 56)
(define scheme-cd-live-maps-off 64)
(define scheme-cd-live-map-entry-size 16)

(define scheme-fl-params-off 40)
(define scheme-fl-param-entry-size 32)

(define scheme-case-desc-count-off 0)
(define scheme-case-desc-entries-off 8)
(define scheme-case-desc-entry-min-arity-off 0)
(define scheme-case-desc-entry-flags-off 8)
(define scheme-case-desc-entry-desc-off 16)
(define scheme-case-desc-entry-size 24)
(define scheme-case-arity-fixed 0)
(define scheme-case-arity-rest 1)

(define scheme-app-args-count-off 0)
(define scheme-app-args-entries-off 8)
(define scheme-app-args-entry-size 8)

;; Immediate index 2 tagged as immediate: (2 << 3) | 3 = #x13.
(define scheme-null-immediate 19)
;; pair: size 24, type 1, gc 0, flags 0.
(define scheme-pair-header-word
  (bitwise-ior (arithmetic-shift 24 40)
               (arithmetic-shift scheme-type-pair 16)))
