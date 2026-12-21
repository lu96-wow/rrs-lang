#lang racket/base

;; CompileStore: (entity, facet) -> immutable info-entry, plus diagnostics,
;; schemas, producers, and dependency provenance.

(provide (struct-out facet-schema)
         (struct-out info-key)
         (struct-out info-entry)
         (struct-out production)
         (struct-out translation-result)
         (struct-out compile-store)
         make-compile-store
         make-facet-schema
         infokey=? info-key->datum
         make-production
         make-translation-result
         register-schema!
         register-producer!
         store-schema
         store-put!
         store-commit!
         store-get
         store-has?
         store-require
         store-list
         store-list-facet
         store-deps
         store-diagnostics
         store-add-diagnostic!
         store-diagnostics-for-owner
         store-next-revision
         store-all-keys)

(require racket/list
         "srcloc.rkt"
         "id.rkt"
         "diagnostic.rkt")

(struct facet-schema
  (facet owner-entity-kind cardinality value-kind producer-id dependencies validators view-ids)
  #:transparent)

(struct info-key (entity facet) #:transparent)

(struct info-entry
  (key value producer deps origin status revision order)
  #:transparent)

(struct production (key value origin deps status) #:transparent)

(struct translation-result (produced diagnostics) #:transparent)

(struct compile-store
  (entries by-facet schemas producers diagnostics source-map
           next-revision next-diagnostic order)
  #:mutable)

(define (make-facet-schema facet owner-entity-kind cardinality value-kind
                           #:producer [producer #f]
                           #:dependencies [dependencies '()]
                           #:validators [validators '()]
                           #:views [views '(sexp summary)])
  (facet-schema facet owner-entity-kind cardinality value-kind
                producer dependencies validators views))

(define (make-compile-store)
  (compile-store (make-hash) (make-hash) (make-hash) (make-hash)
                 (make-hash) (make-hash) 0 0 0))

(define (infokey=? a b)
  (and (info-key? a) (info-key? b)
       (equal? (info-key-entity a) (info-key-entity b))
       (eq? (info-key-facet a) (info-key-facet b))))

(define (info-key->datum k)
  (list 'info-key (entity-id->datum (info-key-entity k)) (info-key-facet k)))

(define (make-production key value #:origin [origin #f]
                         #:deps [deps '()]
                         #:status [status 'complete])
  (production key value origin deps status))

(define (make-translation-result [produced '()] [diagnostics '()])
  (translation-result produced diagnostics))

(define (register-schema! store schema)
  (hash-set! (compile-store-schemas store) (facet-schema-facet schema) schema)
  schema)

(define (register-producer! store facet producer)
  (hash-set! (compile-store-producers store) facet producer)
  (void))

(define (store-schema store facet)
  (hash-ref (compile-store-schemas store) facet #f))

(define (normalize-key key)
  (if (info-key? key)
      key
      (error 'compile-store "expected info-key, got ~s" key)))

(define (store-put! store key value
                    #:producer [producer #f]
                    #:deps [deps '()]
                    #:origin [origin #f]
                    #:status [status 'complete])
  (define k (normalize-key key))
  (define schema (store-schema store (info-key-facet k)))
  (define schema-producer
    (or (and schema (facet-schema-producer-id schema))
        (hash-ref (compile-store-producers store) (info-key-facet k) #f)))
  (define effective-producer (or producer schema-producer 'anonymous))
  (define effective-deps (append (if (list? deps) deps (list deps))
                                 (if schema (facet-schema-dependencies schema) '())))
  (define diags
    (if schema
        (append*
         (for/list ([v (in-list (facet-schema-validators schema))])
           (v value)))
        '()))
  (for ([d (in-list diags)]) (store-add-diagnostic! store d))
  (define rev (compile-store-next-revision store))
  (define ord (compile-store-order store))
  (set-compile-store-next-revision! store (add1 rev))
  (set-compile-store-order! store (add1 ord))
  (define entry (info-entry k value effective-producer
                            (remove-duplicates effective-deps)
                            origin status rev ord))
  (hash-set! (compile-store-entries store) k entry)
  (define facet (info-key-facet k))
  (hash-update! (compile-store-by-facet store) facet
                (lambda (xs) (append xs (list k)))
                '())
  entry)

(define (store-commit! store result)
  (unless (translation-result? result)
    (error 'compile-store "expected translation-result"))
  (for ([p (in-list (translation-result-produced result))])
    (unless (production? p)
      (error 'compile-store "expected production, got ~s" p))
    (store-put! store (production-key p) (production-value p)
                #:origin (production-origin p)
                #:deps (production-deps p)
                #:status (production-status p)))
  (for ([d (in-list (translation-result-diagnostics result))])
    (store-add-diagnostic! store d))
  result)

(define (store-get store entity facet)
  (define e (hash-ref (compile-store-entries store) (info-key entity facet) #f))
  (and e (info-entry-value e)))

(define (store-has? store entity facet)
  (and (hash-has-key? (compile-store-entries store) (info-key entity facet)) #t))

(define (store-require store entity facet)
  (define k (info-key entity facet))
  (define e (hash-ref (compile-store-entries store) k #f))
  (cond
    [e (info-entry-value e)]
    [else
     (define producer (hash-ref (compile-store-producers store) facet #f))
     (cond
       [(procedure? producer)
        (producer store entity facet)
        (define e2 (hash-ref (compile-store-entries store) k #f))
        (if e2
            (info-entry-value e2)
            (error 'compile-store "producer for ~a did not produce ~a"
                   facet (info-key->datum k)))]
       [else
        (error 'compile-store "missing required facet ~a for entity ~s"
               facet (entity-id->datum entity))])]))

(define (store-entry-order store k)
  (define e (hash-ref (compile-store-entries store) k #f))
  (if e (info-entry-order e) +inf.0))

(define (store-list store facet)
  (define ks (hash-ref (compile-store-by-facet store) facet '()))
  (for/list ([k (in-list (sort ks < #:key (lambda (k) (store-entry-order store k))))])
    (define e (hash-ref (compile-store-entries store) k))
    (cons (info-key-entity k) (info-entry-value e))))

(define (store-list-facet store facet)
  (store-list store facet))

(define (store-deps store entity facet)
  (define e (hash-ref (compile-store-entries store)
                      (info-key entity facet) #f))
  (and e (info-entry-deps e)))

(define (store-diagnostics store)
  (define ds (for/list ([(k v) (in-hash (compile-store-diagnostics store))])
               v))
  (sort ds < #:key (lambda (d)
                     (define i (diagnostic-diag-id d))
                     (if i (diagnostic-id-index i) 0))))

(define (store-add-diagnostic! store d)
  (unless (diagnostic? d) (error 'compile-store "not a diagnostic: ~s" d))
  (define id
    (or (diagnostic-diag-id d)
        (let ([n (compile-store-next-diagnostic store)])
          (set-compile-store-next-diagnostic! store (add1 n))
          (make-diagnostic-id n))))
  (define d* (struct-copy diagnostic d [diag-id id]))
  (hash-set! (compile-store-diagnostics store) id d*)
  d*)

(define (store-diagnostics-for-owner store owner)
  (for/list ([d (in-list (store-diagnostics store))]
             #:when (equal? (diagnostic-owner d) owner))
    d))

(define (store-next-revision store)
  (compile-store-next-revision store))

(define (store-all-keys store)
  (for/list ([(k e) (in-hash (compile-store-entries store))]) k))
