#lang racket/base

;; Compatibility facade for the pre-RA layout image flow.
;;
;; All backends now emit already-relaxed code before register allocation, so
;; the image stage only validates and lays out the final forms.  The old
;; post-RA relaxation pass has been removed.

(provide rv64-image-bytes
         rv64-image-result)

(require "../rv64-prelayout/image.rkt")

(define rv64-image-bytes prelayout-image-bytes)
(define rv64-image-result prelayout-image-result)
