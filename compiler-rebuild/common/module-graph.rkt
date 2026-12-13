#lang racket/base

;; Shared, syntax-level module dependency graph.
;;
;; Edges come from `require`; `provide` is node data.  An edge keeps the
;; original form and parsed require spec so each consumer can project the part
;; it owns without re-parsing or guessing.

(provide
 (struct-out module-graph)
 (struct-out module-node)
 (struct-out require-edge)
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
 require-edge->datum)

(require racket/list
         "syntax.rkt"
         "module-spec.rkt"
         "phase.rkt")

(struct module-node
  (path lang require-forms provide-forms)
  #:transparent)
;; require-forms / provide-forms : (listof stx)，source order

(struct require-edge
  (from to form spec phase origin replace? form-index)
  #:transparent)
;; from/to : module-path
;; form    : stx
;; spec    : require-spec
;; phase   : named phase symbol
;; origin  : source | macro
;; replace? : boolean
;; form-index : exact-nonnegative-integer

(struct module-graph
  (source-order nodes require-edges)
  #:transparent)
;; nodes : hash[module-path -> module-node]
;; require-edges : (listof require-edge)，source order

(define empty-module-graph (module-graph '() (hash) '()))

(define (module-graph-node g path)
  (hash-ref (module-graph-nodes g) path #f))

(define (module-graph-has-node? g path)
  (hash-has-key? (module-graph-nodes g) path))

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

;; Outgoing dependency paths from `path`.
(define (module-graph-dependencies g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (module-graph-require-edges g))]
              #:when (and (equal? (require-edge-from e) path)
                          (edge-phase-matches? e phase)))
     (require-edge-to e))))

;; Incoming provider paths for `path`.
(define (module-graph-providers g path [phase #f])
  (remove-duplicates
   (for/list ([e (in-list (module-graph-require-edges g))]
              #:when (and (equal? (require-edge-to e) path)
                          (edge-phase-matches? e phase)))
     (require-edge-from e))))

(define (module-graph-add-node g path lang)
  (cond
    [(hash-has-key? (module-graph-nodes g) path) g]
    [else
     (module-graph
      (append (module-graph-source-order g) (list path))
      (hash-set (module-graph-nodes g) path
                (module-node path lang '() '()))
      (module-graph-require-edges g))]))

(define (update-node g path f)
  (define old (module-graph-node g path))
  (unless old (error 'module-graph "unknown module: ~a" path))
  (module-graph
   (module-graph-source-order g)
   (hash-set (module-graph-nodes g) path (f old))
   (module-graph-require-edges g)))

(define (module-graph-add-require-form g path form)
  (update-node g path
               (lambda (n)
                 (struct-copy module-node n
                              [require-forms
                               (append (module-node-require-forms n)
                                       (list form))]))))

(define (module-graph-add-provide-form g path form)
  (update-node g path
               (lambda (n)
                 (struct-copy module-node n
                              [provide-forms
                               (append (module-node-provide-forms n)
                                       (list form))]))))

(define (module-graph-add-require-edge g from to form spec phase origin replace? form-index)
  (define e (require-edge from to form spec phase origin replace? form-index))
  (if (member e (module-graph-require-edges g))
      g
      (module-graph
       (module-graph-source-order g)
       (module-graph-nodes g)
       (append (module-graph-require-edges g) (list e)))))

;; ---------------------------------------------------------------------------
;; deterministic dependency order

;; `module-graph-order` returns module paths with providers before dependents.
;; `source-order` provides the node set and deterministic tie-breaking.
;; `edge-filter` lets a consumer project its own value/type/label relevance
;; without changing the shared graph.
(define (module-graph-order g
                           [source-order (module-graph-source-order g)]
                           #:edge-filter [edge-filter (lambda (e) #t)])
  (define nodes (remove-duplicates source-order))
  (define (known? path) (member path nodes))
  (define edges
    (for/list ([e (in-list (module-graph-require-edges g))]
               #:when (let ([from (require-edge-from e)]
                            [to (require-edge-to e)])
                        (and (edge-filter e)
                             (known? from)
                             (known? to)
                             (not (equal? from to)))))
      e))
  (define pending (make-hash))
  (define dependents (make-hash))
  (for ([n (in-list nodes)])
    (hash-set! pending n 0)
    (hash-set! dependents n '()))
  (for ([e (in-list edges)])
    (define from (require-edge-from e))
    (define to (require-edge-to e))
    (hash-set! pending from (add1 (hash-ref pending from 0)))
    (hash-set! dependents to (cons from (hash-ref dependents to '()))))
  (let loop ([remaining nodes] [result '()])
    (define ready
      (for/list ([n (in-list remaining)]
                 #:when (zero? (hash-ref pending n 0)))
        n))
    (cond
      [(null? ready)
       (if (null? remaining)
           (reverse result)
           (error 'module-graph "module dependency cycle: ~a" remaining))]
      [else
       (define n (car ready))
       (for ([from (in-list (hash-ref dependents n '()))])
         (hash-set! pending from (sub1 (hash-ref pending from 0))))
       (loop (remove n remaining) (cons n result))])))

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
        (module-graph-source-order g)
        (for/list ([path (in-list (module-graph-source-order g))])
          (cons path
                (module-node->datum
                 (hash-ref (module-graph-nodes g) path))))
        (map require-edge->datum (module-graph-require-edges g))))
