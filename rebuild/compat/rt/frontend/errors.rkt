#lang racket/base

;; rt pass diagnostics boundary.
;;
;; Passes try to return `(values result (listof diagnostic))`.  Structural
;; syntax errors raise a unified diagnostic exception inside the pass; the
;; public wrapper catches it and returns `(values #f (list diagnostic))`.  Only
;; the driver turns a non-empty list into an exception.
;;
;; `rt-fail` is a macro so every failure captures the compiler source location
;; (file/line/column in the compiler itself) of that specific failure site.

(provide rt-fail
         rt-fail*
         with-rt-diagnostics
         make-rt-diagnostic
         make-rt-diagnostic*)

(require (for-syntax racket/base "../compiler/common/compiler-site.rkt")
         "../compiler/common/api.rkt"
         "../compiler/common/diagnostic.rkt"
         "../compiler/common/error.rkt"
         "../compiler/common/compiler-site.rkt")

(struct rt-fail-exn diagnostic-exn (diagnostic) #:transparent)

(define (make-rt-diagnostic* who msg form src site)
  (define loc (or (src->srcloc src)
                  (and (stx? form) (stx-srcloc form))))
  (make-diagnostic* who msg
                    (if (stx? form) (stx->datum form) form)
                    loc
                    (infer-error-kind who)
                    site))

(define-syntax (make-rt-diagnostic stx)
  (syntax-case stx ()
    [(_ who msg form)
     #`(make-rt-diagnostic* who msg form #f
                            (quote #,(syntax->compiler-site stx)))]
    [(_ who msg form src)
     #`(make-rt-diagnostic* who msg form src
                            (quote #,(syntax->compiler-site stx)))]))

(define (rt-fail* who msg form src site)
  (define d (make-rt-diagnostic* who msg form src site))
  (raise (rt-fail-exn (format "~a: ~a" who msg)
                      (current-continuation-marks)
                      (list d)
                      d)))

(define-syntax (rt-fail stx)
  (syntax-case stx ()
    [(_ who msg form)
     #`(rt-fail* who msg form #f
                 (quote #,(syntax->compiler-site stx)))]
    [(_ who msg form src)
     #`(rt-fail* who msg form src
                 (quote #,(syntax->compiler-site stx)))]))

(define (with-rt-diagnostics thunk)
  (with-handlers ([diagnostic-exn?
                   (lambda (e)
                     (values #f (diagnostic-exn-diagnostics e)))])
    (define-values (out diags) (thunk))
    (values out diags)))
