#lang racket/base

;; Target macro-frontend data model.
;;
;; These shapes contain macro / phase-1 information only.  They never carry a
;; language value/type/label binding, a language interface, or a language type.

(provide
 (struct-out macro-program)
 (struct-out macro-module)
 (struct-out macro-def)
 (struct-out macro-binding)
 (struct-out macro-import)
 (struct-out macro-export)
 (struct-out macro-protocol)
 (struct-out macro-require)
 (struct-out macro-provide)
 (struct-out macro-interface)
 (struct-out macro-graph)
 (struct-out macro-edge)
 empty-macro-graph
 macro-graph-add-edge
 macro-program->datum
 macro-module->datum
 macro-def->datum
 macro-binding->datum
 macro-import->datum
 macro-export->datum
 macro-protocol->datum
 macro-require->datum
 macro-provide->datum
 macro-interface->datum
 macro-graph->datum
 macro-edge->datum
 macro-graph-order
 hname->datum)

(require racket/list
         "../common/api.rkt"
         "../common/module-graph.rkt"
         "phase1-store.rkt")

(struct macro-program (source-order modules module-graph macro-graph phase1-store) #:transparent)
;; source-order : (listof module-path)
;; modules      : hash[module-path -> macro-module]
;; module-graph : module-graph          ; full syntax-level require/provide graph
;; macro-graph  : macro-graph           ; macro-relevance projection
;; phase1-store : phase1-store

(struct macro-module
  (path lang scope syntax definitions bindings protocol interface source-form)
  #:transparent)
;; syntax       : (listof stx)  ; language-facing body
;; definitions  : (listof macro-def)
;; bindings     : (listof macro-binding)
;; protocol     : macro-protocol
;; interface    : macro-interface
;; source-form  : stx

(struct macro-def
  (kind phase hname name scope-ids form-index origin)
  #:transparent)
;; kind : transformer | phase1-value

(struct macro-binding
  (kind phase hname name scope-ids form-index origin source-path)
  #:transparent)
;; origin : source | macro | prelude | imported
;; source-path : #f | module-path

(struct macro-import (name kind hname phase source-path) #:transparent)
(struct macro-export (name kind hname phase origin) #:transparent)
;; origin : defined | imported

(struct macro-protocol (requires provides) #:transparent)
;; requires : (listof macro-require)
;; provides : (listof macro-provide)

(struct macro-require
  (form paths phase origin replace? imports)
  #:transparent)
;; imports : (listof macro-import)

(struct macro-provide
  (form phase origin replace? exports)
  #:transparent)
;; exports : (listof macro-export)

(struct macro-interface (path lang exports imports) #:transparent)

(struct macro-graph (edges) #:transparent)
(struct macro-edge (from to phase form-index) #:transparent)

(define empty-macro-graph (macro-graph '()))

(define (macro-graph-add-edge g from to phase form-index)
  (define old
    (for/first ([e (in-list (macro-graph-edges g))]
                #:when (and (equal? (macro-edge-from e) from)
                            (equal? (macro-edge-to e) to)
                            (= (macro-edge-phase e) phase)))
      e))
  (if old
      g
      (macro-graph (append (macro-graph-edges g)
                           (list (macro-edge from to phase form-index))))))

;; ---------------------------------------------------------------------------
;; datum views

(define (macro-def->datum d)
  (list 'macro-def
        (macro-def-kind d)
        (macro-def-phase d)
        (hname->datum (macro-def-hname d))
        (macro-def-name d)
        (macro-def-scope-ids d)
        (macro-def-form-index d)
        (macro-def-origin d)))

(define (macro-binding->datum b)
  (list 'macro-binding
        (macro-binding-kind b)
        (macro-binding-phase b)
        (hname->datum (macro-binding-hname b))
        (macro-binding-name b)
        (macro-binding-scope-ids b)
        (macro-binding-form-index b)
        (macro-binding-origin b)
        (macro-binding-source-path b)))

(define (macro-import->datum i)
  (list 'macro-import
        (macro-import-name i)
        (macro-import-kind i)
        (hname->datum (macro-import-hname i))
        (macro-import-phase i)
        (macro-import-source-path i)))

(define (macro-export->datum e)
  (list 'macro-export
        (macro-export-name e)
        (macro-export-kind e)
        (hname->datum (macro-export-hname e))
        (macro-export-phase e)
        (macro-export-origin e)))

(define (macro-require->datum r)
  (list 'macro-require
        (stx->datum (macro-require-form r))
        (macro-require-paths r)
        (macro-require-phase r)
        (macro-require-origin r)
        (macro-require-replace? r)
        (map macro-import->datum (macro-require-imports r))))

(define (macro-provide->datum p)
  (list 'macro-provide
        (stx->datum (macro-provide-form p))
        (macro-provide-phase p)
        (macro-provide-origin p)
        (macro-provide-replace? p)
        (map macro-export->datum (macro-provide-exports p))))

(define (macro-protocol->datum p)
  (list 'macro-protocol
        (map macro-require->datum (macro-protocol-requires p))
        (map macro-provide->datum (macro-protocol-provides p))))

(define (macro-interface->datum i)
  (list 'macro-interface
        (macro-interface-path i)
        (macro-interface-lang i)
        (map macro-export->datum (macro-interface-exports i))
        (map macro-import->datum (macro-interface-imports i))))

(define (macro-edge->datum e)
  (list 'macro-edge
        (macro-edge-from e)
        (macro-edge-to e)
        (macro-edge-phase e)
        (macro-edge-form-index e)))

(define (macro-graph->datum g)
  (list 'macro-graph (map macro-edge->datum (macro-graph-edges g))))

(define (macro-module->datum m)
  (list 'macro-module
        (macro-module-path m)
        (macro-module-lang m)
        (scope-set-ids (macro-module-scope m))
        (map stx->datum (macro-module-syntax m))
        (map macro-def->datum (macro-module-definitions m))
        (map macro-binding->datum (macro-module-bindings m))
        (macro-protocol->datum (macro-module-protocol m))
        (macro-interface->datum (macro-module-interface m))
        (stx->datum (macro-module-source-form m))))

(define (macro-program->datum p)
  (list 'macro-program
        (macro-program-source-order p)
        (for/list ([path (in-list (macro-program-source-order p))])
          (cons path
                (macro-module->datum
                 (hash-ref (macro-program-modules p) path))))
        (module-graph->datum (macro-program-module-graph p))
        (macro-graph->datum (macro-program-macro-graph p))
        (phase1-store->datum (macro-program-phase1-store p))))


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
