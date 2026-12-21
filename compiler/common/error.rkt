#lang racket/base

;; Compiler error boundary.
;;
;; Passes return explicit diagnostics; only the driver/CLI boundary turns a
;; batch of diagnostics into an exception.  Every compiler exception carries
;; one or more `diagnostic` values so callers and the CLI can render either the
;; default (error type + error source) or the enhanced form (plus source
;; location) without losing provenance.
;;
;; Exception hierarchy:
;;
;;   exn:fail
;;     diagnostic-exn            has `diagnostics` (listof diagnostic)
;;       syntax-exn              macro/expansion syntax error or batch boundary
;;       reader-error            lexer/reader error (srcloc is preserved)
;;       rt-fail-exn             rt pass error (single diagnostic)
;;
;; `exn->diagnostics` normalizes arbitrary exn:fail errors (for example a raw
;; `error` from a backend check) into the same diagnostic data shape.

(provide (struct-out diagnostic-exn)
         (struct-out syntax-exn)
         raise-syntax-error
         raise-diagnostic!
         raise-diagnostics!
         exn->diagnostics
         with-diagnostic-boundary
         ;; Re-export the pure diagnostic/rendering API at the error boundary.
         diagnostic->string
         diagnostics->string
         current-diagnostic-detail)

(require (for-syntax racket/base "compiler-site.rkt")
         racket/string
         "api.rkt"
         "diagnostic.rkt"
         "compiler-site.rkt")

(struct diagnostic-exn exn:fail (diagnostics) #:transparent)

;; A syntax error is a real `exn:fail` subtype, so `exn?`, `exn:fail?`,
;; `with-handlers`, `dynamic-wind`, and `check-exn` all compose with it.
(struct syntax-exn diagnostic-exn (who msg srcloc form) #:transparent)

(define (syntax-error-diagnostic who msg form loc site)
  (define srcloc (or loc (and (stx? form) (stx-srcloc form))))
  (define kind (infer-error-kind who))
  (make-diagnostic* who msg
                    (if (stx? form) (stx->datum form) form)
                    srcloc
                    (if (eq? kind 'internal) 'macro kind)
                    site))

(define (raise-syntax-error* who msg form loc site)
  (define srcloc (or loc (and (stx? form) (stx-srcloc form))))
  (define d (syntax-error-diagnostic who msg form loc site))
  (raise (syntax-exn (format "~a: ~a" who msg)
                     (current-continuation-marks)
                     (list d)
                     who msg srcloc form)))

(define-syntax (raise-syntax-error stx)
  (define (site-of s) (syntax->compiler-site s))
  (syntax-case stx ()
    [(_ who msg form)
     #`(raise-syntax-error* who msg form #f (quote #,(site-of stx)))]
    [(_ who msg form loc)
     #`(raise-syntax-error* who msg form loc (quote #,(site-of stx)))]
    [_ (raise-syntax-error 'raise-syntax-error
                           "expected (raise-syntax-error who msg form [loc])"
                           stx)]))

(define (raise-diagnostic! d [detail (current-diagnostic-detail)])
  (raise-diagnostics! (list d) detail))

(define (raise-diagnostics! ds [detail (current-diagnostic-detail)])
  (when (pair? ds)
    (define message (diagnostics->string ds detail))
    (define head (car ds))
    (define forms (map diagnostic-form ds))
    (define form (if (null? (cdr forms)) (car forms) forms))
    (raise (syntax-exn message (current-continuation-marks)
                       ds
                       (diagnostic-who head)
                       message
                       (diagnostic-srcloc head)
                       form))))

;; ---------------------------------------------------------------------------
;; exception -> diagnostics

(define (exn->diagnostics e)
  (cond
    [(diagnostic-exn? e) (diagnostic-exn-diagnostics e)]
    [(exn:fail? e)
     ;; No message string parsing: raw host exceptions become structured
     ;; internal diagnostics with the original message kept as detail.
     (list (make-diagnostic* 'internal (exn-message e) #f #f 'internal #f))]
    [else
     (define msg (if (exn? e) (exn-message e) (format "~a" e)))
     (list (make-diagnostic* 'internal msg #f #f 'internal #f))]))

(define (with-diagnostic-boundary thunk)
  (with-handlers ([diagnostic-exn?
                   (lambda (e)
                     (raise-diagnostics! (diagnostic-exn-diagnostics e)))]
                  [exn:fail?
                   (lambda (e)
                     (raise-diagnostics! (exn->diagnostics e)))])
    (thunk)))
