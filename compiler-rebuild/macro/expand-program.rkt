#lang racket/base

;; Program expansion: discover the macro dependency graph while expanding.
;;
;; A module is expanded on demand when a macro-relevant require is encountered.
;; The output is a `macro-program`: expanded syntax, macro bindings, macro
;; interfaces, macro graph, and the explicit phase1-store.

(provide expand-program
         program-expand-order)

(require racket/list
         "../common/api.rkt"
         "../common/module-spec.rkt"
         "../common/module-graph.rkt"
         "module-graph-view.rkt"
         "../common/error.rkt"
         "host-module.rkt"
         "phase1-store.rkt"
         "expand.rkt"
         "model.rkt"
         "graph.rkt"
         "interface.rkt")

(define (module-form-path form)
  (define els (syntax-list-elements form))
  (unless (and els (>= (length els) 4))
    (error 'modules "bad module form: ~a" (stx->datum form)))
  (define p (stx->datum (cadr els)))
  (unless (symbol? p)
    (error 'modules "module path must be a symbol: ~a" p))
  p)

(define (module-form-lang form)
  (define els (syntax-list-elements form))
  (define l (stx->datum (caddr els)))
  (unless (symbol? l)
    (error 'modules "module language must be a symbol: ~a" l))
  l)

(define (expand-program forms #:host-modules [host-modules (hash)])
  (define module-forms (make-hash))
  (define source-order '())
  (for ([form (in-list forms)])
    (define p (module-form-path form))
    (when (hash-has-key? module-forms p)
      (error 'modules "duplicate module path: ~a" p))
    (when (hash-has-key? host-modules p)
      (error 'modules "module path collides with a host module: ~a" p))
    (hash-set! module-forms p form)
    (set! source-order (append source-order (list p))))

  (define states (make-hash))
  (define expanded (make-hash))
  (define mgraph empty-module-graph)
  (for ([p (in-list source-order)])
    (set! mgraph (module-graph-add-node mgraph p (module-form-lang (hash-ref module-forms p)))))
  (define require-counter 0)
  (define (next-require-index!)
    (begin0 require-counter (set! require-counter (add1 require-counter))))
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (handle-require! importer req-form replace? store importer-defs)
    (define origin (if (stx-property req-form 'origin) 'macro 'source))
    (define form-index (next-require-index!))
    (define request (parse-macro-require-form req-form 0 origin replace? form-index))
    (define specs (macro-require-request-specs request))

    ;; Record the full require graph first.  Projections decide what each
    ;; consumer owns; the graph itself is not filtered here.
    (set! mgraph (module-graph-add-require-form mgraph importer req-form))
    (for ([spec (in-list specs)])
      (for ([dep (in-list (require-spec-paths spec))])
        (set! mgraph
              (module-graph-add-require-edge mgraph importer dep req-form spec
                                             0 origin replace? form-index))))

    (define relevant-paths
      (remove-duplicates
       (append*
        (for/list ([spec (in-list (macro-require-request-specs request))]
                   #:when (require-spec-may-import-macro? spec))
          (require-spec-paths spec)))))

    (define ifaces (make-hash))
    (for ([dep (in-list relevant-paths)])
      (define host (hash-ref host-modules dep #f))
      (cond
        [host
         (set! store (phase1-store-merge store (host-module-transformers host)))
         (hash-set! ifaces dep (host-module-interface host))]
        [(hash-has-key? module-forms dep)
         (when (equal? dep importer)
           (error 'modules "module ~a requires itself" importer))
         (define-values (dep-mod store*)
           (expand-one! dep store))
         (set! store store*)
         (hash-set! ifaces dep (macro-module-interface dep-mod))]
        [else
         (error 'modules "module ~a requires unknown module ~a" importer dep)]))

    (define filtered-request
      (struct-copy macro-require-request request [paths relevant-paths]))
    (define-values (result diags)
      (resolve-macro-imports (list filtered-request) ifaces importer-defs
                             (scope-set-ids (stx-scopes req-form))))
    (raise-diagnostics! diags)

    (values result store))

  (define (expand-one! path store)
    (case (state path)
      [(expanded) (values (hash-ref expanded path) store)]
      [(expanding)
       (error 'modules "macro require cycle: ~a"
              (reverse (cons path stack)))]
      [else
       (hash-set! states path 'expanding)
       (set! stack (cons path stack))
       (define form (hash-ref module-forms path))
       (define-values (mod store*)
         (expand-module form
                        (lambda (req-form replace? store defs)
                          (handle-require! path req-form replace? store defs))
                        #:phase1-store store))
       (hash-set! expanded path mod)
       (hash-set! states path 'expanded)
       (set! stack (cdr stack))
       (values mod store*)]))

  (define store empty-phase1-store)
  (for ([p (in-list source-order)])
    (define-values (_mod store*) (expand-one! p store))
    (set! store store*))
  ;; A value-only require may have skipped a provider; expand leftovers.
  (for ([p (in-list source-order)])
    (define-values (_mod store*) (expand-one! p store))
    (set! store store*))

  (define modules
    (for/hash ([p (in-list source-order)])
      (values p (hash-ref expanded p))))

  ;; Provide forms are node data, not dependency edges.
  (for ([p (in-list source-order)])
    (define m (hash-ref expanded p))
    (for ([f (in-list (macro-module-syntax m))])
      (define e (syntax-list-elements f))
      (when (and e (eq? (stx-e (car e)) 'provide))
        (set! mgraph (module-graph-add-provide-form mgraph p f)))))

  (macro-program source-order modules mgraph
                 (module-graph->macro-graph mgraph)
                 store))

(define (program-expand-order program)
  (macro-graph-order (macro-program-macro-graph program)
                     (macro-program-source-order program)))
