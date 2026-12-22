#lang racket/base

;; Shared module dependency graph.
;;
;; Nodes and edges are structs.  The immutable graph stores a hash keyed by
;; canonical module-path key and vectors for source order/edges.  A mutable
;; builder is available while assembling a program.

(provide
 module-node? module-node
 module-node-path module-node-lang
 module-node-require-forms module-node-provide-forms

 require-edge? require-edge
 require-edge-from require-edge-to require-edge-form require-edge-spec
 require-edge-phase require-edge-origin require-edge-replace?
 require-edge-form-index

 module-graph? make-module-graph
 module-graph-source-order module-graph-nodes module-graph-require-edges
 module-graph-node module-graph-has-node?
 module-graph-add-node
 module-graph-add-require-form
 module-graph-add-provide-form
 module-graph-add-require-edge
 module-graph-require-edges/from
 module-graph-require-edges/to
 module-graph-require-edges/phase
 module-graph-dependencies
 module-graph-providers
 module-graph-order
 module-graph->datum module-node->datum require-edge->datum
 empty-module-graph

 make-module-graph-builder
 module-graph-builder-add-node!
 module-graph-builder-add-require-form!
 module-graph-builder-add-provide-form!
 module-graph-builder-add-require-edge!
 module-graph-builder->graph)

(require racket/list
         racket/vector
         "printable.rkt"
         "syntax.rkt"
         "path.rkt"
         "phase.rkt"
         "module-spec.rkt"
         "diagnostic.rkt"
         "error.rkt"
         "topo.rkt")

;; ---------------------------------------------------------------------------
;; graph values

(struct require-edge-key-record
  (from to spec phase origin replace? form-index)
  #:transparent)

(define (make-require-edge-key from to form spec phase origin replace? form-index)
  (require-edge-key-record (module-path-key from)
                    (module-path-key to)
                    (require-spec-key spec)
                    phase
                    origin
                    replace?
                    form-index))

(struct require-edge-record
  (from to form spec phase origin replace? form-index key)
  #:property prop:printable
  (lambda (self)
    (list 'require-edge
          (require-edge-from self)
          (require-edge-to self)
          (stx->datum (require-edge-form self))
          (printable->datum (require-edge-spec self))
          (require-edge-phase self)
          (require-edge-origin self)
          (require-edge-replace? self)
          (require-edge-form-index self))))

(define (require-edge? x) (require-edge-record? x))
(define require-edge-from require-edge-record-from)
(define require-edge-to require-edge-record-to)
(define require-edge-form require-edge-record-form)
(define require-edge-spec require-edge-record-spec)
(define require-edge-phase require-edge-record-phase)
(define require-edge-origin require-edge-record-origin)
(define require-edge-replace? require-edge-record-replace?)
(define require-edge-form-index require-edge-record-form-index)
(define require-edge-key require-edge-record-key)

(define (require-edge from to form spec phase origin replace? form-index)
  (require-edge-record from to form spec phase origin replace? form-index
                       (make-require-edge-key from to form spec phase origin
                                              replace? form-index)))

(struct module-node (path lang require-forms provide-forms)
  #:property prop:printable
  (lambda (self)
    (list 'module-node
          (module-node-path self)
          (module-node-lang self)
          (for/list ([f (in-vector (module-node-require-forms self))])
            (stx->datum f))
          (for/list ([f (in-vector (module-node-provide-forms self))])
            (stx->datum f)))))

(struct module-graph (source-order node-table edge-vec)
  #:property prop:printable
  (lambda (self)
    (list 'module-graph
          (list 'source-order
                (for/list ([p (in-vector (module-graph-source-order self))])
                  (module-path->datum p)))
          (list 'nodes
                (for/list ([p (in-vector (module-graph-source-order self))])
                  (module-node->datum (module-graph-node self p))))
          (list 'require-edges
                (for/list ([e (in-vector (module-graph-edge-vec self))])
                  (require-edge->datum e))))))

(define make-module-graph module-graph)

(define (graph-error who fmt . args)
  (raise-diagnostics!
   (list (make-diagnostic* 'module who (apply format fmt args) #f #f #f))))

(define (path-key p)
  (module-path-key (datum->module-path p)))

(define empty-module-graph
  (module-graph #() (hash) #()))

(define (module-graph-node g path)
  (define p (datum->module-path path))
  (hash-ref (module-graph-node-table g) (module-path-key p) #f))

(define (module-graph-has-node? g path)
  (and (module-graph-node g path) #t))

(define (module-graph-nodes g)
  (for/list ([p (in-vector (module-graph-source-order g))])
    (module-graph-node g p)))

(define (module-graph-require-edges g)
  (module-graph-edge-vec g))

(define (add-source-order-vec vec path)
  (vector-append vec (vector path)))

(define (module-graph-add-node g path lang)
  (define p (datum->module-path path))
  (define key (module-path-key p))
  (define old (hash-ref (module-graph-node-table g) key #f))
  (cond
    [(not old)
     (define n (module-node p lang #() #()))
     (module-graph
      (add-source-order-vec (module-graph-source-order g) p)
      (hash-set (module-graph-node-table g) key n)
      (module-graph-edge-vec g))]
    [(eq? (module-node-lang old) lang) g]
    [else
     (graph-error 'module-graph
                  "module ~a already exists with language ~a, cannot redefine as ~a"
                  (module-path->datum (module-node-path old))
                  (module-node-lang old)
                  lang)]))

(define (update-node g path f)
  (define p (datum->module-path path))
  (define key (module-path-key p))
  (define old (hash-ref (module-graph-node-table g) key #f))
  (unless old
    (graph-error 'module-graph "unknown module: ~a" (module-path->datum p)))
  (module-graph
   (module-graph-source-order g)
   (hash-set (module-graph-node-table g) key (f old))
   (module-graph-edge-vec g)))

(define (module-graph-add-require-form g path form)
  (update-node g path
               (lambda (n)
                 (module-node (module-node-path n)
                              (module-node-lang n)
                              (vector-append (module-node-require-forms n)
                                             (vector form))
                              (module-node-provide-forms n)))))

(define (module-graph-add-provide-form g path form)
  (update-node g path
               (lambda (n)
                 (module-node (module-node-path n)
                              (module-node-lang n)
                              (module-node-require-forms n)
                              (vector-append (module-node-provide-forms n)
                                             (vector form))))))

(define (module-graph-add-require-edge g from to form spec phase origin
                                      replace? form-index)
  (define from-node (module-graph-node g from))
  (define to-node (module-graph-node g to))
  (unless from-node
    (graph-error 'module-graph "unknown module: ~a" (module-path->datum
                                                     (datum->module-path from))))
  (unless to-node
    (graph-error 'module-graph "unknown module: ~a" (module-path->datum
                                                     (datum->module-path to))))
  (define e (require-edge (module-node-path from-node)
                          (module-node-path to-node)
                          form spec phase origin replace? form-index))
  (define edges (module-graph-edge-vec g))
  (if (for/or ([old (in-vector edges)]) (edge=? old e))
      g
      (module-graph (module-graph-source-order g)
                    (module-graph-node-table g)
                    (vector-append edges (vector e)))))

(define (edge=? a b)
  (equal? (require-edge-key a) (require-edge-key b)))

(define (phase-matches? e phase)
  (or (not phase) (phase=? (require-edge-phase e) phase)))

(define (module-graph-require-edges/from g path)
  (for/list ([e (in-vector (module-graph-edge-vec g))]
             #:when (module-path=? (require-edge-from e) path))
    e))

(define (module-graph-require-edges/to g path)
  (for/list ([e (in-vector (module-graph-edge-vec g))]
             #:when (module-path=? (require-edge-to e) path))
    e))

(define (module-graph-require-edges/phase g phase)
  (for/list ([e (in-vector (module-graph-edge-vec g))]
             #:when (phase-matches? e phase))
    e))

(define (module-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (module-graph-edge-vec g))]
              #:when (and (module-path=? (require-edge-from e) path)
                          (phase-matches? e phase)))
     (require-edge-to e))
   #:key module-path-key))

(define (module-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (module-graph-edge-vec g))]
              #:when (and (module-path=? (require-edge-to e) path)
                          (phase-matches? e phase)))
     (require-edge-from e))
   #:key module-path-key))

(define (module-graph-order g
                            [source-order (module-graph-source-order g)]
                            #:edge-filter [edge-filter (lambda (e) #t)])
  (define nodes (if (vector? source-order)
                    (vector->list source-order)
                    source-order))
  (define edges
    (for/list ([e (in-vector (module-graph-edge-vec g))]
               #:when (edge-filter e))
      (cons (require-edge-from e) (require-edge-to e))))
  (topological-order nodes edges
                     #:key module-path-key
                     #:error-name 'module-graph
                     #:cycle-label "module dependency"
                     #:error-kind 'module))

;; ---------------------------------------------------------------------------
;; datum views

(define (module-node->datum n)
  (list 'module-node
        (module-path->datum (module-node-path n))
        (module-node-lang n)
        (for/list ([f (in-vector (module-node-require-forms n))])
          (stx->datum f))
        (for/list ([f (in-vector (module-node-provide-forms n))])
          (stx->datum f))))

(define (require-edge->datum e)
  (list 'require-edge
        (module-path->datum (require-edge-from e))
        (module-path->datum (require-edge-to e))
        (stx->datum (require-edge-form e))
        (printable->datum (require-edge-spec e))
        (require-edge-phase e)
        (require-edge-origin e)
        (require-edge-replace? e)
        (require-edge-form-index e)))

(define (module-graph->datum g)
  (list 'module-graph
        (list 'source-order
              (for/list ([p (in-vector (module-graph-source-order g))])
                (module-path->datum p)))
        (list 'nodes
              (for/list ([p (in-vector (module-graph-source-order g))])
                (module-node->datum (module-graph-node g p))))
        (list 'require-edges
              (for/list ([e (in-vector (module-graph-edge-vec g))])
                (require-edge->datum e)))))

;; ---------------------------------------------------------------------------
;; mutable builder

(struct builder-node (path lang require-forms-rev provide-forms-rev)
  #:mutable)

(struct module-graph-builder (source-order-rev
                              nodes        ; canonical-key -> builder-node
                              edges-rev
                              edge-set
                              canonical->path)
  #:mutable)

(define (make-module-graph-builder)
  (module-graph-builder '() (make-hash) '() (make-hash) (make-hash)))

(define (builder-stored-path b path)
  (hash-ref (module-graph-builder-canonical->path b)
            (path-key path)
            #f))

(define (builder-require-node! b path)
  (define canonical (path-key path))
  (define node (hash-ref (module-graph-builder-nodes b) canonical #f))
  (unless node
    (graph-error 'module-graph "unknown module: ~a"
                 (module-path->datum (datum->module-path path))))
  node)

(define (module-graph-builder-add-node! b path lang)
  (define p (datum->module-path path))
  (define key (module-path-key p))
  (define nodes (module-graph-builder-nodes b))
  (cond
    [(not (hash-has-key? nodes key))
     (hash-set! nodes key (builder-node p lang '() '()))
     (hash-set! (module-graph-builder-canonical->path b) key p)
     (set-module-graph-builder-source-order-rev!
      b (cons p (module-graph-builder-source-order-rev b)))]
    [else
     (define node (hash-ref nodes key))
     (unless (eq? (builder-node-lang node) lang)
       (graph-error 'module-graph
                    "module ~a already exists with language ~a, cannot redefine as ~a"
                    (module-path->datum (builder-node-path node))
                    (builder-node-lang node)
                    lang))])
  (void))

(define (module-graph-builder-add-require-form! b path form)
  (define node (builder-require-node! b path))
  (set-builder-node-require-forms-rev!
   node (cons form (builder-node-require-forms-rev node))))

(define (module-graph-builder-add-provide-form! b path form)
  (define node (builder-require-node! b path))
  (set-builder-node-provide-forms-rev!
   node (cons form (builder-node-provide-forms-rev node))))

(define (module-graph-builder-add-require-edge! b from to form spec phase
                                               origin replace? form-index)
  (define from* (builder-stored-path b from))
  (define to* (builder-stored-path b to))
  (builder-require-node! b from)
  (builder-require-node! b to)
  (define e (require-edge from* to* form spec phase origin
                          replace? form-index))
  (define k (require-edge-key e))
  (define edge-set (module-graph-builder-edge-set b))
  (unless (hash-has-key? edge-set k)
    (hash-set! edge-set k #t)
    (set-module-graph-builder-edges-rev!
     b (cons e (module-graph-builder-edges-rev b))))
  (void))

(define (module-graph-builder->graph b)
  (define paths (reverse (module-graph-builder-source-order-rev b)))
  (define nodes
    (for/hash ([p (in-list paths)])
      (define node (hash-ref (module-graph-builder-nodes b)
                             (module-path-key p)))
      (values
       (module-path-key p)
       (module-node (builder-node-path node)
                    (builder-node-lang node)
                    (list->vector (reverse (builder-node-require-forms-rev node)))
                    (list->vector (reverse (builder-node-provide-forms-rev node)))))))
  (module-graph (list->vector paths)
                nodes
                (list->vector
                 (reverse (module-graph-builder-edges-rev b)))))
