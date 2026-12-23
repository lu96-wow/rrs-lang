#lang racket/base

;; Program expansion: discover the macro expansion dependency graph while
;; expanding, and record both the graph and the actual DFS completion order.
;;
;; A module is expanded on demand when a macro-relevant require is encountered.
;; Every required module is still registered as a module-graph node (including
;; host modules and value-only dependencies loaded on demand); only modules
;; whose require may import macros are expanded recursively while resolving an
;; importer.  Remaining registered modules are expanded afterwards.
;;
;; The output is a `macro-program`: expanded syntax, macro bindings, macro
;; interfaces, the shared module graph, its macro-relevance projection, the
;; actual expansion order, and the explicit phase-store.

(provide expand-program
         program-expand-order)

(require racket/list
         "../common/api.rkt"
         "../common/module-spec.rkt"
         "../common/module-graph.rkt"
         "module-graph-view.rkt"
         "../common/error.rkt"
         "host-module.rkt"
         "phase-store.rkt"
         "expand.rkt"
         "model.rkt"
         "graph.rkt"
         "interface.rkt")

(define (module-form-path form)
  (define els (syntax-list-elements form))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'modules (format "bad module form: ~a" (stx->datum form)) form))
  (define p (stx->datum (cadr els)))
  (datum->module-path p))

(define (module-form-lang form)
  (define els (syntax-list-elements form))
  (define l (stx->datum (caddr els)))
  (unless (symbol? l)
    (raise-syntax-error 'modules (format "module language must be a symbol: ~a" l) form))
  l)

(define (expand-program forms
                       #:host-modules [host-modules (hash)]
                       #:load-module [load-module #f]
                       #:scope-world [scope-world (make-scope-world)])
  (define module-forms (make-hash))
  (define canonical-paths (make-hash))
  (define source-order-rev '())
  (define mgraph-builder (make-module-graph-builder))

  (define (host-module-for path)
    (for/first ([pr (in-list (hash->list host-modules))]
                #:when (module-path=? (car pr) path))
      (cdr pr)))

  (define (register-form! form)
    (define p (module-form-path form))
    (define key (module-path-key p))
    (when (hash-has-key? canonical-paths key)
      (raise-syntax-error 'modules (format "duplicate module path: ~a" p) form))
    (when (host-module-for p)
      (raise-syntax-error 'modules (format "module path collides with a host module: ~a" p) form))
    (hash-set! canonical-paths key p)
    (hash-set! module-forms p form)
    (set! source-order-rev (cons p source-order-rev))
    (module-graph-builder-add-node! mgraph-builder p (module-form-lang form))
    p)

  (for ([form (in-list forms)]) (register-form! form))

  (define (registered-path p)
    (hash-ref canonical-paths (module-path-key p) #f))

  (define (ensure-module-loaded! dep importer)
    (cond
      [(registered-path dep) (void)]
      [load-module
       (define form (load-module dep))
       (unless (stx? form)
         (raise-syntax-error 'modules (format "module loader returned no module for ~a (required by ~a)" dep importer) dep))
       (define p (module-form-path form))
       (unless (module-path=? p dep)
         (raise-syntax-error 'modules (format "loaded module path ~a does not match required path ~a" p dep) form))
       (register-form! form)]
      [else (void)]))

  (define states (make-hash))
  (define expanded (make-hash))
  (define require-counters (make-hash))
  (define (next-require-index! importer)
    (define n (hash-ref require-counters importer 0))
    (hash-set! require-counters importer (add1 n))
    n)
  (define stack '())
  (define order-rev '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (handle-require! importer req-form replace? store importer-defs)
    (define origin (if (syntax-property req-form 'origin) 'macro 'source))
    (define form-index (next-require-index! importer))
    (define request
      (parse-macro-require-form req-form phase-runtime origin replace? form-index))
    (define specs (macro-require-request-specs request))

    ;; Flatten explicit phases once.  These items drive both the full graph and
    ;; the macro-relevance projection.
    (define spec-items
      (append*
       (for/list ([spec (in-list specs)])
         (require-spec-items spec (macro-require-request-phase request)))))

    (define all-paths
      (remove-duplicates
       (append*
        (for/list ([item (in-list spec-items)])
          (require-spec-paths (require-item-spec item))))
       #:key module-path-key))

    ;; Every require target must have a module-graph node before any edge is
    ;; recorded.  Loading here only reads/registers the form; macro expansion
    ;; of the dependency happens below only when the edge may import a macro.
    (for ([dep (in-list all-paths)])
      (define host (host-module-for dep))
      (cond
        [host
         (module-graph-builder-add-node! mgraph-builder dep
                                         (host-module-lang host))]
        [(equal? dep importer)
         (raise-syntax-error 'modules (format "module ~a requires itself" importer) req-form)]
        [else
         (ensure-module-loaded! dep importer)
         (unless (registered-path dep)
           (raise-syntax-error 'modules (format "module ~a requires unknown module ~a" importer dep) req-form))]))

    ;; Record the full require graph.  Projections decide what each consumer
    ;; owns; the graph itself is not filtered here.
    (module-graph-builder-add-require-form! mgraph-builder importer req-form)
    (for ([item (in-list spec-items)])
      (define phase (require-item-phase item))
      (define spec (require-item-spec item))
      (for ([dep (in-list (require-spec-paths spec))])
        (module-graph-builder-add-require-edge!
         mgraph-builder importer dep req-form spec
         phase origin replace? form-index)))

    (define relevant-paths
      (remove-duplicates
       (append*
        (for/list ([item (in-list spec-items)]
                   #:when (require-spec-may-import-macro? (require-item-spec item)))
          (require-spec-paths (require-item-spec item))))
       #:key module-path-key))

    (define ifaces (make-hash))
    (for ([dep (in-list relevant-paths)])
      (define host (host-module-for dep))
      (cond
        [host
         (set! store (phase-store-merge store (host-module-transformers host)))
         (hash-set! ifaces (module-path-key dep) (host-module-interface host))]
        [else
         (define dep* (or (registered-path dep) dep))
         (define-values (dep-mod store*) (expand-one! dep* store))
         (set! store store*)
         (hash-set! ifaces (module-path-key dep) (macro-module-interface dep-mod))]))

    (define filtered-request
      (macro-require-request (macro-require-request-form request)
                             (macro-require-request-specs request)
                             relevant-paths
                             (macro-require-request-phase request)
                             (macro-require-request-origin request)
                             (macro-require-request-replace? request)
                             (macro-require-request-form-index request)))
    (define-values (result diags)
      (resolve-macro-imports (list filtered-request) ifaces importer-defs
                             (scope-set-ids (stx-scopes req-form))))
    (raise-diagnostics! diags)

    (values result store))

  (define (expand-one! path store)
    (case (state path)
      [(expanded) (values (hash-ref expanded path) store)]
      [(expanding)
       (raise-syntax-error 'modules
         (format "macro require cycle: ~a" (reverse (cons path stack)))
         (hash-ref module-forms path))]
      [else
       (hash-set! states path 'expanding)
       (set! stack (cons path stack))
       (define form (hash-ref module-forms path))
       (define-values (mod store*)
         (expand-module form
                        (lambda (req-form replace? store defs)
                          (handle-require! path req-form replace? store defs))
                        #:provide-handler
                        (lambda (provide-form)
                          (module-graph-builder-add-provide-form!
                           mgraph-builder path provide-form))
                        #:phase-store store
                        #:scope-world scope-world))
       (hash-set! expanded path mod)
       (hash-set! states path 'expanded)
       (set! stack (cdr stack))
       (set! order-rev (cons path order-rev))
       (values mod store*)]))

  (define store empty-phase-store)
  ;; Expand each registered module in source order.  Modules recursively pulled
  ;; in by macro requires are already marked expanded and skipped here; modules
  ;; loaded on demand for value-only requires are picked up on later iterations.
  (let loop ()
    (define next
      (for/first ([p (in-list (reverse source-order-rev))]
                  #:unless (eq? (state p) 'expanded))
        p))
    (when next
      (define-values (_mod store*) (expand-one! next store))
      (set! store store*)
      (loop)))

  (define source-order (reverse source-order-rev))
  (define mgraph (module-graph-builder->graph mgraph-builder))
  (define modules
    (for/list ([p (in-list source-order)])
      (list p (hash-ref expanded p))))

  (make-macro-program source-order (reverse order-rev) modules mgraph
                      (module-graph->macro-graph mgraph)
                      store))

(define (program-expand-order program)
  (macro-program-expansion-order program))
