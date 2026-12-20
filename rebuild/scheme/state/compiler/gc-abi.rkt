#lang racket/base

;; Scheme-state GC boundary ABI (compiler side).
;;
;; `(scheme.gc gc-collect-boundary)` is the scheme allocation slow-path entry.
;; It is an rt-language function compiled into the runtime world, so its call
;; frame uses the rt raw frame ABI (24-byte raw header, raw 8-byte params), but
;; it is selected by scheme lowering/state code, not by rt language semantics.
;;
;; The entry takes exactly one explicit raw boundary-state pointer at index 0
;; (offset 24).  There is no hidden trailing state parameter convention: the
;; index is explicit here just like L2 manifest `state-param`.
;;
;; During the runtime migration the scheme driver must validate this internal
;; ABI against the runtime world's L1 code export for `(scheme.gc
;; gc-collect-boundary)` (via `boundary-exports`); the constants below are the
;; compiler-side frozen contract until then.

(provide gc-boundary-label
         gc-boundary-frame-size
         gc-boundary-param-offset
         gc-boundary-state-param)

(define gc-boundary-label '(scheme.gc gc-collect-boundary))
(define gc-boundary-frame-size 32)
(define gc-boundary-param-offset 24)
(define gc-boundary-state-param 0)
