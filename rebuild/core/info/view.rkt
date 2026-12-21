#lang racket/base

;; View registry: deterministic, read-only projections of facet values.
;; Printing is a compiler capability derived from the store, never an input
;; contract for translators.

(provide (struct-out view-spec)
         (struct-out view-registry)
         make-view-registry
         default-view-registry
         register-view!
         lookup-view
         view-spec?
         render-view
         render-view-datum
         render-view->string
         printable-value
         printable-hash/sorted
         print-info-key)

(require racket/list
         racket/set
         racket/string
         "store.rkt"
         "id.rkt"
         "srcloc.rkt"
         "diagnostic.rkt")

(struct view-spec (id facet entity-kind run deterministic?) #:transparent)

(struct view-registry (specs) #:transparent)

(define (make-view-registry) (view-registry (make-hash)))

(define default-view-registry (make-view-registry))

(define (view-key id facet) (cons id facet))

(define (register-view! id facet entity-kind run
                        #:deterministic? [det #t]
                        #:registry [registry default-view-registry])
  (define spec (view-spec id facet entity-kind run det))
  (hash-set! (view-registry-specs registry) (view-key id facet) spec)
  spec)

(define (lookup-view view-id facet [registry default-view-registry])
  (or (hash-ref (view-registry-specs registry) (view-key view-id facet) #f)
      (hash-ref (view-registry-specs registry) (view-key view-id 'any) #f)
      (hash-ref (view-registry-specs registry) (view-key 'sexp facet) #f)
      (hash-ref (view-registry-specs registry) (view-key 'sexp 'any) #f)))

;; Generic deterministic structural printer. It is a fallback for views, not
;; an internal data contract.
(define (printable-value v)
  (cond
    [(or (symbol? v) (number? v) (string? v) (boolean? v) (char? v) (null? v))
     v]
    [(void? v) 'void]
    [(eof-object? v) 'eof]
    [(path? v) (path->string v)]
    [(bytes? v)
     (list 'bytes (bytes-length v)
           (for/list ([b (in-list (bytes->list (if (> (bytes-length v) 32)
                                                   (subbytes v 0 32)
                                                   v)))])
             b)
           (if (> (bytes-length v) 32) '... 'complete))]
    [(srcloc? v) (srcloc->datum v)]
    [(source-id? v) (list 'source-id (source-id-kind v) (source-id->display v))]
    [(info-key? v) (info-key->datum v)]
    [(diagnostic? v) (diagnostic->datum v)]
    [(syntax-node-id? v) (entity-id->datum v)]
    [(ast-id? v) (entity-id->datum v)]
    [(place-id? v) (entity-id->datum v)]
    [(function-id? v) (entity-id->datum v)]
    [(global-id? v) (entity-id->datum v)]
    [(symbol-id? v) (entity-id->datum v)]
    [(local-id? v) (entity-id->datum v)]
    [(type-id? v) (entity-id->datum v)]
    [(field-id? v) (entity-id->datum v)]
    [(module-id? v) (entity-id->datum v)]
    [(label? v) (list 'label (label->chain v))]
    [(hname? v) (hname->datum v)]
    [(hash? v)
     (define items
       (sort (for/list ([(k val) (in-hash v)])
               (list k val))
             string<?
             #:key (lambda (kv) (format "~s" (printable-value (car kv))))))
     (cons 'hash (for/list ([kv (in-list items)])
                   (list (printable-value (car kv)) (printable-value (cadr kv)))))]
    [(set? v)
     (define xs (sort (map printable-value (set->list v))
                      string<? #:key (lambda (x) (format "~s" x))))
     (cons 'set xs)]
    [(list? v) (map printable-value v)]
    [(pair? v) (cons (printable-value (car v)) (printable-value (cdr v)))]
    [(vector? v) (list->vector (map printable-value (vector->list v)))]
    [(struct? v)
     (define vals (vector->list (struct->vector v)))
     ;; struct->vector => (struct:name field ...)
     (cons (car vals) (map printable-value (cdr vals)))]
    [else (format "~a" v)]))

(define (printable-hash/sorted h [value-printer printable-value])
  (define ks (sort (hash-keys h) string<? #:key (lambda (k) (format "~s" k))))
  (for/list ([k (in-list ks)])
    (list k (value-printer (hash-ref h k)))))

(define (print-info-key k) (info-key->datum k))

(define (render-view store entity facet
                     [view-id 'sexp]
                     #:registry [registry default-view-registry])
  (define value (store-get store entity facet))
  (unless value
    (error 'view "facet ~a missing for entity ~s"
           facet (entity-id->datum entity)))
  (define spec (lookup-view view-id facet registry))
  (define payload
    (cond
      [(not spec)
       (if (eq? view-id 'summary)
           (list 'summary (facet-value-summary value))
           (printable-value value))]
      [else ((view-spec-run spec) value store)]))
  (list 'view view-id facet (entity-id->datum entity) payload))

(define (render-view-datum store entity facet
                           [view-id 'sexp]
                           #:registry [registry default-view-registry])
  (render-view store entity facet view-id #:registry registry))

(define (render-view->string store entity facet
                             [view-id 'sexp]
                             #:registry [registry default-view-registry])
  (format "~s" (render-view store entity facet view-id #:registry registry)))

(define (facet-value-summary v)
  (cond
    [(list? v) (list 'list-count (length v))]
    [(hash? v) (list 'hash-count (hash-count v))]
    [(struct? v)
     (define vals (vector->list (struct->vector v)))
     (list (car vals)
           (list 'fields (sub1 (length vals))))]
    [else (printable-value v)]))
