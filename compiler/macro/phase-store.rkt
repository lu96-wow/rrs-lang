#lang racket/base

;; Hash-backed phase value store with deterministic printable view.

(provide phase-store?
         empty-phase-store
         phase-store-set
         phase-store-ref
         phase-store-has?
         phase-store-merge
         phase-store-values
         phase-store->datum)

(require racket/list
         racket/vector
         "../common/api.rkt")

(define (hname-key h)
  (define id (hname-id h))
  (cond
    [(module-id? id)
     (list 'module
           (module-path-key (module-id-path id))
           (module-id-phase id)
           (module-id-defined-sym id))]
    [(key? id)
     (list 'local (key-name id) (key-id id))]
    [else id]))

(define (entry-key->string k) (format "~s" k))

(struct phase-store (table keys)
  #:property prop:printable
  (lambda (self) (phase-store->datum self)))

(define empty-phase-store (phase-store (hash) #()))

(define (phase-store-set store hname value)
  (define k (hname-key hname))
  (define table (phase-store-table store))
  (define keys (phase-store-keys store))
  (define keys*
    (if (hash-has-key? table k)
        keys
        (vector-append keys (vector k))))
  (phase-store (hash-set table k (cons hname value)) keys*))

(define (phase-store-ref store hname)
  (define pr (hash-ref (phase-store-table store) (hname-key hname) #f))
  (and pr (cdr pr)))

(define (phase-store-has? store hname)
  (hash-has-key? (phase-store-table store) (hname-key hname)))

(define (phase-store-merge a b)
  (for/fold ([out a])
            ([k (in-vector (phase-store-keys b))])
    (define pr (hash-ref (phase-store-table b) k))
    (phase-store-set out (car pr) (cdr pr))))

(define (phase-store-values store)
  (for/list ([k (in-vector (phase-store-keys store))])
    (hash-ref (phase-store-table store) k)))

(define (opaque-value->datum v)
  (cond
    [(procedure? v) '(opaque procedure)]
    [(box? v) '(opaque phase-value)]
    [else (printable->datum v)]))

(define (phase-store->datum store)
  (list
   'phase-store
   (for/list ([pr (in-list (sort (phase-store-values store)
                                 string<?
                                 #:key (lambda (e)
                                         (entry-key->string
                                          (hname-key (car e))))))])
     (list (hname->datum (car pr))
           (opaque-value->datum (cdr pr))))))
