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
         "error.rkt"
         "host-module.rkt"
         "phase1-store.rkt"
         "expand.rkt"
         "macro-model.rkt"
         "macro-interface.rkt")

(define (module-form-path form)
  (define els (syntax-list-elements form))
  (unless (and els (>= (length els) 4))
    (error 'modules "bad module form: ~a" (stx->datum form)))
  (define p (stx->datum (cadr els)))
  (unless (symbol? p)
    (error 'modules "module path must be a symbol: ~a" p))
  p)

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
  (define graph (macro-graph '()))
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (handle-require! importer req-form replace? store importer-defs)
    (define origin (if (stx-property req-form 'origin) 'macro 'source))
    (define request (parse-macro-require-form req-form 0 origin replace? 0))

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

    (for ([dep (in-list relevant-paths)])
      (set! graph (macro-graph-add-edge graph importer dep 0 0)))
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

  (macro-program source-order modules graph store))

(define (program-expand-order program)
  (macro-graph-order (macro-program-graph program)
                     (macro-program-source-order program)))
