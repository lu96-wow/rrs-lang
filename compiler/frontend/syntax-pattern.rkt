#lang racket/base
(require "../types/api.rkt")

;; Pattern/template helpers shared by the host boot macros.
;;
;; This module only depends on syntax objects, so both `syntax-rules.rkt` and
;; `syntax-case.rkt` can use it without pulling in the expander.

(provide
 ellipsis?
 split-syntax-list
 pattern-vars-syms
 pattern-var-ids
 syntax-list-length
 syntax-list-take
 syntax-list-drop
 syntax-list-of)

(require racket/list
         "../common/api.rkt"
         "../common/api.rkt")

(define (ellipsis? x)
  (and (identifier? x) (eq? (stx-e x) '...)))

;; Split a syntax list into its proper prefix and its tail syntax object.
;; The tail is the null syntax for a proper list, or the final non-pair syntax
;; for an improper list.
(define (split-syntax-list s)
  (let loop ([s s] [acc '()])
    (define e (stx-e s))
    (cond
      [(null? e) (values (reverse acc) s)]
      [(pair? e) (loop (cdr e) (cons (car e) acc))]
      [else (values (reverse acc) s)])))

;; Pattern variables are identified by symbol.  Literals, `_`, and `...` are
;; not variables.  Used for duplicate checking and zero-length ellipsis
;; initialization.
(define (pattern-vars-syms pat lit-syms)
  (let loop ([p pat] [acc '()])
    (cond
      [(identifier? p)
       (let ([s (stx-e p)])
         (cond
           [(eq? s '_) acc]
           [(eq? s '...) acc]
           [(memq s lit-syms) acc]
           [else (cons s acc)]))]
      [(pair? (stx-e p))
       (let-values ([(elems tail) (split-syntax-list p)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e p))
       (append* (for/list ([e (in-list (vector->list (stx-e p)))]) (loop e '())))]
      [else acc])))

;; Like pattern-vars-syms, but returns the first identifier syntax object for
;; each variable.  `syntax-case` needs these as phase-1 `let` binders.
(define (pattern-var-ids pat lit-syms)
  (let loop ([p pat] [acc '()])
    (cond
      [(identifier? p)
       (let ([s (stx-e p)])
         (cond
           [(eq? s '_) acc]
           [(eq? s '...) acc]
           [(memq s lit-syms) acc]
           [(for/or ([id (in-list acc)]) (eq? (stx-e id) s)) acc]
           [else (cons p acc)]))]
      [(pair? (stx-e p))
       (let-values ([(elems tail) (split-syntax-list p)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e p))
       (append* (for/list ([e (in-list (vector->list (stx-e p)))]) (loop e '())))]
      [else acc])))

(define (syntax-list-length s)
  (let loop ([s s] [n 0])
    (define e (stx-e s))
    (cond
      [(null? e) n]
      [(pair? e) (loop (cdr e) (add1 n))]
      [else n])))

(define (syntax-list-take s n)
  (let loop ([s s] [n n] [acc '()])
    (if (zero? n)
        (reverse acc)
        (loop (cdr (stx-e s)) (sub1 n) (cons (car (stx-e s)) acc)))))

(define (syntax-list-drop s n)
  (let loop ([s s] [n n])
    (if (zero? n)
        s
        (loop (cdr (stx-e s)) (sub1 n)))))

;; Build a syntax list from a Racket list of syntax elements.  Existing syntax
;; objects are preserved; only the list structure is wrapped with `ctx`.
(define (syntax-list-of elems ctx)
  (datum->syntax ctx
                 (let build ([xs elems])
                   (if (null? xs)
                       '()
                       (cons (car xs) (build (cdr xs)))))))
