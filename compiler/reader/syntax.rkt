#lang racket/base

;; Reader-side syntax construction and normalization heads.

(provide char-head string-head bytes-head vector-head
         empty-props
         atom-stx nil-stx spine-stx list-stx form-stx)

(require racket/list
         "../common/api.rkt")

(define char-head '#%utf8)
(define string-head '#%string)
(define bytes-head '#%bytes)
(define vector-head '#%vector)

(define empty-props (hash))

(define (atom-stx d loc)
  (stx d empty-scope-set loc empty-props))

(define (nil-stx loc)
  (make-syntax-nil empty-scope-set loc empty-props))

(define (spine-stx rev tail loc)
  (for/fold ([out tail]) ([x (in-list rev)])
    (stx (cons x out) empty-scope-set loc empty-props)))

(define (list-stx elems tail loc)
  (spine-stx (reverse elems) tail loc))

(define (form-stx head args loc)
  (list-stx (cons (atom-stx head loc) args) (nil-stx loc) loc))
