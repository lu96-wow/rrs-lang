#lang racket/base

(provide (struct-out syntax-exn)
         raise-syntax-error
         raise-diagnostics!)

(require racket/string
         "../common/api.rkt"
         "diagnostic.rkt")

;; A syntax error is a real `exn:fail` subtype, so `exn?`, `exn:fail?`,
;; `with-handlers`, `dynamic-wind`, and `check-exn` all compose with it.
;; Passes return explicit diagnostics; this is the boundary where a batch of
;; them becomes one exception.
(struct syntax-exn exn:fail (who msg srcloc form) #:transparent)

(define (raise-syntax-error who msg form [loc #f])
  (define srcloc (or loc (and (stx? form) (stx-srcloc form))))
  (raise (syntax-exn (format "~a: ~a" who msg)
                     (current-continuation-marks)
                     who msg srcloc form)))

(define (diagnostic->string d)
  (define loc (diagnostic-srcloc d))
  (format "~a~a: ~a"
          (if loc
              (format "~a:~a:~a: "
                      (or (srcloc-source loc) '?)
                      (srcloc-start loc)
                      (srcloc-end loc))
              "")
          (diagnostic-who d)
          (diagnostic-msg d)))

(define (raise-diagnostics! ds)
  (when (pair? ds)
    (define message (string-join (map diagnostic->string ds) "\n"))
    (raise (syntax-exn message (current-continuation-marks)
                       'diagnostics message #f ds))))
