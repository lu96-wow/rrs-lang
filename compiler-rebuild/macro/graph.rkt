#lang racket/base

;; Macro relevance graph and deterministic dependency order.

(provide (struct-out macro-graph)
         (struct-out macro-edge)
         empty-macro-graph
         macro-graph-add-edge
         macro-graph->datum
         macro-edge->datum
         macro-graph-order)

(require racket/list
         "../common/api.rkt")

(struct macro-graph (edges) #:transparent)
(struct macro-edge (from to phase form-index) #:transparent)

(define empty-macro-graph (macro-graph '()))

(define (macro-graph-add-edge g from to phase form-index)
  (define old
    (for/first ([e (in-list (macro-graph-edges g))]
                #:when (and (equal? (macro-edge-from e) from)
                            (equal? (macro-edge-to e) to)
                            (phase=? (macro-edge-phase e) phase)))
      e))
  (if old
      g
      (macro-graph (append (macro-graph-edges g)
                           (list (macro-edge from to phase form-index))))))

(define (macro-edge->datum e)
  (list 'macro-edge
        (macro-edge-from e)
        (macro-edge-to e)
        (macro-edge-phase e)
        (macro-edge-form-index e)))

(define (macro-graph->datum g)
  (list 'macro-graph (map macro-edge->datum (macro-graph-edges g))))


;; Deterministic macro dependency order.  Edge direction is dependent -> provider.
(define (macro-graph-order g source-order)
  (define nodes (remove-duplicates source-order))
  (define edges
    (for/list ([e (in-list (macro-graph-edges g))]
               #:when (and (memq (macro-edge-from e) nodes)
                           (memq (macro-edge-to e) nodes)))
      e))
  (define pending (make-hash))
  (define dependents (make-hash))
  (for ([n (in-list nodes)])
    (hash-set! pending n 0)
    (hash-set! dependents n '()))
  (for ([e (in-list edges)])
    (define from (macro-edge-from e))
    (define to (macro-edge-to e))
    (unless (equal? from to)
      (hash-set! pending from (add1 (hash-ref pending from 0)))
      (hash-set! dependents to (cons from (hash-ref dependents to '())))))
  (let loop ([remaining nodes] [result '()])
    (define ready
      (for/list ([n (in-list remaining)]
                 #:when (zero? (hash-ref pending n 0)))
        n))
    (cond
      [(null? ready)
       (if (null? remaining)
           (reverse result)
           (error 'macro-graph "macro dependency cycle: ~a" remaining))]
      [else
       (define n (car ready))
       (for ([from (in-list (hash-ref dependents n '()))])
         (hash-set! pending from (sub1 (hash-ref pending from 0))))
       (loop (remove n remaining) (cons n result))])))
