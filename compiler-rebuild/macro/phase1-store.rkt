#lang racket/base

;; Explicit phase-1 value store.
;;
;; A binding is data (`macro-binding`); the transformer or phase-1 value it
;; denotes is opaque.  This struct is the one place where opaque values live.
;; It is an immutable, printable key->value store, threaded through module
;; expansion instead of being hidden in a mutable hash.

(provide (struct-out phase1-store)
         empty-phase1-store
         phase1-store-set
         phase1-store-ref
         phase1-store-has?
         phase1-store-merge
         phase1-store-values
         phase1-store->datum)

(require racket/list
         "../common/api.rkt")

(struct phase1-store (values) #:transparent)   ; hash[hname -> opaque]

(define empty-phase1-store (phase1-store (hash)))

(define (phase1-store-set store hname value)
  (phase1-store (hash-set (phase1-store-values store) hname value)))

(define (phase1-store-ref store hname)
  (hash-ref (phase1-store-values store) hname #f))

(define (phase1-store-has? store hname)
  (hash-has-key? (phase1-store-values store) hname))

;; Importing a host module merges its values into the program store.  The
;; provider's hname is the identity, so an alias does not copy a value.
(define (phase1-store-merge a b)
  (for/fold ([out a]) ([(h v) (in-hash (phase1-store-values b))])
    (phase1-store-set out h v)))

(define (phase1-store->datum store)
  (list 'phase1-store
        (sort (for/list ([(h v) (in-hash (phase1-store-values store))])
                (list (hname->datum h) v))
              (lambda (a b) (string<? (format "~s" (car a)) (format "~s" (car b)))))))
