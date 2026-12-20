#lang racket/base

;; Deterministic provider-first topological order over an implicit directed graph.
;;
;; An edge is `(cons from to)` and means "`from` depends on `to`", so `to`
;; appears before `from` in the result.  Traversal starts in `nodes` order and
;; follows outgoing edges in insertion order; this matches the expander's
;; on-demand DFS order.  Unknown endpoints and self-edges are ignored.

(provide topological-order)

(require racket/list
         "diagnostic.rkt"
         "error.rkt")

(define (topological-order nodes edges
                            #:error-name [error-name 'topological-order]
                            #:cycle-label [cycle-label "dependency"]
                            #:error-kind [error-kind 'module])
  (define nodes* (remove-duplicates nodes))
  ;; adj : from -> reversed list of dependencies (reverse at traversal time)
  (define adj (make-hash))
  (for ([n (in-list nodes*)])
    (hash-set! adj n '()))
  (for ([e (in-list edges)])
    (define from (car e))
    (define to (cdr e))
    (when (and (not (equal? from to))
               (hash-has-key? adj from)
               (hash-has-key? adj to))
      (hash-set! adj from (cons to (hash-ref adj from '())))))

  (define state (make-hash))            ; path -> 'visiting | 'done
  (define order '())
  (define (cycle-path path node)
    (define suffix
      (let loop ([p path])
        (cond
          [(null? p) '()]
          [(equal? (car p) node) p]
          [else (loop (cdr p))])))
    (append suffix (list node)))

  (define (visit! node path)
    (case (hash-ref state node 'new)
      [(done) (void)]
      [(visiting)
       (define cycle (cycle-path path node))
       (raise-diagnostics!
        (list (make-diagnostic* error-name
                                (format "~a cycle: ~a" cycle-label cycle)
                                cycle #f error-kind #f)))]
      [else
       (hash-set! state node 'visiting)
       (define path* (append path (list node)))
       (for ([dep (in-list (reverse (hash-ref adj node '())))])
         (visit! dep path*))
       (hash-set! state node 'done)
       (set! order (cons node order))]))

  (for ([n (in-list nodes*)])
    (visit! n '()))
  (reverse order))
