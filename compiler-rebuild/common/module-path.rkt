#lang racket/base

;; Core module path representation.
;;
;; Paths in core data are printable s-exp, never filesystem path strings:
;;
;;   symbol      ; legacy single-component path, e.g. m
;;   (a b c)     ; relative path a/b/c
;;   (/ a b c)   ; absolute path /a/b/c
;;
;; A filesystem path string is parsed and resolved by the reader/loader; later
;; stages only compare and carry these canonical identifiers.

(provide module-path?
         module-path-list
         module-path-absolute?)

(require racket/list)

(define (module-path? x)
  (or (symbol? x)
      (and (pair? x)
           (andmap symbol? x))))

(define (module-path-list p)
  (cond
    [(symbol? p) (list p)]
    [(module-path? p) p]
    [else (raise-argument-error 'module-path-list "module-path?" p)]))

(define (module-path-absolute? p)
  (define xs (module-path-list p))
  (and (pair? xs) (eq? (car xs) '/)))
