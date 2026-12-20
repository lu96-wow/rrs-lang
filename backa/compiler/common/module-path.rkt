#lang racket/base

;; Core module path and entry identity representation.
;;
;; Core paths are printable s-exp representing Linux path components, never
;; filesystem path strings:
;;
;;   symbol      ; legacy single-component path, e.g. m
;;   (a b c)     ; relative path components a/b/c
;;   (/ a b c)   ; absolute Linux path /a/b/c (unique file identity)
;;
;; The reader identifies the program's entry module separately from module
;; syntax:
;;
;;   (entry-module <module-path>)
;;
;; The entry *function* is a language-core fact produced from the first function
;; declaration of that module.

(provide module-path?
         module-path-list
         module-path-absolute?
         entry-module? entry-module entry-module-path)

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

(define (entry-module? x)
  (and (pair? x) (eq? (car x) 'entry-module) (= 2 (length x))))
(define (entry-module module-path) (list 'entry-module module-path))
(define (entry-module-path e) (list-ref e 1))
