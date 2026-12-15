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

(require racket/string
         "api.rkt"
         "diagnostic.rkt")

(struct diagnostic-exn exn:fail (diagnostics) #:transparent)

;; A syntax error is a real `exn:fail` subtype, so `exn?`, `exn:fail?`,
;; `with-handlers`, `dynamic-wind`, and `check-exn` all compose with it.
(struct syntax-exn diagnostic-exn (who msg srcloc form) #:transparent)

(define (syntax-error-diagnostic who msg form loc)
  (define srcloc (or loc (and (stx? form) (stx-srcloc form))))
  (define kind (infer-error-kind who))
  (make-diagnostic who msg
                   (if (stx? form) (stx->datum form) form)
                   #:srcloc srcloc
                   #:kind (if (eq? kind 'internal) 'macro kind)))

(define (raise-syntax-error who msg form [loc #f])
  (define srcloc (or loc (and (stx? form) (stx-srcloc form))))
  (define d (syntax-error-diagnostic who msg form loc))
  (raise (syntax-exn (format "~a: ~a" who msg)
                     (current-continuation-marks)
                     (list d)
                     who msg srcloc form)))

(define (raise-diagnostic! d [detail (current-diagnostic-detail)])
  (raise-diagnostics! (list d) detail))

(define (raise-diagnostics! ds [detail (current-diagnostic-detail)])
  (when (pair? ds)
    (define message (diagnostics->string ds detail))
    (define head (car ds))
    (raise (syntax-exn message (current-continuation-marks)
                       ds
                       (diagnostic-who head)
                       message
                       (diagnostic-srcloc head)
                       ds))))

;; ---------------------------------------------------------------------------
;; exception -> diagnostics

(define (exn->diagnostics e)
  (cond
    [(diagnostic-exn? e) (diagnostic-exn-diagnostics e)]
    [(exn:fail? e)
     ;; No message string parsing: raw host exceptions become structured
     ;; internal diagnostics with the original message kept as detail.
     (list (make-diagnostic 'internal (exn-message e) #f
                            #:kind 'internal))]
    [else
     (list (make-diagnostic 'internal (format "~a" (exn-message e)) #f
                            #:kind 'internal))]))

(define (with-diagnostic-boundary thunk)
  (with-handlers ([diagnostic-exn?
                   (lambda (e)
                     (raise-diagnostics! (diagnostic-exn-diagnostics e)))]
                  [exn:fail?
                   (lambda (e)
                     (raise-diagnostics! (exn->diagnostics e)))])
    (thunk)))
