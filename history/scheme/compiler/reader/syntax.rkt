#lang racket/base

;; Reader-level syntax construction and `#%...` normalization heads.

(provide char-head string-head bytes-head vector-head
         empty-props
         atom-stx nil-stx spine-stx list-stx form-stx)

(require racket/list
         "../../../rt/compiler/common/api.rkt")

;; Reader-level normalization heads.  These are compiler-evaluation forms,
;; not macros; the macro frontend leaves them opaque.
(define char-head '#%utf8)
(define string-head '#%string)
(define bytes-head '#%bytes)
(define vector-head '#%vector)

(define empty-props (hash))

;; ---------------------------------------------------------------------------
;; core syntax construction

(define (atom-stx d loc)
  (stx d empty-scope-set loc empty-props))

(define (nil-stx loc)
  (make-syntax-nil empty-scope-set loc empty-props))

;; Build a syntax list from elements in reverse order (the reader's native
;; accumulator order).  The spine shares the list's srcloc; each element keeps
;; its own srcloc.
(define (spine-stx rev tail loc)
  (for/fold ([out tail]) ([x (in-list rev)])
    (stx (cons x out) empty-scope-set loc empty-props)))

(define (list-stx elems tail loc)
  (spine-stx (reverse elems) tail loc))

(define (form-stx head args loc)
  (list-stx (cons (atom-stx head loc) args) (nil-stx loc) loc))
