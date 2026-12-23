#lang racket/base

;; rt frontend diagnostic boundary.
;;
;; Frontend passes accumulate structured diagnostics and return
;; `(values output diagnostics)`; user errors do not throw host exceptions out
;; of a pass.  The driver/CLI (or the compatibility facade in frontend.rkt)
;; converts diagnostics to an exception at the boundary.

(provide rt-error
         parse-error
         type-error
         run-rt-pass
         current-rt-diagnostics)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostics.rkt")

(struct rt-pass-abort exn:fail (diagnostics) #:transparent)

(define current-rt-diagnostics (make-parameter #f))

(define (diagnostic-for who msg form)
  (define loc (and (stx? form) (stx-srcloc form)))
  (make-diagnostic* 'rt who msg loc form #f))

(define (rt-error who msg form)
  (define d (diagnostic-for who msg form))
  (define sink (current-rt-diagnostics))
  (cond
    [(box? sink)
     (set-box! sink (cons d (unbox sink)))
     (raise (rt-pass-abort (format "~a: ~a" who msg)
                           (current-continuation-marks)
                           (list d)))]
    [else (raise-diagnostic! d)]))

;; Compatibility helpers used by declare/parse/check/types.
(define (parse-error who msg form)
  (rt-error who msg form))

(define (type-error msg form)
  (rt-error 'rt-check msg form))

;; Run one frontend pass, returning `(values output diagnostics)`.  If the pass
;; aborts on the first user error (or a nested pass raises a diagnostic
;; exception), `output` is #f and diagnostics are returned instead of thrown.
(define (run-rt-pass thunk)
  (define sink (box '()))
  (define (collected)
    (reverse (unbox sink)))
  (parameterize ([current-rt-diagnostics sink])
    (with-handlers
        ([rt-pass-abort?
          (lambda (e)
            (define diags (collected))
            (values #f (if (pair? diags)
                           diags
                           (rt-pass-abort-diagnostics e))))]
         [diagnostic-exn?
          (lambda (e)
            (values #f (append (collected)
                               (diagnostic-exn-diagnostics e))))])
      (values (thunk) (collected)))))
