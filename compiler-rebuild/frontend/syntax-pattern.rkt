#lang racket/base

(provide ellipsis?
         split-syntax-list
         pattern-vars-syms
         pattern-var-ids
         syntax-list-length
         syntax-list-take
         syntax-list-drop
         syntax-list-of)

(require racket/list
         "../common/api.rkt")

(define (ellipsis? x [ellipsis-sym '...])
  (and (identifier? x) (eq? (stx-e x) ellipsis-sym)))

;; Returns (values elems tail-stx), where tail-stx is the final non-pair
;; syntax object (the empty list syntax for a proper list).
(define (split-syntax-list s)
  (let loop ([s s] [acc '()])
    (define e (stx-e s))
    (cond
      [(syntax-end? s) (values (reverse acc) s)]
      [(pair? e) (loop (cdr e) (cons (car e) acc))]
      [else (values (reverse acc) s)])))

(define (lit-syms-of lits)
  (cond
    [(list? lits) lits]
    [(stx? lits) (map stx-e (stx->list lits))]
    [else '()]))

(define (pattern-vars-syms pat lits [ellipsis-sym '...])
  (define lit-syms (lit-syms-of lits))
  (let loop ([t pat] [acc '()])
    (cond
      [(identifier? t)
       (define s (stx-e t))
       (if (or (eq? s '_) (memq s lit-syms) (eq? s ellipsis-sym))
           acc
           (cons s acc))]
      [(pair? (stx-e t))
       (let-values ([(elems tail) (split-syntax-list t)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e t))
       (append* (for/list ([e (in-list (vector->list (stx-e t)))]) (loop e '())))]
      [else acc])))

(define (pattern-var-ids pat lits [ellipsis-sym '...])
  (define syms (pattern-vars-syms pat lits ellipsis-sym))
  (let loop ([t pat] [acc '()])
    (cond
      [(identifier? t)
       (if (memq (stx-e t) syms) (cons t acc) acc)]
      [(pair? (stx-e t))
       (let-values ([(elems tail) (split-syntax-list t)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e t))
       (append* (for/list ([e (in-list (vector->list (stx-e t)))]) (loop e '())))]
      [else acc])))

(define (syntax-list-length s)
  (let loop ([s s] [n 0])
    (define e (stx-e s))
    (cond [(syntax-end? s) n]
          [(pair? e) (loop (cdr e) (add1 n))]
          [else n])))

(define (syntax-list-take s n)
  (let loop ([s s] [n n] [acc '()])
    (cond [(zero? n) (reverse acc)]
          [else
           (define e (stx-e s))
           (loop (cdr e) (sub1 n) (cons (car e) acc))])))

(define (syntax-list-drop s n)
  (if (zero? n)
      s
      (syntax-list-drop (cdr (stx-e s)) (sub1 n))))

(define (syntax-list-of elems ctx)
  (datum->syntax ctx elems))
