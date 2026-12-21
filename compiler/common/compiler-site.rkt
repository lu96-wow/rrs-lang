#lang racket/base

;; Compiler-side source location for debug diagnostics.
;;
;; A compiler-site is a struct with a printable `(site source line column
;; position span)` view.

(provide compiler-site?
         make-compiler-site
         compiler-site
         compiler-site-source
         compiler-site-line
         compiler-site-column
         compiler-site-position
         compiler-site-span
         compiler-site->string
         syntax->compiler-site)

(require racket/path
         "printable.rkt")

(struct compiler-site (source line column position span)
  #:property prop:printable
  (lambda (self)
    (list 'site
          (compiler-site-source self)
          (compiler-site-line self)
          (compiler-site-column self)
          (compiler-site-position self)
          (compiler-site-span self))))

(define make-compiler-site compiler-site)

(define (compiler-site->string s)
  (format "~a:~a:~a"
          (or (compiler-site-source s) '?)
          (or (compiler-site-line s) '?)
          (or (compiler-site-column s) '?)))

(define (syntax->compiler-site stx)
  (define src (syntax-source stx))
  (and src
       (make-compiler-site
        (if (path? src) (path->string src) src)
        (syntax-line stx)
        (syntax-column stx)
        (syntax-position stx)
        (syntax-span stx))))
