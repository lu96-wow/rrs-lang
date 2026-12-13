#lang racket/base

(provide (struct-out syntax-exn)
         raise-syntax-error)

(require "../common/api.rkt")

(struct syntax-exn (who msg srcloc form) #:transparent)

(define (raise-syntax-error who msg form [loc #f])
  (raise (syntax-exn who msg
                     (or loc (and (stx? form) (stx-srcloc form)))
                     form)))
