#lang racket/base

;; rt frontend diagnostic boundary.
;;
;; Passes accumulate structured diagnostics and return `(values output
;; diagnostics)`; user errors do not escape as host exceptions except at the
;; compatibility/driver boundary.

(provide rt-error
         parse-error
         type-error
         check-error
         run-rt-pass
         current-rt-diagnostics
         stx-loc)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostics.rkt")

(struct rt-pass-abort exn:fail (diagnostics) #:transparent)

(define current-rt-diagnostics (make-parameter #f))

(define (stx-loc form)
  (and (stx? form) (stx-srcloc form)))

(define (diagnostic-for who msg form)
  (define loc (stx-loc form))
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

(define (parse-error who msg form) (rt-error who msg form))
(define (type-error msg form) (rt-error 'rt-check msg form))
(define (check-error who msg form) (rt-error who msg form))

;; Run one frontend pass and return `(values output diagnostics)`.  A pass may
;; abort on the first user error; diagnostics are returned rather than thrown.
(define (run-rt-pass thunk)
  (define sink (box '()))
  (define (collected) (reverse (unbox sink)))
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
