#lang racket/base

;; Deterministic read-only views for Layer 1 (reader + macro) facets.
;; Views are derived projections; they never feed back into translators.

(provide register-reader-views!
         register-macro-views!
         register-frontend-views!
         syntax-tree-view->sexp
         syntax-tree-view->summary)

(require racket/list
         racket/string
         "../core/info/api.rkt"
         "../core/module.rkt"
         "../core/syntax.rkt"
         "../driver/session.rkt")

;; ---------------------------------------------------------------------------
;; helpers

(define (mid->datum m) (entity-id->datum m))
(define (hname-datum h) (hname->datum h))
(define (scope-ids->datum ss)
  (and ss (scope-set-ids ss)))

(define (sorted-hash->list h)
  (sort (for/list ([(k v) (in-hash h)])
          (cons k v))
        string<?
        #:key (lambda (kv) (format "~s" (printable-value (car kv))))))

(define (value->printable v) (printable-value v))

(define (module-pair-datum m) (mid->datum m))

(define (node-payload-datum node)
  (define kind (syntax-node-kind node))
  (define p (syntax-node-payload node))
  (cond
    [(eq? kind 'atom) (list 'value (atom-syntax-value p))]
    [(and (eq? kind 'literal-form) (literal-syntax? p))
     (list 'literal (literal-syntax-kind p)
           (value->printable (literal-syntax-payload p)))]
    [(and (eq? kind 'module-form) (module-form-syntax? p))
     (list 'module-form
           (module-form-syntax-path p)
           (module-form-syntax-lang p)
           (module-form-syntax-header? p)
           (module-form-syntax-default-less? p))]
    [(and (eq? kind 'protocol-form) (protocol-form-syntax? p))
     (list 'protocol-form
           (protocol-form-syntax-kind p)
           (protocol-form-syntax-raw-head p)
           (protocol-form-syntax-resolved-paths p))]
    [else '()]))

(define (syntax-tree-node-view tree cache id)
  (cond
    [(hash-has-key? cache id) (hash-ref cache id)]
    [else
     (define node (syntax-tree-ref tree id))
     (define child-datum
       (for/list ([cid (in-list (or (syntax-node-child-ids node) '()))])
         (syntax-tree-node-view tree cache cid)))
     (define tail-datum
       (and (syntax-node-tail-id node)
            (syntax-tree-node-view tree cache (syntax-node-tail-id node))))
     (define out
       (list 'node
             (entity-id->datum (syntax-node-node-id node))
             (syntax-node-kind node)
             (srcloc->datum (syntax-node-srcloc node))
             (list 'props (value->printable (syntax-node-props node)))
             (list 'scopes (scope-ids->datum (syntax-node-scopes node)))
             (list 'payload (node-payload-datum node))
             (list 'children child-datum)
             (if tail-datum (list 'tail tail-datum) #f)))
     (hash-set! cache id out)
     out]))

(define (syntax-tree-view->sexp tree)
  (define cache (make-hash))
  (list 'syntax-tree
        (entity-id->datum (syntax-tree-tree-id tree))
        (list 'root-ids
              (for/list ([rid (in-list (syntax-tree-root-ids tree))])
                (entity-id->datum rid)))
        (list 'roots
              (for/list ([rid (in-list (syntax-tree-root-ids tree))])
                (syntax-tree-node-view tree cache rid)))))

(define (syntax-tree-view->summary tree)
  (list 'syntax-tree
        (entity-id->datum (syntax-tree-tree-id tree))
        (list 'root-count (length (syntax-tree-root-ids tree)))
        (list 'node-count (syntax-tree-node-count tree))))

;; ---------------------------------------------------------------------------
;; reader views

(define (register-reader-views! session)
  ;; source/unit
  (session-register-view!
   session 'sexp 'source/unit 'source
   (lambda (value _store)
     (list 'source-unit
           (entity-id->datum (source-unit-id value))
           (source-unit-language value)
           (source-unit-name value)
           (list 'text-length (string-length (source-unit-text value))))))
  (session-register-view!
   session 'summary 'source/unit 'source
   (lambda (value _store)
     (list 'source-unit
           (entity-id->datum (source-unit-id value))
           (source-unit-language value)
           (source-unit-name value)
           (string-length (source-unit-text value)))))
  ;; module/header
  (session-register-view!
   session 'sexp 'module/header 'module
   (lambda (value _store)
     (list 'module-header
           (module-pair-datum (module-header-module-id value))
           (entity-id->datum (module-header-source-id value))
           (srcloc->datum (module-header-header-srcloc value))
           (module-header-default-less? value))))
  (session-register-view!
   session 'summary 'module/header 'module
   (lambda (value _store)
     (list 'module-header
           (module-id-path (module-header-module-id value))
           (module-id-lang (module-header-module-id value))
           (module-header-default-less? value))))
  ;; module/draft
  (session-register-view!
   session 'sexp 'module/draft 'module
   (lambda (value _store)
     (list 'module-draft
           (module-pair-datum (module-draft-module-id value))
           (entity-id->datum (module-draft-tree-id value))
           (map entity-id->datum (module-draft-form-ids value)))))
  (session-register-view!
   session 'summary 'module/draft 'module
   (lambda (value _store)
     (list 'module-draft
           (module-id-path (module-draft-module-id value))
           (module-id-lang (module-draft-module-id value))
           (list 'form-count (length (module-draft-form-ids value))))))
  ;; module/protocol-forms
  (session-register-view!
   session 'sexp 'module/protocol-forms 'module
   (lambda (value _store)
     (list 'protocol-forms
           (for/list ([pf (in-list value)])
             (list 'protocol-form
                   (protocol-form-kind pf)
                   (entity-id->datum (protocol-form-form-id pf))
                   (srcloc->datum (protocol-form-srcloc pf))
                   (protocol-form-raw-head pf)
                   (protocol-form-resolved-paths pf))))))
  (session-register-view!
   session 'summary 'module/protocol-forms 'module
   (lambda (value _store)
     (list 'protocol-forms
           (list 'count (length value))
           (list 'require-count
                 (for/sum ([pf (in-list value)]
                           #:when (eq? (protocol-form-kind pf) 'require)) 1))
           (list 'provide-count
                 (for/sum ([pf (in-list value)]
                           #:when (eq? (protocol-form-kind pf) 'provide)) 1)))))
  ;; module/deps
  (session-register-view!
   session 'sexp 'module/deps 'module
   (lambda (value _store)
     (list 'source-deps
           (source-deps-deps value)
           (source-deps-entry? value))))
  (session-register-view!
   session 'summary 'module/deps 'module
   (lambda (value _store)
     (list 'source-deps
           (list 'count (length (source-deps-deps value)))
           (source-deps-entry? value))))
  ;; syntax/tree
  (session-register-view!
   session 'sexp 'syntax/tree 'module
   (lambda (value _store) (syntax-tree-view->sexp value)))
  (session-register-view!
   session 'summary 'syntax/tree 'module
   (lambda (value _store) (syntax-tree-view->summary value))))

;; ---------------------------------------------------------------------------
;; macro views

(define (render-core-macro-def md)
  (list 'macro-def
        (hname-datum (macro-def-hname md))
        (macro-def-phase md)
        (macro-def-kind md)
        (list 'scope-ids (scope-ids->datum (macro-def-scope-set md)))
        (srcloc->datum (macro-def-srcloc md))
        (value->printable (macro-def-origin md))
        (value->printable (macro-def-transformer-id md))))

(define (render-core-export e)
  (list 'macro-export
        (macro-export-name e)
        (hname-datum (macro-export-hname e))
        (macro-export-space e)
        (macro-export-phase e)
        (value->printable (macro-export-origin e))))

(define (render-core-import i)
  (list 'macro-import
        (macro-import-local-name i)
        (hname-datum (macro-import-hname i))
        (macro-import-space i)
        (macro-import-phase i)
        (and (macro-import-source-module i)
             (entity-id->datum (macro-import-source-module i)))
        (value->printable (macro-import-origin i))))

(define (register-macro-views! session)
  ;; module/expanded-syntax
  (session-register-view!
   session 'sexp 'module/expanded-syntax 'module
   (lambda (value _store)
     (list 'expanded-module
           (module-pair-datum (expanded-module-module-id value))
           (list 'form-ids
                 (map entity-id->datum (expanded-module-form-ids value)))
           (syntax-tree-view->sexp (expanded-module-syntax-tree value)))))
  (session-register-view!
   session 'summary 'module/expanded-syntax 'module
   (lambda (value _store)
     (list 'expanded-module
           (module-id-path (expanded-module-module-id value))
           (module-id-lang (expanded-module-module-id value))
           (list 'form-count (length (expanded-module-form-ids value)))
           (syntax-tree-view->summary
            (expanded-module-syntax-tree value)))))
  ;; binding/scope
  (session-register-view!
   session 'sexp 'binding/scope 'module
   (lambda (value _store)
     (list 'module-binding-index
           (list 'module-scope
                 (scope-ids->datum
                  (module-binding-index-module-scope value)))
           (list 'bindings
                 (for/list ([b (in-list (module-binding-index-bindings value))])
                   (list 'binding-def
                         (value->printable (binding-def-id b))
                         (binding-def-space b)
                         (hname-datum (binding-def-hname b))
                         (list 'scope-ids
                               (scope-ids->datum (binding-def-scope-set b)))
                         (binding-def-kind b)
                         (value->printable (binding-def-payload-id b))
                         (srcloc->datum (binding-def-source-srcloc b))
                         (value->printable (binding-def-origin b)))))
           (list 'by-hname
                 (for/list ([kv (in-list
                                 (sorted-hash->list
                                  (module-binding-index-binding-by-hname value)))])
                   (list (hname-datum (car kv))
                         (value->printable (cdr kv))))))))
  (session-register-view!
   session 'summary 'binding/scope 'module
   (lambda (value _store)
     (list 'module-binding-index
           (list 'scope-count
                 (scope-set-count (module-binding-index-module-scope value)))
           (list 'binding-count
                 (length (module-binding-index-bindings value)))
           (list 'hname-count
                 (hash-count (module-binding-index-binding-by-hname value))))))
  ;; macro/definitions
  (session-register-view!
   session 'sexp 'macro/definitions 'module
   (lambda (value _store)
     (list 'macro-definitions
           (map render-core-macro-def value))))
  (session-register-view!
   session 'summary 'macro/definitions 'module
   (lambda (value _store)
     (list 'macro-definitions (list 'count (length value)))))
  ;; macro/interface
  (session-register-view!
   session 'sexp 'macro/interface 'module
   (lambda (value _store)
     (list 'macro-interface
           (module-pair-datum (macro-interface-module-id value))
           (list 'exports
                 (map render-core-export (macro-interface-exports value)))
           (list 'imports
                 (map render-core-import (macro-interface-imports value))))))
  (session-register-view!
   session 'summary 'macro/interface 'module
   (lambda (value _store)
     (list 'macro-interface
           (list 'export-count (length (macro-interface-exports value)))
           (list 'import-count (length (macro-interface-imports value))))))
  ;; module/protocol
  (session-register-view!
   session 'sexp 'module/protocol 'module
   (lambda (value _store)
     (list 'module-protocol
           (module-pair-datum (module-protocol-module-id value))
           (list 'requires
                 (for/list ([r (in-list (module-protocol-requires value))])
                   (list 'protocol-require
                         (entity-id->datum (protocol-require-result-form-id r))
                         (map entity-id->datum (protocol-require-result-paths r))
                         (value->printable (protocol-require-result-origin r))
                         (protocol-require-result-replace? r)
                         (map render-core-import
                              (protocol-require-result-imports r)))))
           (list 'provides
                 (for/list ([p (in-list (module-protocol-provides value))])
                   (list 'protocol-provide
                         (entity-id->datum (protocol-provide-result-form-id p))
                         (value->printable (protocol-provide-result-origin p))
                         (protocol-provide-result-replace? p)
                         (map render-core-export
                              (protocol-provide-result-exports p))))))))
  (session-register-view!
   session 'summary 'module/protocol 'module
   (lambda (value _store)
     (list 'module-protocol
           (list 'require-count (length (module-protocol-requires value)))
           (list 'provide-count (length (module-protocol-provides value))))))
  ;; module/graph
  (session-register-view!
   session 'sexp 'module/graph 'module
   (lambda (value _store)
     (list 'module-graph
           (list 'source-order
                 (map entity-id->datum (module-graph-source-order value)))
           (list 'nodes
                 (for/list ([n (in-list (module-graph-nodes value))])
                   (list 'module-node
                         (module-pair-datum (module-node-module-id n))
                         (module-node-lang n)
                         (srcloc->datum (module-node-source-srcloc n))
                         (map entity-id->datum
                              (module-node-require-form-ids n))
                         (map entity-id->datum
                              (module-node-provide-form-ids n)))))
           (list 'require-edges
                 (for/list ([e (in-list (module-graph-require-edges value))])
                   (list 'require-edge
                         (module-pair-datum (require-edge-from e))
                         (module-pair-datum (require-edge-to e))
                         (entity-id->datum (require-edge-form-id e))
                         (list 'require-spec
                               (require-spec-kind (require-edge-spec e))
                               (map entity-id->datum
                                    (require-spec-paths
                                     (require-edge-spec e)))
                               (value->printable
                                (require-spec-raw (require-edge-spec e))))
                         (require-edge-phase e)
                         (value->printable (require-edge-origin e))
                         (require-edge-replace? e)
                         (require-edge-form-index e)
                         (srcloc->datum (require-edge-srcloc e))))))))
  (session-register-view!
   session 'summary 'module/graph 'module
   (lambda (value _store)
     (list 'module-graph
           (list 'node-count (length (module-graph-nodes value)))
           (list 'edge-count
                 (length (module-graph-require-edges value)))
           (list 'source-order-count
                 (length (module-graph-source-order value))))))
  ;; expansion/order
  (session-register-view!
   session 'sexp 'expansion/order 'module
   (lambda (value _store)
     (list 'expansion-order (map entity-id->datum value))))
  (session-register-view!
   session 'summary 'expansion/order 'module
   (lambda (value _store)
     (list 'expansion-order (list 'count (length value))))))

(define (register-frontend-views! session)
  (register-reader-views! session)
  (register-macro-views! session))
