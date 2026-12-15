#lang racket/base

;; Shared, syntax-level module dependency graph.
;;
;; Edges come from `require`; `provide` is node data.  An edge keeps the
;; original form and parsed require spec so each consumer can project the part
;; it owns without re-parsing or guessing.
;;
;; The graph is printable tagged-list data: nodes are an alist in source order.

(provide
 module-graph? make-module-graph module-graph
 module-graph-source-order module-graph-nodes module-graph-require-edges
 module-node? make-module-node module-node
 module-node-path module-node-lang module-node-require-forms
 module-node-provide-forms
 require-edge? make-require-edge require-edge
 require-edge-from require-edge-to require-edge-form require-edge-spec
 require-edge-phase require-edge-origin require-edge-replace?
 require-edge-form-index
 empty-module-graph
 module-graph-add-node
 module-graph-add-require-form
 module-graph-add-provide-form
 module-graph-add-require-edge
 module-graph-node
 module-graph-nodes
 module-graph-has-node?
 module-graph-require-edges
 module-graph-require-edges/from
 module-graph-require-edges/to
 module-graph-require-edges/phase
 module-graph-dependencies
 module-graph-providers
 module-graph-order
 module-graph->datum
 module-node->datum
 require-edge->datum
 ;; mutable builder used while expanding; frozen to a module-graph at the end
 make-module-graph-builder
 module-graph-builder-add-node!
 module-graph-builder-add-require-form!
 module-graph-builder-add-provide-form!
 module-graph-builder-add-require-edge!
 module-graph-builder->graph)

(require racket/list
         "sexp.rkt"
         "syntax.rkt"
         "module-spec.rkt"
         "phase.rkt"
         "topo.rkt"
         "diagnostic.rkt"
         "error.rkt")

(define (module-graph-error who fmt . args)
  (define msg (apply format fmt args))
  (raise-diagnostics!
   (list (make-diagnostic* who msg msg #f 'module #f))))

(define (module-node? x) (tagged-list? x 'module-node))
(define (make-module-node path lang require-forms provide-forms)
  (list 'module-node path lang require-forms provide-forms))
(define (module-node-path n) (list-ref n 1))
(define (module-node-lang n) (list-ref n 2))
(define (module-node-require-forms n) (list-ref n 3))
(define (module-node-provide-forms n) (list-ref n 4))

(define (require-edge? x) (tagged-list? x 'require-edge))
(define (make-require-edge from to form spec phase origin replace? form-index)
  (list 'require-edge from to form spec phase origin replace? form-index))
(define (require-edge-from e) (list-ref e 1))
(define (require-edge-to e) (list-ref e 2))
(define (require-edge-form e) (list-ref e 3))
(define (require-edge-spec e) (list-ref e 4))
(define (require-edge-phase e) (list-ref e 5))
(define (require-edge-origin e) (list-ref e 6))
(define (require-edge-replace? e) (list-ref e 7))
(define (require-edge-form-index e) (list-ref e 8))

(define (module-graph? x) (tagged-list? x 'module-graph))
(define (make-module-graph source-order nodes require-edges)
  (list 'module-graph
        (list 'source-order source-order)
        (list 'nodes nodes)
        (list 'require-edges require-edges)))
(define (module-graph-source-order g) (tagged-field g 'source-order))
(define (module-graph-nodes g) (tagged-field g 'nodes))
(define (module-graph-require-edges g) (tagged-field g 'require-edges))

(define empty-module-graph (make-module-graph '() '() '()))

(define module-graph make-module-graph)
(define module-node make-module-node)
(define require-edge make-require-edge)

(define (module-graph-node g path)
  (define p (assoc path (module-graph-nodes g)))
  (and p (cadr p)))

(define (module-graph-has-node? g path)
  (and (assoc path (module-graph-nodes g)) #t))

(define (edge-phase-matches? e phase)
  (or (not phase) (phase=? (require-edge-phase e) phase)))

(define (module-graph-require-edges/from g path)
  (for/list ([e (in-list (module-graph-require-edges g))]
             #:when (equal? (require-edge-from e) path))
    e))

(define (module-graph-require-edges/to g path)
  (for/list ([e (in-list (module-graph-require-edges g))]
             #:when (equal? (require-edge-to e) path))
    e))

(define (module-graph-require-edges/phase g phase)
  (for/list ([e (in-list (module-graph-require-edges g))]
             #:when (edge-phase-matches? e phase))
    e))

(define (module-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (module-graph-require-edges g))]
              #:when (and (equal? (require-edge-from e) path)
                          (edge-phase-matches? e phase)))
     (require-edge-to e))))

(define (module-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (module-graph-require-edges g))]
              #:when (and (equal? (require-edge-to e) path)
                          (edge-phase-matches? e phase)))
     (require-edge-from e))))

(define (module-graph-add-node g path lang)
  (cond
    [(module-graph-has-node? g path) g]
    [else
     (make-module-graph
      (append (module-graph-source-order g) (list path))
      (append (module-graph-nodes g)
              (list (list path (make-module-node path lang '() '()))))
      (module-graph-require-edges g))]))

(define (update-node g path f)
  (define old (module-graph-node g path))
  (unless old (module-graph-error 'module-graph "unknown module: ~a" path))
  (make-module-graph
   (module-graph-source-order g)
   (for/list ([entry (in-list (module-graph-nodes g))])
     (if (equal? (car entry) path)
         (list path (f (cadr entry)))
         entry))
   (module-graph-require-edges g)))

(define (module-graph-add-require-form g path form)
  (update-node g path
               (lambda (n)
                 (make-module-node
                  (module-node-path n)
                  (module-node-lang n)
                  (append (module-node-require-forms n) (list form))
                  (module-node-provide-forms n)))))

(define (module-graph-add-provide-form g path form)
  (update-node g path
               (lambda (n)
                 (make-module-node
                  (module-node-path n)
                  (module-node-lang n)
                  (module-node-require-forms n)
                  (append (module-node-provide-forms n) (list form))))))

(define (module-graph-add-require-edge g from to form spec phase origin replace? form-index)
  (unless (module-graph-has-node? g from)
    (module-graph-error 'module-graph "unknown module: ~a" from))
  (unless (module-graph-has-node? g to)
    (module-graph-error 'module-graph "unknown module: ~a" to))
  (define e (make-require-edge from to form spec phase origin replace? form-index))
  (if (member e (module-graph-require-edges g))
      g
      (make-module-graph
       (module-graph-source-order g)
       (module-graph-nodes g)
       (append (module-graph-require-edges g) (list e)))))

;; ---------------------------------------------------------------------------
;; mutable builder

;; Used by expand-program so graph construction stays linear in the number of
;; modules/edges instead of rebuilding the immutable tagged list on each add.
;; The frozen result has exactly the same shape as the immutable API.
(struct module-graph-builder (source-order-rev nodes edges-rev edge-set)
  #:mutable)
;; nodes : hash[path -> (list lang require-forms-rev provide-forms-rev)]

(define (make-module-graph-builder)
  (module-graph-builder '() (make-hash) '() (make-hash)))

(define (builder-require-node! b path)
  (define nodes (module-graph-builder-nodes b))
  (unless (hash-has-key? nodes path)
    (module-graph-error 'module-graph "unknown module: ~a" path))
  (hash-ref nodes path))

(define (module-graph-builder-add-node! b path lang)
  (define nodes (module-graph-builder-nodes b))
  (unless (hash-has-key? nodes path)
    (hash-set! nodes path (list lang '() '()))
    (set-module-graph-builder-source-order-rev!
     b (cons path (module-graph-builder-source-order-rev b))))
  (void))

(define (module-graph-builder-add-require-form! b path form)
  (define rec (builder-require-node! b path))
  (hash-set! (module-graph-builder-nodes b) path
             (list (car rec) (cons form (cadr rec)) (caddr rec))))

(define (module-graph-builder-add-provide-form! b path form)
  (define rec (builder-require-node! b path))
  (hash-set! (module-graph-builder-nodes b) path
             (list (car rec) (cadr rec) (cons form (caddr rec)))))

(define (module-graph-builder-add-require-edge! b from to form spec phase
                                               origin replace? form-index)
  (builder-require-node! b from)
  (builder-require-node! b to)
  (define e (make-require-edge from to form spec phase origin replace? form-index))
  (define edge-set (module-graph-builder-edge-set b))
  (unless (hash-has-key? edge-set e)
    (hash-set! edge-set e #t)
    (set-module-graph-builder-edges-rev!
     b (cons e (module-graph-builder-edges-rev b))))
  (void))

(define (module-graph-builder->graph b)
  (define paths (reverse (module-graph-builder-source-order-rev b)))
  (define nodes (module-graph-builder-nodes b))
  (make-module-graph
   paths
   (for/list ([p (in-list paths)])
     (define rec (hash-ref nodes p))
     (list p (make-module-node p (car rec)
                               (reverse (cadr rec))
                               (reverse (caddr rec)))))
   (reverse (module-graph-builder-edges-rev b))))

;; ---------------------------------------------------------------------------
;; deterministic dependency order

(define (module-graph-order g
                           [source-order (module-graph-source-order g)]
                           #:edge-filter [edge-filter (lambda (e) #t)])
  (define edges
    (for/list ([e (in-list (module-graph-require-edges g))]
               #:when (edge-filter e))
      (cons (require-edge-from e) (require-edge-to e))))
  (topological-order source-order edges
                     #:error-name 'module-graph
                     #:cycle-label "module dependency"))

;; ---------------------------------------------------------------------------
;; datum views

(define (module-node->datum n)
  (list 'module-node
        (module-node-path n)
        (module-node-lang n)
        (map stx->datum (module-node-require-forms n))
        (map stx->datum (module-node-provide-forms n))))

(define (require-edge->datum e)
  (list 'require-edge
        (require-edge-from e)
        (require-edge-to e)
        (stx->datum (require-edge-form e))
        (require-spec->datum (require-edge-spec e))
        (require-edge-phase e)
        (require-edge-origin e)
        (require-edge-replace? e)
        (require-edge-form-index e)))

(define (module-graph->datum g)
  (list 'module-graph
        (list 'source-order (module-graph-source-order g))
        (list 'nodes
              (for/list ([path (in-list (module-graph-source-order g))])
                (list path
                      (module-node->datum (module-graph-node g path)))))
        (list 'require-edges
              (map require-edge->datum (module-graph-require-edges g)))))
