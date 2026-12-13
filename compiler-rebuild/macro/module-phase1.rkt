#lang racket/base

;; Parsing of `begin-for-syntax` bodies into definition items.
;;
;; The phase-1 body is only definitions; evaluation is handled by the module
;; environment pass and phase1-expand.

(provide phase1-definition-items)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "expand-basic.rkt")

;; form : (begin-for-syntax form ...)
;; ctx  : phase-1 expansion context
;; -> (listof (list id rhs))
(define (phase1-definition-items form phase1-ctx)
  (define els (syntax-list-elements form))
  (unless els (raise-syntax-error 'begin-for-syntax "malformed" form))
  (for/list ([def (in-list (cdr els))])
    (define hd (expand-head def phase1-ctx))
    (define fe (syntax-list-elements hd))
    (unless (and fe (eq? (stx-e (car fe)) '#%define-values))
      (raise-syntax-error 'begin-for-syntax
                          "body must contain only definitions" def))
    (define ids (syntax-list-elements (cadr fe)))
    (unless (and ids (= (length ids) 1) (identifier? (car ids)))
      (raise-syntax-error 'begin-for-syntax
                          "only single definitions are supported" hd))
    (list (car ids) (caddr fe))))
