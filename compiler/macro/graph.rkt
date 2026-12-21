#lang racket/base

;; Macro expansion-relevance graph: struct edges in a vector, deterministic
;; dependency order via common/topo.rkt.

(provide macro-graph? make-macro-graph macro-graph
         macro-graph-edges macro-graph-edge-vector
         macro-edge? make-macro-edge macro-edge
         macro-edge-from macro-edge-to macro-edge-phase macro-edge-form-index
         empty-macro-graph
         macro-graph-add-edge
         macro-graph-edges/from macro-graph-edges/to macro-graph-edges/phase
         macro-graph-dependencies macro-graph-providers
         macro-graph->datum macro-edge->datum macro-graph-order)

(require racket/list
         racket/vector
         "../common/api.rkt"
         "model.rkt")

(struct macro-edge (from to phase form-index)
  #:property prop:printable
  (lambda (self) (macro-edge->datum self)))

(struct macro-graph (edge-vector)
  #:property prop:printable
  (lambda (self) (macro-graph->datum self)))

(define make-macro-graph macro-graph)
(define make-macro-edge macro-edge)

(define (macro-graph-edges g) (vector->list (macro-graph-edge-vector g)))

(define empty-macro-graph (macro-graph #()))

(define (edge-key e)
  (list (module-path-key (macro-edge-from e))
        (module-path-key (macro-edge-to e))
        (macro-edge-phase e)))

(define (macro-graph-add-edge g from to phase form-index)
  (define e (macro-edge from to phase form-index))
  (define k (edge-key e))
  (if (for/or ([old (in-vector (macro-graph-edge-vector g))])
        (equal? (edge-key old) k))
      g
      (macro-graph
       (vector-append (macro-graph-edge-vector g) (vector e)))))

(define (macro-graph-edges/from g path)
  (for/list ([e (in-vector (macro-graph-edge-vector g))]
             #:when (module-path=? (macro-edge-from e) path))
    e))

(define (macro-graph-edges/to g path)
  (for/list ([e (in-vector (macro-graph-edge-vector g))]
             #:when (module-path=? (macro-edge-to e) path))
    e))

(define (macro-graph-edges/phase g phase)
  (for/list ([e (in-vector (macro-graph-edge-vector g))]
             #:when (phase=? (macro-edge-phase e) phase))
    e))

(define (phase-matches? e phase)
  (or (not phase) (phase=? (macro-edge-phase e) phase)))

(define (macro-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (macro-graph-edge-vector g))]
              #:when (and (module-path=? (macro-edge-from e) path)
                          (phase-matches? e phase)))
     (macro-edge-to e))
   #:key module-path-key))

(define (macro-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (macro-graph-edge-vector g))]
              #:when (and (module-path=? (macro-edge-to e) path)
                          (phase-matches? e phase)))
     (macro-edge-from e))
   #:key module-path-key))

(define (macro-edge->datum e)
  (list 'macro-edge
        (module-path->datum (macro-edge-from e))
        (module-path->datum (macro-edge-to e))
        (macro-edge-phase e)
        (macro-edge-form-index e)))

(define (macro-graph->datum g)
  (list 'macro-graph
        (for/list ([e (in-vector (macro-graph-edge-vector g))])
          (macro-edge->datum e))))

(define (macro-graph-order g source-order)
  (define nodes
    (if (vector? source-order) (vector->list source-order) source-order))
  (define edges
    (for/list ([e (in-vector (macro-graph-edge-vector g))])
      (cons (macro-edge-from e) (macro-edge-to e))))
  (topological-order nodes edges
                     #:key module-path-key
                     #:error-name 'macro-graph
                     #:cycle-label "macro dependency"
                     #:error-kind 'macro))
