#lang racket/base

;; Diagnostics are data.  Passes return them; only the driver boundary turns a
;; batch into an exception (see error.rkt).

(provide (struct-out diagnostic)
         make-diagnostic
         diagnostic->datum)

(struct diagnostic (who msg srcloc form) #:transparent)
;; srcloc : #f | srcloc
;; form   : datum (never a syntax object: diagnostics stay printable)

(define (diagnostic->datum d)
  (list 'diagnostic (diagnostic-who d) (diagnostic-msg d) (diagnostic-form d)))

(define (make-diagnostic who msg form)
  (diagnostic who msg #f form))

