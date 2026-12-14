#lang racket/base

;; Explicit phase-language value store.
;;
;; A binding is data (`macro-binding`); the transformer or phase value it
;; denotes is opaque.  This struct is the one place where opaque values live.
;; It is an immutable key->value store threaded through module expansion;
;; `phase-store->datum` prints keys and opaque values for inspection.

(provide (struct-out phase-store)
         empty-phase-store
         phase-store-set
         phase-store-ref
         phase-store-has?
         phase-store-merge
         phase-store-values
         phase-store->datum)

(require racket/list
         "../common/api.rkt")

(struct phase-store (values) #:transparent)   ; hash[hname -> opaque]

(define empty-phase-store (phase-store (hash)))

(define (phase-store-set store hname value)
  (phase-store (hash-set (phase-store-values store) hname value)))

(define (phase-store-ref store hname)
  (hash-ref (phase-store-values store) hname #f))

(define (phase-store-has? store hname)
  (hash-has-key? (phase-store-values store) hname))

;; Importing a host module merges its values into the program store.  The
;; provider's hname is the identity, so an alias does not copy a value.
(define (phase-store-merge a b)
  (for/fold ([out a]) ([(h v) (in-hash (phase-store-values b))])
    (phase-store-set out h v)))

(define (phase-store->datum store)
  (list 'phase-store
        (sort (for/list ([(h v) (in-hash (phase-store-values store))])
                (list (hname->datum h) v))
              (lambda (a b) (string<? (format "~s" (car a)) (format "~s" (car b)))))))
