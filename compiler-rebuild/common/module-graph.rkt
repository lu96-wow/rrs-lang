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
 module-graph-require-edges
 module-graph->datum
 module-node->datum
 require-edge->datum)

(require racket/list
         "syntax.rkt"
         "module-spec.rkt")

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
