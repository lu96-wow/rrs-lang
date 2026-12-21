#lang racket/base

;; Projection from shared module graph to macro-relevance graph.

(provide module-graph->macro-graph)

(require racket/list
         racket/vector
         "../common/api.rkt"
         "graph.rkt")

(define (require-edge-macro-relevant? e)
  (require-spec-may-import-macro? (require-edge-spec e)))

(define (module-graph->macro-graph g)
  (for/fold ([out (macro-graph #())])
            ([e (in-vector (module-graph-require-edges g))])
    (if (and (require-spec-may-import-macro? (require-edge-spec e))
             (not (null? (require-spec-paths (require-edge-spec e)))))
        (macro-graph-add-edge out
                              (require-edge-from e)
                              (require-edge-to e)
                              (require-edge-phase e)
                              (require-edge-form-index e))
        out)))
