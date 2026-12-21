#lang racket/base

;; Syntax trees as ID-addressed syntax nodes with srcloc/origin/scopes.

(provide (struct-out syntax-tree)
         (struct-out syntax-node)
         (struct-out atom-syntax)
         (struct-out list-syntax)
         (struct-out literal-syntax)
         (struct-out module-form-syntax)
         (struct-out protocol-form-syntax)
         (struct-out syntax-tree-builder)
         make-syntax-tree make-syntax-node
         make-atom-syntax make-list-syntax make-literal-syntax
         make-module-form-syntax make-protocol-form-syntax
         make-syntax-tree-builder
         syntax-tree-add!
         syntax-tree-finish
         syntax-tree-ref syntax-tree-root-nodes syntax-tree-node-count
         syntax-node? syntax-node-kind syntax-node-srcloc syntax-node-child-ids
         syntax-node->summary)

(require racket/list
         "info/api.rkt")

(struct syntax-tree (tree-id root-ids nodes) #:transparent)

(struct syntax-node
  (node-id kind srcloc origin props scopes payload child-ids tail-id)
  #:transparent)

(struct atom-syntax (value) #:transparent)
(struct list-syntax () #:transparent)
(struct literal-syntax (kind payload) #:transparent)
(struct module-form-syntax (path lang header? default-less?) #:transparent)
(struct protocol-form-syntax (kind raw-head resolved-paths) #:transparent)

(define (make-atom-syntax v) (atom-syntax v))
(define (make-list-syntax) (list-syntax))
(define (make-literal-syntax kind payload) (literal-syntax kind payload))
(define (make-module-form-syntax path lang header? default-less?)
  (module-form-syntax path lang header? default-less?))
(define (make-protocol-form-syntax kind raw-head resolved-paths)
  (protocol-form-syntax kind raw-head resolved-paths))

(define (make-syntax-node id kind srcloc origin props scopes payload child-ids tail-id)
  (syntax-node id kind srcloc origin props scopes payload child-ids tail-id))

(define (make-syntax-tree id root-ids nodes)
  (syntax-tree id root-ids nodes))
(define (syntax-tree-id tree) (syntax-tree-tree-id tree))
(define (syntax-node-id node) (syntax-node-node-id node))

(define (syntax-tree-ref tree id)
  (hash-ref (syntax-tree-nodes tree) id
            (lambda () (error 'syntax-tree "unknown node id: ~s" (entity-id->datum id)))))

(define (syntax-tree-root-nodes tree)
  (map (lambda (id) (syntax-tree-ref tree id)) (syntax-tree-root-ids tree)))

(define (syntax-tree-node-count tree)
  (hash-count (syntax-tree-nodes tree)))

;; mutable builder used by readers/adapters internally
(struct syntax-tree-builder (id next-index nodes) #:mutable)

(define (make-syntax-tree-builder id)
  (syntax-tree-builder id 0 (make-hash)))

(define (syntax-tree-add! b kind srcloc origin props scopes payload
                         [child-ids '()] [tail-id #f])
  (define idx (syntax-tree-builder-next-index b))
  (set-syntax-tree-builder-next-index! b (add1 idx))
  (define id (make-syntax-node-id (syntax-tree-builder-id b) idx))
  (define node (syntax-node id kind srcloc origin props scopes payload
                            child-ids tail-id))
  (hash-set! (syntax-tree-builder-nodes b) id node)
  id)

(define (syntax-tree-finish b root-ids)
  (syntax-tree (syntax-tree-builder-id b)
               root-ids
               (syntax-tree-builder-nodes b)))

(define (syntax-node->summary node)
  (list 'syntax-node
        (entity-id->datum (syntax-node-node-id node))
        (syntax-node-kind node)
        (srcloc->datum (syntax-node-srcloc node))))
