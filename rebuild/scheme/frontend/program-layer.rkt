#lang racket/base

;; Layer S2 scheme program analysis orchestrator.
;;
;; Obtains the expanded legacy macro-program from the S1 session state (or
;; reconstructs it from store macro facets / re-expands when needed), runs the
;; frozen compat scheme frontend analysis, and commits every per-module and
;; program-wide result as typed scheme/core facets.

(provide register-scheme-facets!
         analyze-scheme-program!
         scheme-program-entry-label
         scheme-program-start-label
         scheme-program-entry-function-id
         scheme-program-entry-fn
         scheme-program-info-for)

(require racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in csyn: "../../core/syntax.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ocore: "../../compat/rt/compiler/core/api.rkt")
         (prefix-in c: "../../compat/rt/compiler/common/api.rkt")
         (prefix-in cmacro: "../../compat/rt/compiler/macro/model.rkt")
         (prefix-in cg: "../../compat/compiler/common/module-graph.rkt")
         (prefix-in cmgraph: "../../compat/compiler/macro/graph.rkt")
         (prefix-in cmphase: "../../compat/compiler/macro/phase-store.rkt")
         (prefix-in old: "../../compat/scheme/compiler/datum.rkt")
         (prefix-in cdeclare: "../../compat/scheme/compiler/declare.rkt")
         (prefix-in sprog: "../../compat/scheme/compiler/program.rkt")
         "../../driver/session.rkt"
         (prefix-in shared: "../../frontend/macro/shared.rkt")
         "macro-layer.rkt"
         "../records.rkt"
         "bridge-data.rkt"
         "declare-layer.rkt"
         "parse-layer.rkt"
         "closure-layer.rkt"
         "lower-layer.rkt"
         "views.rkt")

;; ---------------------------------------------------------------------------
;; registration

(define (register-scheme-facets! session)
  (register-declare-facets! session)
  (register-parse-facets! session)
  (register-closure-facets! session)
  (register-lower-facets! session)
  (define store (session-store session))
  (ci:register-schema!
   store
   (ci:make-facet-schema 'scheme/program 'program 'one
                         'scheme-program-info
                         #:producer 'scheme-program
                         #:views '(sexp summary)))
  (register-scheme-views! session)
  (void))

;; ---------------------------------------------------------------------------
;; legacy macro-program acquisition

(define (tagged-field x key)
  (and (pair? x)
       (let ([p (assq key (cdr x))])
         (and p (cadr p)))))

(define (legacy-program-module program path)
  (let ([p (assq path (cmacro:macro-program-modules program))])
    (and p (cadr p))))

(define (program-covers? program module-ids)
  (and program
       (andmap (lambda (mid)
                 (and (assq (ci:module-id-path mid)
                            (cmacro:macro-program-modules program))
                      #t))
               module-ids)))

(define (core-graph->legacy-graph graph path->mid)
  (define source-mids (cm:module-graph-source-order graph))
  (define paths (map ci:module-id-path source-mids))
  (define (node-lang p)
    (define mid (hash-ref path->mid p #f))
    (if mid (ci:module-id-lang mid) 'scheme))
  (define nodes
    (for/list ([p (in-list paths)])
      (list p (cg:make-module-node p (node-lang p) '() '()))))
  (define edges
    (for/list ([e (in-list (cm:module-graph-require-edges graph))])
      (define from (ci:module-id-path (cm:require-edge-from e)))
      (define to (ci:module-id-path (cm:require-edge-to e)))
      (cg:make-require-edge from to #f #f
                            (cm:require-edge-phase e)
                            'source #f 0)))
  (cg:make-module-graph paths nodes edges))

(define (reconstruct-legacy-program session module-ids)
  (define store (session-store session))
  (define graph
    (for/or ([mid (in-list module-ids)])
      (ci:store-get store mid 'module/graph)))
  (define source-mids
    (cond
      [graph
       (let* ([g-mids
               (filter (lambda (m) (and (ci:module-id? m)
                                        (ci:store-has? store m 'module/expanded-syntax)))
                       (cm:module-graph-source-order graph))]
              [extra
               (for/list ([mid (in-list module-ids)]
                          #:when (and (ci:module-id? mid)
                                      (ci:store-has? store mid 'module/expanded-syntax)
                                      (not (member mid g-mids))))
                 mid)])
         (append g-mids extra))]
      [else
       (filter (lambda (mid)
                 (and (ci:module-id? mid)
                      (ci:store-has? store mid 'module/expanded-syntax)))
               module-ids)]))
  ;; Every requested module must have been macro-expanded into the store.
  (unless (andmap (lambda (mid)
                    (and (ci:module-id? mid)
                         (ci:store-has? store mid 'module/expanded-syntax)))
                  module-ids)
    (error 'reconstruct-legacy-program
           "missing module/expanded-syntax facet"))
  (define path->mid
    (let ([h (make-hash)])
      (for ([mid (in-list source-mids)])
        (hash-set! h (ci:module-id-path mid) mid))
      h))
  (define paths (map ci:module-id-path source-mids))
  (define modules
    (for/list ([mid (in-list source-mids)])
      (list (ci:module-id-path mid)
            (shared:expanded-module->legacy-macro-module store mid))))
  (define expansion-paths
    (let ([first-order
           (for/or ([mid (in-list source-mids)])
             (ci:store-get store mid 'expansion/order))])
      (if (and first-order (list? first-order) (pair? first-order))
          (map ci:module-id-path first-order)
          paths)))
  (define legacy-graph
    (if graph
        (core-graph->legacy-graph graph path->mid)
        (cg:make-module-graph
         paths
         (for/list ([p (in-list paths)])
           (list p (cg:make-module-node p 'scheme '() '())))
         '())))
  (cmacro:make-macro-program
   paths
   expansion-paths
   modules
   legacy-graph
   (cmgraph:empty-macro-graph)
   (cmphase:empty-phase-store)))

(define (obtain-legacy-program! session module-ids entry-module-id)
  ;; 1. Prefer the S1 expanded session state.
  (define cached (session-legacy-ref session 'legacy-macro-program #f))
  (cond
    [(program-covers? cached module-ids) cached]
    [else
     ;; 2. Reconstruct from store macro facets when possible.
     (define reconstructed
       (with-handlers ([exn:fail? (lambda (_e) #f)])
         (reconstruct-legacy-program session module-ids)))
     (cond
       [(program-covers? reconstructed module-ids)
        (session-legacy-set! session 'legacy-macro-program reconstructed)
        reconstructed]
       [else
        ;; 3. Re-run S1 expansion for the requested module set if legacy reader
        ;;    module syntax is available in the session.
        (with-handlers ([exn:fail? (lambda (_e) (void))])
          (expand-scheme-program! session module-ids
                                  #:entry-module entry-module-id))
        (define reexpanded (session-legacy-ref session 'legacy-macro-program #f))
        (if (program-covers? reexpanded module-ids)
            reexpanded
            #f)])]))

;; ---------------------------------------------------------------------------
;; module-id table

(define (build-path->module-id-table session module-ids program rt-providers
                                     entry-module-id)
  (define store (session-store session))
  (define h (make-hash))
  (define (add! mid)
    (when (ci:module-id? mid)
      (hash-set! h (ci:module-id-path mid) mid)))
  (for ([mid (in-list module-ids)]) (add! mid))
  (for ([pair (in-list (ci:store-list store 'module/header))])
    (define hdr (cdr pair))
    (when (cm:module-header? hdr) (add! (cm:module-header-module-id hdr))))
  (when (ci:module-id? entry-module-id) (add! entry-module-id))
  (when program
    (for ([ent (in-list (cmacro:macro-program-modules program))])
      (define path (car ent))
      (define mm (cadr ent))
      (unless (hash-has-key? h path)
        (hash-set! h path
                   (ci:module-id
                    path
                    (or (and mm (cmacro:macro-module-lang mm)) 'scheme))))))
  (when (hash? rt-providers)
    (for ([k (in-list (hash-keys rt-providers))])
      (unless (hash-has-key? h k)
        (hash-set! h k (ci:module-id k 'rt)))))
  h)

(define (dedupe-preserving xs key)
  (define seen (make-hash))
  (for/fold ([out '()]) ([x (in-list xs)])
    (define k (key x))
    (if (hash-has-key? seen k)
        out
        (begin
          (hash-set! seen k #t)
          (append out (list x))))))

(define (emit-core-diagnostics! store ds)
  (for ([d (in-list ds)])
    (ci:store-add-diagnostic! store d))
  (void))


;; ---------------------------------------------------------------------------
;; scope-world adapter
;;
;; Layer S1 macro expansion stores its expander session state under the
;; session-private key 'legacy-scope-world.  The frozen compat tree carries two
;; byte-identical copies of the scope-world struct (compat/compiler/common vs
;; compat/rt/compiler/common), and S1's shared macro frontend uses the generic
;; copy while compat/scheme/compiler expects the rt copy.  Scope objects and
;; scope sets themselves are printable tagged lists, so only the mutable
;; scope-world struct identity differs.  We adapt it to a fresh rt scope-world
;; whose next scope id is above every scope id present in stored syntax, and
;; let scheme declare/parse install their own value/type bindings into it.

(define (all-module-ids-in-store store)
  (remove-duplicates
   (for/list ([pair (in-list (ci:store-list store 'module/header))])
     (cm:module-header-module-id (cdr pair)))
   equal?))

(define (max-scope-id-in-store store)
  (define max-id (box 0))
  (define (bump id)
    (when (and (exact-integer? id) (> id (unbox max-id)))
      (set-box! max-id id)))
  (define (bump-scope-set ss)
    (when (ci:scope-set? ss)
      (for ([id (in-list (ci:scope-set-ids ss))]) (bump id))))
  (define (bump-syntax-tree tree)
    (when (csyn:syntax-tree? tree)
      (for ([(k node) (in-hash (csyn:syntax-tree-nodes tree))])
        (bump-scope-set (csyn:syntax-node-scopes node)))))
  (for ([mid (in-list (all-module-ids-in-store store))])
    (define expanded (ci:store-get store mid 'module/expanded-syntax))
    (when expanded
      (bump-syntax-tree (cm:expanded-module-syntax-tree expanded)))
    (define tree (ci:store-get store mid 'syntax/tree))
    (when tree (bump-syntax-tree tree))
    (define bs (ci:store-get store mid 'binding/scope))
    (when (cm:module-binding-index? bs)
      (bump-scope-set (cm:module-binding-index-module-scope bs))
      (for ([b (in-list (cm:module-binding-index-bindings bs))])
        (bump-scope-set (cm:binding-def-scope-set b))))
    (for ([md (in-list (or (ci:store-get store mid 'macro/definitions) '()))])
      (when (cm:macro-def? md)
        (bump-scope-set (cm:macro-def-scope-set md)))))
  (unbox max-id))

(define (ensure-scheme-scope-world session store provided)
  (cond
    [(and provided (c:scope-world? provided)) provided]
    [(let ([w (session-legacy-ref session 'legacy-scope-world #f)])
       (and w (c:scope-world? w)))
     (session-legacy-ref session 'legacy-scope-world #f)]
    [else
     (define max-id (max-scope-id-in-store store))
     (define fresh (c:make-scope-world))
     ;; Advance the scope counter beyond every scope id present in syntax.
     (for ([_ (in-range (add1 max-id))])
       (c:new-scope fresh 'adapter-dummy))
     fresh]))

;; ---------------------------------------------------------------------------
;; analysis entry

(define (analyze-scheme-program! session module-ids entry-module-id
                                 #:rt-providers [rt-providers (hash)]
                                 #:scope-world [scope-world #f])
  (register-scheme-facets! session)
  (define store (session-store session))
  (define owner 'scheme-program)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (emit-core-diagnostics!
           store (legacy-exn->core-diagnostics e owner))
          #f)])
    (analyze-scheme-program-body! session store module-ids entry-module-id
                                  rt-providers scope-world owner)))

(define (analyze-scheme-program-body! session store module-ids entry-module-id
                                      rt-providers scope-world* owner)
  (define program (obtain-legacy-program! session module-ids entry-module-id))
  (cond
    [(not program)
     (emit-core-diagnostics!
      store
      (list (ci:make-diagnostic
             'scheme-require 'error owner #f #f 'scheme-program
             "no expanded macro program available for scheme analysis"
             (list (cons 'modules
                         (for/list ([mid (in-list module-ids)])
                           (ci:entity-id->datum mid))))
             #f)))
     #f]
    [else
     (define resolved-scope-world
       (ensure-scheme-scope-world session store scope-world*))
     (define legacy-rt-providers
       (normalize-rt-providers->legacy rt-providers))
     (define entry-mod-info
       (cond
         [(not entry-module-id) #f]
         [(ci:module-id? entry-module-id)
          (c:entry-module (ci:module-id-path entry-module-id))]
         [else (c:entry-module entry-module-id)]))
     (define-values (analysis analysis-diags)
       (with-handlers
           ([exn:fail?
             (lambda (e)
               (values #f (legacy-exn->core-diagnostics e owner)))])
         (sprog:analyze-scheme-program
          program entry-mod-info
          #:rt-providers legacy-rt-providers
          #:scope-world resolved-scope-world)))
     (cond
       [(pair? analysis-diags)
        (emit-core-diagnostics!
         store
         (legacy-diagnostics->core-diagnostics analysis-diags owner))
        #f]
       [(not analysis)
        (emit-core-diagnostics!
         store
         (list (ci:make-diagnostic
                'scheme-require 'error owner #f #f 'scheme-program
                "scheme program analysis failed without diagnostics"
                '() #f)))
        #f]
       [else
        (commit-scheme-analysis! session store analysis
                                 module-ids entry-module-id rt-providers
                                 owner)])]))

;; ---------------------------------------------------------------------------
;; commit analysis results into typed facets

(define (commit-scheme-analysis! session store analysis
                                 input-module-ids entry-module-id
                                 rt-providers owner)
  (define program (session-legacy-ref session 'legacy-macro-program #f))
  (define path->mid
    (build-path->module-id-table session input-module-ids program
                                 rt-providers entry-module-id))
  (define entry-path (sprog:scheme-program-analysis-entry-path analysis))
  (define entry-mid
    (or (hash-ref path->mid entry-path #f)
        (ci:module-id entry-path 'scheme)))
  (hash-set! path->mid entry-path entry-mid)
  (define analysis-entry (sprog:scheme-program-analysis-entry analysis))
  (define start-label (sprog:scheme-program-analysis-start-label analysis))
  (define results (sprog:scheme-program-analysis-modules analysis))

  ;; Program-wide identity caches keep closure/lower/declaration mappings
  ;; stable across modules.
  (define function-cache (make-hash))
  (define global-cache (make-hash))

  (define records
    (parameterize ([current-path->module-id path->mid]
                   [current-default-module-lang 'scheme])
      (for/list ([res (in-list results)])
        ;; compat `scheme-program-analysis-modules` returns (list path analysis)
        ;; pairs (not keyed module-result records).
        (define path (car res))
        (define a (cadr res))
        (define mid
          (or (hash-ref path->mid path #f)
              (let ([m (ci:module-id path 'scheme)])
                (hash-set! path->mid path m)
                m)))
        (define decls (old:s-analysis-declarations a))
        (define raw (old:s-analysis-module a))
        (define core (old:s-analysis-core a))
        (define is-entry? (equal? path entry-path))

        (define decl-ctx (declare-scheme-module! session mid decls))

        (define (fid-for-label label)
          (define key (label-key label))
          (or (hash-ref (scheme-decl-context-fun-label->fid decl-ctx)
                        key #f)
              (hash-ref function-cache key
                        (lambda ()
                          (define fid
                            (synthetic-label-function-id mid label))
                          (hash-set! function-cache key fid)
                          fid))))
        (define (gid-for-label label)
          (define key (label-key label))
          (or (hash-ref (scheme-decl-context-global-label->gid decl-ctx)
                        key #f)
              (hash-ref global-cache key
                        (lambda ()
                          (define gid
                            (synthetic-label-global-id mid label))
                          (hash-set! global-cache key gid)
                          gid))))

        (define parse-res
          (parse-scheme-module! session mid raw decl-ctx
                               #:global-id-for-label gid-for-label))
        (closure-scheme-module! session mid raw parse-res
                                #:function-id-for-label fid-for-label)
        (define module-entry-label
          (and is-entry?
               (legacy-label->core-label (old:s-entry-label a))))
        (define lower-res
          (lower-scheme-module! session mid core decl-ctx
                               #:function-id-for-label fid-for-label
                               #:global-id-for-label gid-for-label
                               #:entry-label module-entry-label))
        (list path mid decl-ctx lower-res is-entry?))))

  ;; --- combined program core index ----------------------------------------
  (define module-ids (map (lambda (r) (list-ref r 1)) records))
  (define lower-results (map (lambda (r) (list-ref r 3)) records))
  (define module-fids
    (append* (map scheme-module-core-result-function-ids lower-results)))
  (define all-globals
    (append* (map scheme-module-core-result-globals lower-results)))
  (define program-global-ids
    (dedupe-preserving (map car all-globals) values))

  (define combined-core (sprog:scheme-program-analysis-core-module analysis))
  (define start-legacy-label start-label)
  (define start-fun
    (findf (lambda (lf)
             (equal? (legacy-label-chain (ocore:core-fun-label lf))
                     (legacy-label-chain start-legacy-label)))
           (ocore:core-module-funs combined-core)))
  (unless start-fun
    (error 'commit-scheme-analysis!
           "combined scheme core is missing start function ~s"
           start-legacy-label))
  (define start-fid
    (let ([key (label-key start-legacy-label)])
      (or (hash-ref function-cache key #f)
          (let ([fid (synthetic-label-function-id entry-mid start-legacy-label)])
            (hash-set! function-cache key fid)
            fid))))
  (commit-scheme-start-function! session start-fid start-fun)
  (define program-fids (append module-fids (list start-fid)))

  (define program-key entry-path)
  (define program-id (ci:make-program-id program-key))
  (commit-scheme-program-index!
   session program-id module-ids
   program-fids program-global-ids
   (legacy-label->core-label start-label)
   #f)

  ;; --- scheme/program metadata -------------------------------------------
  (define entry-record
    (findf (lambda (r) (equal? (list-ref r 0) entry-path)) records))
  (define entry-decl-ctx (and entry-record (list-ref entry-record 2)))
  (define entry-label-legacy (old:s-entry-label analysis-entry))
  (define entry-fid
    (and entry-decl-ctx
         (hash-ref (scheme-decl-context-fun-label->fid entry-decl-ctx)
                   (label-key entry-label-legacy)
                   #f)))
  (define all-record-decls
    (append* (for/list ([r (in-list records)])
               (scheme-decl-context-typed-records (list-ref r 2)))))
  (define type-code-start 32)
  (define type-code-next
    (if (null? all-record-decls)
        type-code-start
        (max type-code-start
             (add1 (apply max
                          (map scheme-record-decl-type-code all-record-decls))))))
  (define program-info
    (scheme-program-info
     program-id
     module-ids
     entry-mid
     entry-fid
     (legacy-label->core-label entry-label-legacy)
     (legacy-label->core-label start-label)
     type-code-start
     type-code-next))
  (ci:store-put! store
                 (ci:info-key program-id 'scheme/program)
                 program-info
                 #:producer 'scheme-program)
  program-id)

;; ---------------------------------------------------------------------------
;; compatibility helpers

(define (scheme-program-info-for store program-id)
  (ci:store-get store program-id 'scheme/program))

(define (scheme-program-entry-label store program-id)
  (define info (scheme-program-info-for store program-id))
  (and info (scheme-program-info-entry-label info)))

(define (scheme-program-start-label store program-id)
  (define info (scheme-program-info-for store program-id))
  (and info (scheme-program-info-start-label info)))

(define (scheme-program-entry-function-id store program-id)
  (define info (scheme-program-info-for store program-id))
  (and info (scheme-program-info-entry-function-id info)))

(define (scheme-program-entry-fn store program-id)
  (scheme-program-entry-function-id store program-id))
