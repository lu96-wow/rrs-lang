#lang racket/base

;; rt pass diagnostics boundary.
;;
;; Passes try to return `(values result (listof diagnostic))`.  Structural
;; syntax errors raise a printable diagnostic inside the pass; the public
;; wrapper catches it and returns `(values #f (list diagnostic))`.  Only the
;; driver turns a non-empty list into an exception.

(provide rt-fail
         with-rt-diagnostics
         make-rt-diagnostic)

(require "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt")

(struct rt-fail-exn exn:fail (diagnostic) #:transparent)

(define (make-rt-diagnostic who msg form [src #f])
  (define loc (and (pair? src) (eq? (car src) 'src)
                   (srcloc (cadr src) (caddr src) (cadddr src))))
  (diagnostic who msg loc form))

(define (rt-fail who msg form [src #f])
  (define d (make-rt-diagnostic who msg form src))
  (raise (rt-fail-exn (format "~a: ~a" who msg)
                      (current-continuation-marks)
                      d)))

(define (with-rt-diagnostics thunk)
  (with-handlers ([rt-fail-exn?
                   (lambda (e)
                     (values #f (list (rt-fail-exn-diagnostic e))))]
                  [syntax-exn?
                   (lambda (e)
                     (values #f
                             (list (make-rt-diagnostic
                                    (syntax-exn-who e)
                                    (syntax-exn-msg e)
                                    (stx->datum (syntax-exn-form e))))))])
    (define-values (out diags) (thunk))
    (values out diags)))
