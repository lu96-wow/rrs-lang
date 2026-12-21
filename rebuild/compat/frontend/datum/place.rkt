#lang racket/base

;; rt place data shapes.

(provide
 place? place-tag place-src place-type place-fields place-ref
 place-var place-field place-index place-deref
 place-deref-explicit place-base-place place-child-exprs)

(require racket/list
         "../../compiler/common/sexp.rkt")

;; place

(define (place? x) (tagged-list? x 'place))
(define (place-tag p) (list-ref p 1))
(define (place-src p) (list-ref p 2))
(define (place-type p) (list-ref p 3))
(define (place-fields p) (cddddr p))
(define (place-ref p i) (list-ref (place-fields p) i))

(define (place-var src type key) (list 'place 'var src type key))
(define (place-field src type base field-key)
  (list 'place 'field src type base field-key))
(define (place-index src type base index)
  (list 'place 'index src type base index))
(define (place-deref src type ptr [explicit #f])
  (list 'place 'deref src type ptr explicit))
(define (place-deref-explicit p) (list-ref p 5))

(define (place-base-place p)
  (case (place-tag p)
    [(field index) (place-ref p 0)]
    [else #f]))

(define (place-child-exprs p)
  (case (place-tag p)
    [(var field) '()]
    [(index) (list (place-ref p 1))]
    [(deref) (list (place-ref p 0))]
    [else (error 'rt-datum "unknown place tag in place-child-exprs: ~a"
                 (place-tag p))]))
