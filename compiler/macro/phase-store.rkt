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

(struct module-hname-key (path phase defined-sym) #:transparent)
(struct local-hname-key (name id) #:transparent)

(define (hname-key h)
  (define id (hname-id h))
  (cond
    [(module-id? id)
     (module-hname-key (module-path-key (module-id-path id))
                       (module-id-phase id)
                       (module-id-defined-sym id))]
    [(key? id)
     (local-hname-key (key-name id) (key-id id))]
    [else id]))

(define (entry-key->string k) (format "~s" k))

(struct phase-store (table keys-rev)
  #:property prop:printable
  (lambda (self) (phase-store->datum self)))

(define empty-phase-store (phase-store (hash) '()))

(define (phase-store-keys-in-order store)
  (reverse (phase-store-keys-rev store)))

(define (phase-store-set store hname value)
  (define k (hname-key hname))
  (define table (phase-store-table store))
  (define keys-rev (phase-store-keys-rev store))
  (define keys-rev*
    (if (hash-has-key? table k)
        keys-rev
        (cons k keys-rev)))
  (phase-store (hash-set table k (cons hname value)) keys-rev*))

(define (phase-store-ref store hname)
  (define pr (hash-ref (phase-store-table store) (hname-key hname) #f))
  (and pr (cdr pr)))

(define (phase-store-has? store hname)
  (hash-has-key? (phase-store-table store) (hname-key hname)))

(define (phase-store-merge a b)
  (for/fold ([out a])
            ([k (in-list (phase-store-keys-in-order b))])
    (define pr (hash-ref (phase-store-table b) k))
    (phase-store-set out (car pr) (cdr pr))))

(define (phase-store-values store)
  (for/list ([k (in-list (phase-store-keys-in-order store))])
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
