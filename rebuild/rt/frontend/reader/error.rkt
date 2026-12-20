#lang racket/base

;; Unified reader diagnostic exception boundary.

(provide (struct-out reader-error)
         raise-reader-error*
         raise-reader-error)

(require (for-syntax racket/base "../../compiler/common/compiler-site.rkt")
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/error.rkt"
         "../../compiler/common/compiler-site.rkt")

;; Reader errors are part of the unified diagnostic exception hierarchy.
;; The diagnostic records kind=reader, source=reader, and the source srcloc.
(struct reader-error diagnostic-exn (srcloc) #:transparent)

(define (raise-reader-error* msg loc site)
  (define d (make-diagnostic* 'reader msg #f loc 'reader site))
  (raise (reader-error msg (current-continuation-marks) (list d) loc)))

(define-syntax (raise-reader-error stx)
  (syntax-case stx ()
    [(_ msg loc)
     #`(raise-reader-error* msg loc
                            (quote #,(syntax->compiler-site stx)))]))
