#lang racket/base

;; Macro expansion-relevance graph and deterministic dependency order.
;;
;; An edge means the source module's require *may* import a macro (or phase
;; value), so the provider must be expanded before the importer.  This is a
;; conservative syntactic projection used for expansion scheduling; the exact
;; macro imports are recorded in each macro-module's protocol/interface.
;; Graph and edges are printable tagged lists.

(provide
 macro-graph? make-macro-graph macro-graph macro-graph-edges
 macro-edge? make-macro-edge macro-edge
 macro-edge-from macro-edge-to macro-edge-phase macro-edge-form-index
 empty-macro-graph
 macro-graph-add-edge
 macro-graph-edges/from
 macro-graph-edges/to
 macro-graph-edges/phase
 macro-graph-dependencies
 macro-graph-providers
 macro-graph->datum
 macro-edge->datum
 macro-graph-order)

(require racket/list
         "../common/api.rkt"
         "../common/topo.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(define (macro-graph? x) (tagged? x 'macro-graph))
(define (make-macro-graph edges) (list 'macro-graph edges))
(define (macro-graph-edges g) (list-ref g 1))
(define macro-graph make-macro-graph)

(define (macro-edge? x) (tagged? x 'macro-edge))
(define (make-macro-edge from to phase form-index)
  (list 'macro-edge from to phase form-index))
(define (macro-edge-from e) (list-ref e 1))
(define (macro-edge-to e) (list-ref e 2))
(define (macro-edge-phase e) (list-ref e 3))
(define (macro-edge-form-index e) (list-ref e 4))
(define macro-edge make-macro-edge)

(define empty-macro-graph (make-macro-graph '()))

(define (macro-graph-add-edge g from to phase form-index)
  (define old
    (for/first ([e (in-list (macro-graph-edges g))]
                #:when (and (equal? (macro-edge-from e) from)
                            (equal? (macro-edge-to e) to)
                            (phase=? (macro-edge-phase e) phase)))
      e))
  (if old
      g
      (make-macro-graph
       (append (macro-graph-edges g)
               (list (make-macro-edge from to phase form-index))))))

(define (macro-graph-edges/from g path)
  (for/list ([e (in-list (macro-graph-edges g))]
             #:when (equal? (macro-edge-from e) path))
    e))

(define (macro-graph-edges/to g path)
  (for/list ([e (in-list (macro-graph-edges g))]
             #:when (equal? (macro-edge-to e) path))
    e))

(define (macro-graph-edges/phase g phase)
  (for/list ([e (in-list (macro-graph-edges g))]
             #:when (phase=? (macro-edge-phase e) phase))
    e))

(define (macro-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (macro-graph-edges g))]
              #:when (and (equal? (macro-edge-from e) path)
                          (or (not phase)
                              (phase=? (macro-edge-phase e) phase))))
     (macro-edge-to e))))

(define (macro-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (macro-graph-edges g))]
              #:when (and (equal? (macro-edge-to e) path)
                          (or (not phase)
                              (phase=? (macro-edge-phase e) phase))))
     (macro-edge-from e))))

(define (macro-edge->datum e)
  (list 'macro-edge
        (macro-edge-from e)
        (macro-edge-to e)
        (macro-edge-phase e)
        (macro-edge-form-index e)))

(define (macro-graph->datum g)
  (list 'macro-graph (map macro-edge->datum (macro-graph-edges g))))

(define (macro-graph-order g source-order)
  (define edges
    (for/list ([e (in-list (macro-graph-edges g))])
      (cons (macro-edge-from e) (macro-edge-to e))))
  (topological-order source-order edges
                     #:error-name 'macro-graph
                     #:cycle-label "macro dependency"))
