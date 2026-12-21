#lang racket/base

;; Compiler-side source location for diagnostics.
;;
;; A compiler-site is printable data:
;;
;;   (site source line column position span)
;;
;; It records where in the compiler's own source a diagnostic was created.
;; The location is captured at macro-expansion time via `syntax-srcloc`, so no
;; error-message string parsing is involved.

(require (for-syntax racket/base racket/syntax-srcloc))

(provide compiler-site?
         make-compiler-site
         compiler-site-source
         compiler-site-line
         compiler-site-column
         compiler-site-position
         compiler-site-span
         compiler-site->string
         (for-syntax syntax->compiler-site))

(define (compiler-site? x)
  (and (pair? x) (eq? (car x) 'site) (= 6 (length x))))

(define (make-compiler-site source line column position span)
  (list 'site source line column position span))

(define (compiler-site-source s) (list-ref s 1))
(define (compiler-site-line s) (list-ref s 2))
(define (compiler-site-column s) (list-ref s 3))
(define (compiler-site-position s) (list-ref s 4))
(define (compiler-site-span s) (list-ref s 5))

(define (compiler-site->string s)
  (format "~a:~a:~a"
          (or (compiler-site-source s) '?)
          (or (compiler-site-line s) '?)
          (or (compiler-site-column s) '?)))

(begin-for-syntax
  (define (syntax->compiler-site stx)
    (define sr (syntax-srcloc stx))
    (and sr
         (list 'site
               (let ([src (srcloc-source sr)])
                 (if (path? src) (path->string src) src))
               (srcloc-line sr)
               (srcloc-column sr)
               (srcloc-position sr)
               (srcloc-span sr)))))
