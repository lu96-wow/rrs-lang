#lang racket/base

;; Shared helpers for printable s-expression data contracts.
;;
;; Two shapes are used throughout the compiler:
;;
;;   tagged list : (tag field ...)
;;   keyed list  : (tag (key value) ...)
;;
;; These helpers only inspect data; they never construct or mutate contracts.

(provide tagged-list?
         tagged-field
         alist-ref)

(define (tagged-list? x tag)
  (and (pair? x) (eq? (car x) tag)))

;; Read a field from `(tag (key value) ...)`.
(define (tagged-field x key)
  (define hit (assq key (cdr x)))
  (if hit
      (cadr hit)
      (error 'tagged-field "missing field ~a in ~s" key x)))

;; Read a key from a standard `((key . value) ...)` association list.
(define (alist-ref alist key [default #f])
  (define hit (assq key alist))
  (if hit (cdr hit) default))
