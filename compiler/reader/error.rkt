#lang racket/base

;; Reader diagnostic boundary.

(provide raise-reader-error)

(require "../common/diagnostics.rkt")

(define (raise-reader-error msg loc [form #f])
  (raise-diagnostic!
   (make-diagnostic* 'reader 'reader msg loc form #f)))
