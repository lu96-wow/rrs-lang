#lang racket/base

;; Projections from the shared module graph.
;;
;; The module graph is complete and immutable.  The macro frontend asks for its
;; macro-relevance subgraph; later language consumers can ask for their own
;; value/type/label subgraphs without mutating the full graph.

(provide module-graph->macro-graph
         require-edge-macro-relevant?)

(require racket/list
         "../common/api.rkt"
         "../common/module-graph.rkt"
         "../common/module-spec.rkt"
         "macro-model.rkt")

(define (require-edge-macro-relevant? e)
  (require-spec-may-import-macro? (require-edge-spec e)))

(define (module-graph->macro-graph g)
  (for/fold ([out (macro-graph '())])
            ([e (in-list (module-graph-require-edges g))])
    (if (require-edge-macro-relevant? e)
        (macro-graph-add-edge out
                              (require-edge-from e)
                              (require-edge-to e)
                              (require-edge-phase e)
                              (require-edge-form-index e))
        out)))
