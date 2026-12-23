#lang racket/base

;; Explicit printable-view capability for compiler data.
;;
;; Internal compiler objects are structs/vectors/hashes.  They never have to
;; masquerade as tagged lists.  Objects that need a stable printable view opt in
;; with `prop:printable`; the view is produced on demand at dump/diagnostic/
;; boundary time.

(provide prop:printable
         printable?
         printable->datum
         printable->string)

(require racket/list
         racket/pretty)

(define-values (prop:printable printable? printable-ref)
  (make-struct-type-property 'printable))

(define (datum-key-string x)
  (format "~s" x))

(define (printable-hash->alist h)
  (sort (for/list ([(k v) (in-hash h)])
          (cons (printable->datum k) (printable->datum v)))
        string<?
        #:key (lambda (p) (datum-key-string (car p)))))

(define (printable->datum x)
  (cond
    [(printable? x)
     (printable->datum ((printable-ref x) x))]
    [(pair? x)
     (cons (printable->datum (car x))
           (printable->datum (cdr x)))]
    [(vector? x)
     (for/vector ([v (in-vector x)])
       (printable->datum v))]
    [(hash? x)
     (printable-hash->alist x)]
    [else x]))

(define (printable->string x [pretty? #f])
  (define d (printable->datum x))
  (if pretty?
      (parameterize ([print-as-expression #f])
        (pretty-format d))
      (format "~s" d)))
