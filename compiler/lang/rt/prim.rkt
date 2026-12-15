#lang racket/base

;; rt primitive operator arity table.
;;
;; This table is only the surface arity contract shared by parse/check/lower.
;; Type rules and lowering live in `check/prim.rkt` and `lower/prim.rkt`;
;; variadic primitives use a `#f` maximum arity and are folded/checked there.

(provide prim-name?
         prim-arity
         prim-arity-ok?
         prim-arity-label)

(define prim-arity-table
  (hash
   ;; variadic same-type arithmetic / bit-wise
   '+ '(2 . #f) '- '(2 . #f) '* '(2 . #f) '/ '(2 . #f) 'rem '(2 . #f)
   'band '(2 . #f) 'bor '(2 . #f) 'bxor '(2 . #f)
   ;; unary
   'neg '(1 . 1) 'bnot '(1 . 1) 'lnot '(1 . 1)
   ;; shifts stay binary
   'shl '(2 . 2) 'shr '(2 . 2) 'sar '(2 . 2)
   ;; comparisons: chainable except !=
   '= '(2 . #f) '< '(2 . #f) '<= '(2 . #f) '> '(2 . #f) '>= '(2 . #f)
   '!= '(2 . 2)
   ;; booleans: strict n-ary fold
   'land '(2 . #f) 'lor '(2 . #f)
   ;; pointer ops
   'ptr-add '(2 . 2) 'ptr-sub '(2 . 2) 'ptr-diff '(2 . 2)
   'ptr-null '(0 . 0) 'ptr-null? '(1 . 1)
   ;; foreign/value ops
   'make-foreign '(1 . 1) 'foreign? '(1 . 1) 'foreign-ptr '(1 . 1)
   'value-tag '(1 . 1) 'unsafe-borrow '(1 . 1)
   ;; memory / type-argument primitives
   'load '(3 . 3) 'store '(4 . 4)
   'sizeof '(1 . 1) 'alignof '(1 . 1) 'array-bytes '(1 . 1)
   'offsetof '(2 . 2)
   ;; place primitives (normally handled before expression fallback)
   'get-addr '(1 . 1) 'field-ref '(2 . 2) 'index-ref '(2 . 2)
   'deref '(1 . 2)
   ;; conversions
   'truncate '(2 . 2) 'zext '(2 . 2) 'sext '(2 . 2) 'bitcast '(2 . 2)
   'object-as-layout '(2 . 2) 'layout-as-object '(2 . 2)))

(define (prim-name? n)
  (hash-has-key? prim-arity-table n))

(define (prim-arity n)
  (hash-ref prim-arity-table n #f))

(define (prim-arity-ok? n ar)
  (and (>= n (car ar))
       (or (not (cdr ar)) (<= n (cdr ar)))))

(define (prim-arity-label ar)
  (define min-n (car ar))
  (define max-n (cdr ar))
  (cond
    [(not max-n) (format "at least ~a" min-n)]
    [(= min-n max-n) (format "~a" min-n)]
    [else (format "~a..~a" min-n max-n)]))
