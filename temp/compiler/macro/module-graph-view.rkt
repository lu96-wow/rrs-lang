#lang racket/base

;; Projection from the shared module graph to a filtered macro-relevance view.

(provide module-graph->macro-graph)

(require racket/list
         racket/vector
         "../common/api.rkt"
         "graph.rkt")

(define (require-edge-macro-relevant? e)
  (require-spec-may-import-macro? (require-edge-spec e)))

(define (module-graph->macro-graph g)
  (define relevant
    (for/list ([e (in-vector (module-graph-require-edges g))]
               #:when (and (require-edge-macro-relevant? e)
                           (not (null? (require-spec-paths
                                        (require-edge-spec e))))))
      e))
  (macro-graph-from-module-edges g relevant))
