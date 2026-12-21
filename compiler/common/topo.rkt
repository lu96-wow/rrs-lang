#lang racket/base

;; Deterministic provider-first topological order.
;;
;; An edge `(cons from to)` means "from depends on to", so `to` appears before
;; `from` in the result.  Traversal starts in `nodes` order and follows outgoing
;; edges in insertion order.  Unknown endpoints and self-edges are ignored.

(provide topological-order)

(require racket/list
         "diagnostic.rkt"
         "error.rkt")

(define (topological-order nodes edges
                            #:key [node-key (lambda (x) x)]
                            #:error-name [error-name 'topological-order]
                            #:cycle-label [cycle-label "dependency"]
                            #:error-kind [error-kind 'module])
  (define node-entries
    ;; key -> node, first occurrence wins, preserve node order.
    (let loop ([ns nodes] [seen (make-hash)] [order-rev '()])
      (cond
        [(null? ns) (reverse order-rev)]
        [else
         (define n (car ns))
         (define k (node-key n))
         (if (hash-has-key? seen k)
             (loop (cdr ns) seen order-rev)
             (begin
               (hash-set! seen k n)
               (loop (cdr ns) seen (cons (cons k n) order-rev))))])))
  (define key->node (for/hash ([pr (in-list node-entries)]) (values (car pr) (cdr pr))))
  (define order-keys (map car node-entries))

  ;; adj : from-key -> reversed list of dependency keys
  (define adj (make-hash))
  (for ([k (in-list order-keys)])
    (hash-set! adj k '()))
  (for ([e (in-list edges)])
    (define from (node-key (car e)))
    (define to (node-key (cdr e)))
    (when (and (not (equal? from to))
               (hash-has-key? adj from)
               (hash-has-key? adj to))
      (hash-set! adj from (cons to (hash-ref adj from '())))))

  (define state (make-hash)) ; key -> 'visiting | 'done
  (define out '())
  (define (cycle-path path node)
    (define suffix
      (let loop ([p path])
        (cond
          [(null? p) '()]
          [(equal? (car p) node) p]
          [else (loop (cdr p))])))
    (append suffix (list node)))
  (define (visit! key path)
    (case (hash-ref state key 'new)
      [(done) (void)]
      [(visiting)
       (define cycle (cycle-path path key))
       (raise-diagnostics!
        (list (make-diagnostic* error-kind error-name
                                (format "~a cycle: ~a" cycle-label cycle)
                                #f cycle #f)))]
      [else
       (hash-set! state key 'visiting)
       (define path* (append path (list key)))
       (for ([dep (in-list (reverse (hash-ref adj key '())))])
         (visit! dep path*))
       (hash-set! state key 'done)
       (set! out (cons (hash-ref key->node key) out))]))

  (for ([k (in-list order-keys)])
    (visit! k '()))
  (reverse out))
