#lang racket/base

;; rt pass diagnostics boundary.
;;
;; Passes try to return `(values result (listof diagnostic))`.  Structural
;; syntax errors raise a unified diagnostic exception inside the pass; the
;; public wrapper catches it and returns `(values #f (list diagnostic))`.  Only
;; the driver turns a non-empty list into an exception.
;;
;; A diagnostic keeps its kind, source (who), message, source location, and
;; printable form.  `rt-fail` accepts either an rt `src` datum
;; `(src source start end)` or a syntax object as form.

(provide rt-fail
         with-rt-diagnostics
         make-rt-diagnostic)

(require "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt")

(struct rt-fail-exn diagnostic-exn (diagnostic) #:transparent)

(define (make-rt-diagnostic who msg form [src #f])
  (define loc (or (src->srcloc src)
                  (and (stx? form) (stx-srcloc form))))
  (make-diagnostic who msg
                   (if (stx? form) (stx->datum form) form)
                   #:srcloc loc
                   #:kind (infer-error-kind who)))

(define (rt-fail who msg form [src #f])
  (define d (make-rt-diagnostic who msg form src))
  (raise (rt-fail-exn (format "~a: ~a" who msg)
                      (current-continuation-marks)
                      (list d)
                      d)))

(define (with-rt-diagnostics thunk)
  (with-handlers ([diagnostic-exn?
                   (lambda (e)
                     (values #f (diagnostic-exn-diagnostics e)))])
    (define-values (out diags) (thunk))
    (values out diags)))
