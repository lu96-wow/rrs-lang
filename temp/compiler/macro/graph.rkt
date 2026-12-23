#lang racket/base

;; Macro expansion-relevance graph: a filtered view over the shared module graph.
;;
;; The view stores the base module graph plus the relevant edge subset instead
;; of duplicating node/edge storage and query logic.  Standalone construction is
;; still supported through `macro-graph` / `macro-graph-add-edge`.

(provide macro-graph? make-macro-graph macro-graph
         macro-graph-edges macro-graph-edge-vector
         macro-graph-base
         macro-graph-from-module-edges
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

;; Internal record; `macro-graph` is the public constructor below so the old
;; one-argument `(macro-graph #())` form remains accepted.
(struct macro-graph-rec (base edges)
  #:property prop:printable
  (lambda (self) (macro-graph->datum self)))

(define (macro-graph? x) (macro-graph-rec? x))

(define (macro-graph [base-or-edges #f] [edges #()])
  (cond
    [(not base-or-edges) (macro-graph-rec #f (vector))]
    [(module-graph? base-or-edges) (macro-graph-rec base-or-edges edges)]
    [(vector? base-or-edges) (macro-graph-rec #f base-or-edges)]
    [else (raise-argument-error 'macro-graph "module-graph, vector, or #f"
                                base-or-edges)]))

(define make-macro-graph macro-graph)
(define make-macro-edge macro-edge)

(define (macro-graph-base g) (macro-graph-rec-base g))
(define (macro-graph-edge-vector g) (macro-graph-rec-edges g))

(define (edge-from e)
  (if (macro-edge? e) (macro-edge-from e) (require-edge-from e)))
(define (edge-to e)
  (if (macro-edge? e) (macro-edge-to e) (require-edge-to e)))
(define (edge-phase e)
  (if (macro-edge? e) (macro-edge-phase e) (require-edge-phase e)))
(define (edge-form-index e)
  (if (macro-edge? e) (macro-edge-form-index e) (require-edge-form-index e)))

(define (edge->macro-edge e)
  (if (macro-edge? e)
      e
      (macro-edge (edge-from e) (edge-to e) (edge-phase e) (edge-form-index e))))

(define (macro-graph-edges g)
  (for/list ([e (in-vector (macro-graph-rec-edges g))])
    (edge->macro-edge e)))

(define (edge-key e)
  (list (module-path-key (edge-from e))
        (module-path-key (edge-to e))
        (edge-phase e)))

(define (macro-graph-from-module-edges base edges)
  (define seen (make-hash))
  (define unique-rev
    (for/fold ([acc '()]) ([e (in-list edges)])
      (define k (edge-key e))
      (if (hash-has-key? seen k)
          acc
          (begin
            (hash-set! seen k #t)
            (cons e acc)))))
  (macro-graph base (list->vector (reverse unique-rev))))

(define empty-macro-graph (macro-graph #f (vector)))

(define (macro-graph-add-edge g from to phase form-index)
  (define e (macro-edge from to phase form-index))
  (define k (edge-key e))
  (define edges (macro-graph-rec-edges g))
  (if (for/or ([old (in-vector edges)]) (equal? (edge-key old) k))
      g
      (macro-graph-rec (macro-graph-rec-base g)
                       (vector-append edges (vector e)))))

(define (macro-graph-edges/from g path)
  (for/list ([e (in-vector (macro-graph-rec-edges g))]
             #:when (module-path=? (edge-from e) path))
    (edge->macro-edge e)))

(define (macro-graph-edges/to g path)
  (for/list ([e (in-vector (macro-graph-rec-edges g))]
             #:when (module-path=? (edge-to e) path))
    (edge->macro-edge e)))

(define (macro-graph-edges/phase g phase)
  (for/list ([e (in-vector (macro-graph-rec-edges g))]
             #:when (phase=? (edge-phase e) phase))
    (edge->macro-edge e)))

(define (phase-matches? e phase)
  (or (not phase) (phase=? (edge-phase e) phase)))

(define (macro-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (macro-graph-rec-edges g))]
              #:when (and (module-path=? (edge-from e) path)
                          (phase-matches? e phase)))
     (edge-to e))
   #:key module-path-key))

(define (macro-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-vector (macro-graph-rec-edges g))]
              #:when (and (module-path=? (edge-to e) path)
                          (phase-matches? e phase)))
     (edge-from e))
   #:key module-path-key))

(define (macro-edge->datum e)
  (list 'macro-edge
        (module-path->datum (macro-edge-from e))
        (module-path->datum (macro-edge-to e))
        (macro-edge-phase e)
        (macro-edge-form-index e)))

(define (macro-graph->datum g)
  (list 'macro-graph
        (for/list ([e (in-vector (macro-graph-rec-edges g))])
          (macro-edge->datum (edge->macro-edge e)))))

(define (macro-graph-order g source-order)
  (define nodes
    (if (vector? source-order) (vector->list source-order) source-order))
  (define edges
    (for/list ([e (in-vector (macro-graph-rec-edges g))])
      (cons (edge-from e) (edge-to e))))
  (topological-order nodes edges
                     #:key module-path-key
                     #:error-name 'macro-graph
                     #:cycle-label "macro dependency"
                     #:error-kind 'macro))
