#lang racket/base

;; Pure module-level data model.
;;
;; Frontend output is a `program`.  Each module has a typed namespace, parsed
;; import/export requests, a protocol request list, and the expanded syntax
;; stream.  Macro implementations live in a side table because transformer
;; procedures are not pure data.

(provide
 (struct-out program)
 (struct-out module)
 (struct-out namespace)
 (struct-out binding-entry)
 (struct-out macro-type)
 (struct-out origin)
 (struct-out import-request)
 (struct-out require-result)
 (struct-out export-request)
 (struct-out protocol-request)
 (struct-out module-graph)
 (struct-out dependency-edge)
 empty-namespace
 namespace-add
 namespace-ref
 namespace-entries
 make-module-graph
 graph-empty
 graph-edges
 graph-add-edge
 graph-order
 graph-dependencies
 graph-dependents
 graph-cycle?
 empty-origin
 defined-origin
 imported-origin
 boot-origin
 prelude-origin)

(require racket/list
         racket/match
         "../common/api.rkt")

;; origin: where a namespace entry came from.
(struct origin (kind from) #:transparent)
;; kind : 'defined | 'imported | 'boot | 'prelude
;; from : hname | #f

(define empty-origin (origin 'defined #f))
(define (defined-origin) (origin 'defined #f))
(define (imported-origin id) (origin 'imported id))
(define (boot-origin) (origin 'boot #f))
(define (prelude-origin lang) (origin 'prelude lang))

;; Minimal frontend type marker for macros.  A later types/ module can replace
;; this with the full macro type.
(struct macro-type (phase) #:transparent)

;; One exported/local name in a space.
(struct binding-entry (name id type origin) #:transparent)
;; name : symbol           ; nominal/export name
;; id   : hname            ; the real identity used by later passes
;; type : any              ; #f until a language consumer fills it
;; origin : origin

(struct namespace (value type macro label) #:transparent)
;; each field : hash[symbol -> binding-entry]

(define (empty-namespace)
  (namespace (make-hash) (make-hash) (make-hash) (make-hash)))

(define (namespace-space ns space)
  (case space
    [(value) (namespace-value ns)]
    [(type) (namespace-type ns)]
    [(macro) (namespace-macro ns)]
    [(label) (namespace-label ns)]
    [else (error 'namespace "unknown space: ~a" space)]))

(define (namespace-ref ns space name)
  (hash-ref (namespace-space ns space) name #f))

(define (namespace-add ns space name entry)
  (hash-set! (namespace-space ns space) name entry)
  ns)

(define (namespace-entries ns space)
  (hash-values (namespace-space ns space)))

;; An import request is a parsed require spec together with the module paths
;; it mentions and the spaces it may import.
(struct import-request (spec paths spaces origin replace?) #:transparent)
;; spec     : require-spec
;; paths    : (listof module-path)
;; spaces   : (listof 'value 'type 'macro 'label)
;; origin   : 'source | 'macro
;; replace? : boolean

;; What the require handler returns to the module expander.  Keeping the
;; parsed requests here means the require form is parsed once (the graph and
;; the module data are built from the same value).  `effective-defs` is the
;; definition list after an `(replace (require ...))` has removed conflicting
;; local definitions.
(struct require-result (imports requests import-bindings effective-defs) #:transparent)
;; imports  : hash[local-name -> (list hname transformer source-path)]
;; requests : (listof import-request), source order
;; import-bindings : (listof binding-event) from resolve-imports
;; effective-defs  : (listof binding-event) after replace

(struct export-request (spec origin replace?) #:transparent)
;; spec     : parsed provide spec
;; origin   : 'source | 'macro
;; replace? : boolean

(struct protocol-request (kind target name replace?) #:transparent)
;; kind     : 'layout-bind | 'bind-rt-entry
;; target   : identifier syntax (resolved later by a language consumer)
;; name     : symbol | #f
;; replace? : boolean

;; An expanded module.  `scope` is the explicit module scope-set used by
;; language consumers to install imported bindings.  `iface` is the assembled
;; macro interface (an explicit `module-interface`), built from the raw
;; `export-requests` by the same pure pass a consumer would use.
(struct module
  (path lang scope syntax definitions bindings import-bindings
        imports export-requests iface protocol source-form)
  #:transparent)
;; path   : module-path
;; lang   : symbol
;; scope  : scope-set
;; syntax : (listof stx)
;; definitions : (listof def-req)      ; explicit producer requests, source order
;; bindings    : (listof binding-event) ; identities allocated from definitions
;; import-bindings : (listof binding-event) ; resolved imports (owned spaces)
;; imports : (listof import-request)
;; export-requests : (listof export-request)
;; iface : module-interface            ; assembled from export-requests
;; protocol : (listof protocol-request)
;; source-form : stx

;; A program is a set of modules plus a typed dependency graph.
(struct program
  (source-order modules graph phase1-store layout-module)
  #:transparent)
;; source-order : (listof module-path)，确定性顺序
;; modules      : hash[module-path -> module]
;; graph        : module-graph
;; phase1-store : phase1-store            ; opaque transformer values, keyed by hname
;; layout-module : module-path | #f

;; ---------------------------------------------------------------------------
;; dependency graph

(struct dependency-edge (from to kinds requests origin) #:transparent)
;; kinds : (listof 'macro 'value 'type 'label 'protocol)
;; requests : (listof import-request)
;; origin : 'source | 'macro

(struct module-graph (edges) #:transparent)

(define graph-empty (module-graph '()))
(define (make-module-graph edges) (module-graph edges))
(define (graph-edges g) (module-graph-edges g))

(define (graph-add-edge g from to kinds requests origin)
  (define normalized-kinds
    (remove-duplicates (filter symbol? kinds)))
  (cond
    [(null? normalized-kinds) g]
    [else
     (define old
       (for/first ([e (in-list (module-graph-edges g))]
                   #:when (and (equal? (dependency-edge-from e) from)
                               (equal? (dependency-edge-to e) to)))
         e))
     (if old
         (module-graph
          (for/list ([e (in-list (module-graph-edges g))])
            (if (eq? e old)
                (dependency-edge from to
                                 (remove-duplicates
                                  (append (dependency-edge-kinds e) normalized-kinds))
                                 (append (dependency-edge-requests e) requests)
                                 (dependency-edge-origin e))
                e)))
         (module-graph
          (append (module-graph-edges g)
                  (list (dependency-edge from to normalized-kinds requests origin)))))] ))

(define (edge-has-kind? e kinds)
  (for/or ([k (in-list kinds)])
    (memq k (dependency-edge-kinds e))))

(define (graph-dependencies g path #:kinds [kinds '(macro value type label protocol)])
  (for/list ([e (in-list (module-graph-edges g))]
             #:when (and (equal? (dependency-edge-from e) path)
                         (edge-has-kind? e kinds)))
    (dependency-edge-to e)))

(define (graph-dependents g path #:kinds [kinds '(macro value type label protocol)])
  (for/list ([e (in-list (module-graph-edges g))]
             #:when (and (equal? (dependency-edge-to e) path)
                         (edge-has-kind? e kinds)))
    (dependency-edge-from e)))

;; Deterministic topological order restricted to the selected edge kinds.
;; Nodes not mentioned by any selected edge are emitted at their source-order
;; position among ready nodes.
(define (graph-order g source-order #:kinds [kinds '(macro value type label protocol)])
  (define nodes (remove-duplicates source-order))
  (define node-set (make-hash))
  (for ([n (in-list nodes)]) (hash-set! node-set n #t))
  (define selected
    (for/list ([e (in-list (module-graph-edges g))]
               #:when (and (hash-has-key? node-set (dependency-edge-from e))
                           (hash-has-key? node-set (dependency-edge-to e))
                           (edge-has-kind? e kinds)))
      e))

  ;; Edge direction is `dependent -> provider`.  A node is ready when it has
  ;; no remaining provider dependencies, so providers are emitted first.
  (define pending (make-hash))   ; node -> number of unprocessed providers
  (define dependents (make-hash)) ; provider -> dependents
  (for ([n (in-list nodes)])
    (hash-set! pending n 0)
    (hash-set! dependents n '()))
  (for ([e (in-list selected)])
    (define from (dependency-edge-from e))
    (define to (dependency-edge-to e))
    (unless (equal? from to)
      (hash-set! pending from (add1 (hash-ref pending from 0)))
      (hash-set! dependents to (cons from (hash-ref dependents to '())))))

  (define result '())
  (define remaining nodes)
  (let loop ()
    (define ready
      (for/list ([n (in-list remaining)]
                 #:when (zero? (hash-ref pending n 0)))
        n))
    (cond
      [(null? ready)
       (if (null? remaining)
           (reverse result)
           (error 'module-graph "dependency cycle: ~a" remaining))]
      [else
       (define n (car ready))
       (set! result (cons n result))
       (set! remaining (remove n remaining))
       (for ([from (in-list (hash-ref dependents n '()))])
         (hash-set! pending from (sub1 (hash-ref pending from 0))))
       (loop)])))

(define (graph-cycle? g source-order #:kinds [kinds '(macro value type label protocol)])
  (with-handlers ([exn:fail? (lambda (_e) #t)])
    (graph-order g source-order #:kinds kinds)
    #f))
