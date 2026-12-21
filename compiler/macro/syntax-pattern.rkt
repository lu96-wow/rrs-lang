#lang racket/base

;; Pattern traversal helpers for syntax-rules / syntax-case.

(provide ellipsis?
         split-syntax-list
         syntax-list-length
         syntax-list-take
         syntax-list-drop
         syntax-list-of)

(require racket/list
         "../common/api.rkt")

(define (ellipsis? x [ellipsis-sym '...])
  (and (identifier? x) (eq? (stx-e x) ellipsis-sym)))

(define (split-syntax-list s)
  (let loop ([s s] [acc '()])
    (define e (stx-e s))
    (cond
      [(syntax-end? s) (values (reverse acc) s)]
      [(pair? e) (loop (cdr e) (cons (car e) acc))]
      [else (values (reverse acc) s)])))

(define (syntax-list-length s)
  (let loop ([s s] [n 0])
    (define e (stx-e s))
    (cond
      [(syntax-end? s) n]
      [(pair? e) (loop (cdr e) (add1 n))]
      [else n])))

(define (syntax-list-take s n)
  (let loop ([s s] [n n] [acc '()])
    (cond
      [(zero? n) (reverse acc)]
      [else
       (define e (stx-e s))
       (loop (cdr e) (sub1 n) (cons (car e) acc))])))

(define (syntax-list-drop s n)
  (if (zero? n)
      s
      (syntax-list-drop (cdr (stx-e s)) (sub1 n))))

(define (syntax-list-of elems ctx)
  (datum->syntax/context ctx elems))
