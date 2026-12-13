#lang racket/base

;; Program expansion: discover the macro dependency graph while expanding.
;;
;; A module is expanded on demand when a macro require is encountered.  The
;; resulting program is pure module data plus a typed dependency graph; opaque
;; transformer values live in the program's explicit `phase1-store`.

(provide expand-program
         program-expand-order
         program-runtime-order
         program-module
         program-order)

(require racket/list
         racket/match
         "../common/api.rkt"
         "binding.rkt"
         "interface.rkt"
         "error.rkt"
         "host-module.rkt"
         "model.rkt"
         "phase1-store.rkt"
         "spec.rkt"
         "expand.rkt")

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
  (define graph graph-empty)
  (define order-rev '())
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (handle-require! importer req-form replace? store importer-defs)
    (define origin (if (stx-property req-form 'origin) 'macro 'source))
    (define datas (stx->datum req-form))
    (unless (and (pair? datas) (eq? (car datas) 'require))
      (error 'modules "expected a require form: ~a" datas))
    (define specs (for/list ([d (in-list (cdr datas))]) (parse-require-spec d)))
    (define requests
      (for/list ([spec (in-list specs)])
        (import-request spec (require-spec-paths spec) (require-spec-spaces spec)
                        origin replace?)))

    (define ifaces (make-hash))
    (define macro-reqs '())
    (for ([spec (in-list specs)] [index (in-naturals 1)])
      (define request (list-ref requests (sub1 index)))
      (define paths (require-spec-paths spec))
      (define spaces (require-spec-spaces spec))
      (for ([dep (in-list paths)])
        (define host (hash-ref host-modules dep #f))
        (cond
          [host
           (when (memq 'macro spaces)
             (set! store
                   (phase1-store-merge store (host-module-transformers host)))
             (hash-set! ifaces dep (host-module-interface host)))]
          [(hash-has-key? module-forms dep)
           (when (equal? dep importer)
             (error 'modules "module ~a requires itself" importer))
           (when (memq 'macro spaces)
             (define-values (dep-mod store*)
               (expand-one! dep store))
             (set! store store*)
             (hash-set! ifaces dep (module-iface dep-mod)))]
          [else
           (error 'modules "module ~a requires unknown module ~a" importer dep)])
        (set! graph
              (graph-add-edge graph importer dep spaces (list request) origin)))
      (when (memq 'macro spaces)
        (set! macro-reqs
              (cons (require-req spec paths spaces 0 origin replace? index)
                    macro-reqs))))

    ;; Resolve only the macro namespace.  Value/type/label imports are deferred
    ;; to language consumers, so they are not validated against this interface.
    (define-values (events effective-defs diags)
      (resolve-imports (reverse macro-reqs) ifaces importer-defs
                       (scope-set-ids (stx-scopes req-form))
                       empty-initial-env
                       #:spaces '(macro)))
    (raise-diagnostics! diags)

    (define imports (make-hash))
    (for ([be (in-list events)] #:when (eq? (binding-event-space be) 'macro))
      (define hn (binding-event-hname be))
      (define transformer
        (or (phase1-store-ref store hn)
            (error 'modules "macro ~a from ~a has no implementation"
                   (binding-event-name be)
                   (binding-event-source-path be))))
      (hash-set! imports (binding-event-name be)
                 (list hn transformer (binding-event-source-path be))))
    (values (require-result imports (reverse requests) events effective-defs)
            store))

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
       (set! order-rev (cons path order-rev))
       (values mod store*)]))

  (define store empty-phase1-store)
  (for ([p (in-list source-order)])
    (define-values (_mod store*) (expand-one! p store))
    (set! store store*))
  ;; A value/type-only require may have skipped a provider; expand leftovers.
  (for ([p (in-list source-order)])
    (define-values (_mod store*) (expand-one! p store))
    (set! store store*))

  (define modules
    (for/hash ([p (in-list source-order)])
      (values p (hash-ref expanded p))))

  ;; Module-language / profile checks that do not depend on a language
  ;; consumer.
  (define (module-lang-of p)
    (cond
      [(hash-ref expanded p #f) => module-lang]
      [(hash-ref host-modules p #f) => host-module-lang]
      [else #f]))
  (define (profile-allows? importer dep)
    (or (eq? importer dep)
        (and (eq? importer 'asm) (memq dep '(asm rt)))))
  (define layout-paths
    (for/list ([p (in-list source-order)]
               #:when (eq? (module-lang (hash-ref expanded p)) 'layout))
      p))
  (when (> (length layout-paths) 1)
    (error 'modules "more than one layout module: ~a" layout-paths))
  (for ([p (in-list source-order)])
    (define m (hash-ref expanded p))
    (define lang (module-lang m))
    (case lang
      [(layout)
       (when (or (pair? (module-imports m)) (pair? (module-export-requests m)))
         (error 'modules "layout module ~a may not require or provide" p))]
      [else
       (for ([req (in-list (module-imports m))])
         (for ([dep (in-list (import-request-paths req))])
           (define dep-lang (module-lang-of dep))
           (when (eq? dep-lang 'layout)
             (error 'modules "module ~a may not require layout module ~a" p dep))
           (unless (profile-allows? lang dep-lang)
             (error 'modules "module ~a (~a) may not require ~a (~a)"
                    p lang dep dep-lang))))]))

  ;; At most one bind-rt-entry in the whole program.  The image driver still
  ;; requires exactly one for a full image.
  (define rt-entry-count
    (for*/fold ([n 0]) ([p (in-list source-order)]
                        [req (in-list (module-protocol (hash-ref expanded p)))]
                        #:when (eq? (protocol-request-kind req) 'bind-rt-entry))
      (add1 n)))
  (when (> rt-entry-count 1)
    (error 'modules "more than one bind-rt-entry in the program"))

  (define layout-module
    (and (pair? layout-paths) (car layout-paths)))

  (program source-order modules graph store layout-module))

(define (program-module program path)
  (hash-ref (program-modules program) path #f))

(define (program-order program #:kinds [kinds '(macro value type label protocol)])
  (graph-order (program-graph program)
               (program-source-order program)
               #:kinds kinds))

(define (program-expand-order program)
  (program-order program #:kinds '(macro)))

(define (program-runtime-order program)
  (program-order program #:kinds '(value type label)))
