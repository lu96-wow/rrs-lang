#lang racket/base

;; Layer 2 rt program analysis orchestrator.
;;
;; Reads Layer 1 facets, reconstructs legacy macro-modules, runs the six
;; language passes, commits typed core-record facets to the session store, and
;; finally emits (program, program/core-index).

(provide register-rt-facets!
         analyze-rt-program!)

(require racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         "../../driver/session.rkt"
         (prefix-in bs: "../../frontend/bridge-syntax.rkt")
         (prefix-in frt: "../../frontend/reader/rt.rkt")
         (prefix-in shared: "../../frontend/macro/shared.rkt")
         (prefix-in c: "../../compat/compiler/common/api.rkt")
         (prefix-in cd: "../../compat/compiler/common/diagnostic.rkt")
         (prefix-in ce: "../../compat/compiler/common/error.rkt")
         (prefix-in cmacro: "../../compat/compiler/macro/model.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-imports: "../../compat/frontend/imports.rkt")
         "bridge-data.rkt"
         "declare-layer.rkt"
         "parse-layer.rkt"
         "check-layer.rkt"
         "optimize-layer.rkt"
         "storage-layer.rkt"
         "lower-layer.rkt"
         "views.rkt")

;; ---------------------------------------------------------------------------
;; registration

(define (register-rt-facets! session)
  (register-declare-facets! session)
  (register-parse-facets! session)
  (register-check-facets! session)
  (register-optimize-facets! session)
  (register-storage-facets! session)
  (register-lower-facets! session)
  (register-rt-views! session)
  (void))

;; ---------------------------------------------------------------------------
;; runtime module set / order

(define runtime-form-heads
  '(define-var define-fun define struct layout-struct))

(define (mm-has-runtime-form? mm)
  (ormap (lambda (f)
           (and (pair? f) (memq (car f) runtime-form-heads) #t))
         (map c:stx->datum (cmacro:macro-module-syntax mm))))

(define (rt-runtime-module? mm)
  (and mm
       (eq? (cmacro:macro-module-lang mm) 'rt)
       (or (mm-has-runtime-form? mm)
           (null? (cmacro:macro-module-definitions mm)))))

(define (find-module-graph store module-ids)
  (for/or ([mid (in-list module-ids)]
           #:when (ci:module-id? mid))
    (ci:store-get store mid 'module/graph)))

(define (available-module-ids store module-ids graph)
  (define source (if graph
                     (cm:module-graph-source-order graph)
                     module-ids))
  (define all (remove-duplicates (append source module-ids) equal?))
  (filter (lambda (mid)
            (and (ci:module-id? mid)
                 (ci:store-has? store mid 'module/expanded-syntax)))
          all))

(define (runtime-order runtime-mids graph)
  ;; Returns (values order cycle-diag-or-#f).  Provider-first DFS matching
  ;; compat module-graph-order.
  (define runtime-set (make-hash))
  (for ([mid (in-list runtime-mids)])
    (hash-set! runtime-set mid #t))
  (define edges
    (if graph
        (for/list ([e (in-list (cm:module-graph-require-edges graph))]
                   #:when (and (eq? (cm:require-edge-phase e) 'runtime)
                               (hash-has-key? runtime-set (cm:require-edge-from e))
                               (hash-has-key? runtime-set (cm:require-edge-to e))))
          (cons (cm:require-edge-from e) (cm:require-edge-to e)))
        '()))
  (define adj (make-hash))
  (for ([mid (in-list runtime-mids)])
    (hash-set! adj mid '()))
  (for ([e (in-list edges)])
    (define from (car e))
    (define to (cdr e))
    (when (not (equal? from to))
      (hash-set! adj from (cons to (hash-ref adj from '())))))
  (define state (make-hash))
  (define order-rev '())
  (define cycle #f)
  (define (cycle-path path node)
    (define suffix
      (let loop ([p path])
        (cond
          [(null? p) '()]
          [(equal? (car p) node) p]
          [else (loop (cdr p))])))
    (append suffix (list node)))
  (define (visit! node path)
    (unless cycle
      (case (hash-ref state node 'new)
        [(done) (void)]
        [(visiting)
         (set! cycle (cycle-path path node))]
        [else
         (hash-set! state node 'visiting)
         (define path* (append path (list node)))
         (for ([dep (in-list (reverse (hash-ref adj node '())))])
           (unless cycle (visit! dep path*)))
         (unless cycle
           (hash-set! state node 'done)
           (set! order-rev (cons node order-rev)))])))
  (for ([mid (in-list runtime-mids)])
    (unless cycle (visit! mid '())))
  (if cycle
      (values '()
              (ci:make-diagnostic 'module 'error 'rt-program #f #f 'module
                                  (format "module dependency cycle: ~a" cycle)
                                  '() #f))
      (values (reverse order-rev) #f)))

;; ---------------------------------------------------------------------------
;; helpers for legacy reconstruction / diagnostics

(define (find-fun-decl-by-label decls label)
  (findf (lambda (fd) (equal? (old:fun-decl-label fd) label))
         (old:rt-declarations-funs decls)))

(define (provider-decls-table store processed-mids)
  (for/hash ([mid (in-list processed-mids)])
    (define decls (legacy-declarations-from-store store mid))
    (values (ci:module-id-path mid) decls)))

(define (legacy-entry-function-for-module store module-id decls)
  (define me (ci:store-get store module-id 'module/entry))
  (define fid (and me (cm:module-entry-entry-function me)))
  (and fid
       (let ([sid (ci:function-id-symbol fid)])
         (define fd
           (findf (lambda (fd)
                    (equal? (legacy-key->symbol-id (old:fun-decl-key fd) 'value)
                            sid))
                  (old:rt-declarations-funs decls)))
         (and fd
              (old:make-entry-function (old:fun-decl-key fd)
                                       (old:fun-decl-label fd))))))

(define (module-core-index-fids mci)
  (cond
    [(cir:core-module-index? mci)
     (cir:core-module-index-function-ids mci)]
    [(cm:module-core-index? mci)
     (cm:module-core-index-function-ids mci)]
    [else '()]))

(define (module-core-index-gids mci)
  (cond
    [(cir:core-module-index? mci)
     (cir:core-module-index-global-ids mci)]
    [(cm:module-core-index? mci)
     (cm:module-core-index-global-ids mci)]
    [else '()]))

(define (module-core-index-entry-label mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-entry-label mci)]
    [(cm:module-core-index? mci) (cm:module-core-index-entry-label mci)]
    [else #f]))

(define (module-core-index-image-init-label mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-image-init-label mci)]
    [(cm:module-core-index? mci) (cm:module-core-index-image-init-label mci)]
    [else #f]))

(define (emit-core-diagnostics! store ds)
  (for ([d (in-list ds)])
    (ci:store-add-diagnostic! store d))
  (void))

(define (emit-legacy-diagnostics! store ds owner)
  (emit-core-diagnostics!
   store
   (legacy-diagnostics->core-diagnostics ds owner)))

(define (copy-initial-const-funs! table initial)
  (when (hash? initial)
    (for ([(k v) (in-hash initial)])
      (unless (hash-has-key? table k)
        (hash-set! table k v))))
  table)

;; ---------------------------------------------------------------------------
;; analyze-rt-program!

(define (analyze-rt-program! session module-ids entry-module-id
                              #:image-init? [image-init? #t]
                              #:const-funs [initial-const-funs #f])
  (register-rt-facets! session)
  (define store (session-store session))
  (define current-owner (box 'rt-program))
  (define resolver (frt:session-source-resolver session))
  (parameterize ([bs:current-legacy-source-id-resolver resolver])
    (with-handlers
        ([exn:fail?
          (lambda (e)
            (define owner (unbox current-owner))
            (emit-core-diagnostics!
             store
             (legacy-exn->core-diagnostics e owner))
            #f)])
      (analyze-body session store module-ids entry-module-id
                    image-init? initial-const-funs current-owner))))

(define (analyze-module-step session store mid entry-mid scope-world
                           processed initial-const-funs image-init?)
  ;; Returns (values ok? new-processed).  Diagnostics are committed to the
  ;; store; errors are returned rather than raised.
  (let/ec return
    (define (fail-legacy! ds)
      (emit-legacy-diagnostics! store ds mid)
      (return (cons #f processed)))
    (define mm (shared:expanded-module->legacy-macro-module store mid))
    (define provider-table (provider-decls-table store processed))
    (define-values (imports import-diags)
      (with-handlers
          ([exn:fail?
            (lambda (e) (values #f (ce:exn->diagnostics e)))])
        (legacy-imports:project-rt-imports mm provider-table)))
    (when (pair? import-diags) (fail-legacy! import-diags))

    (define-values (decls declare-diags)
      (declare-module! session mid mm imports scope-world
                       (and (ci:module-id=? mid entry-mid) entry-mid)))
    (when (pair? declare-diags) (fail-legacy! declare-diags))

    (define decls* (legacy-declarations-from-store store mid))
    (unless decls*
      (error 'analyze-rt-program!
             "declare did not persist declarations for ~s"
             (ci:entity-id->datum mid)))

    (define-values (parse-result parse-diags)
      (parse-module! session mid mm decls* scope-world))
    (when (pair? parse-diags) (fail-legacy! parse-diags))
    (define raw-module (legacy-module-from-store store mid decls* 'raw))

    (define-values (check-result check-diags)
      (check-module! session mid raw-module decls*))
    (when (pair? check-diags) (fail-legacy! check-diags))
    (define typed-module (legacy-module-from-store store mid decls* 'typed))

    (define external-const-funs
      (copy-initial-const-funs!
       (const-funs-from-store store processed)
       initial-const-funs))
    (define-values (optimized-module optimize-diags)
      (optimize-module! session mid typed-module decls*
                        #:const-funs external-const-funs))
    (when (pair? optimize-diags) (fail-legacy! optimize-diags))
    (define optimized-store-module
      (legacy-module-from-store store mid decls* 'optimized))

    (define-values (plan-result plan-diags)
      (storage-module! session mid optimized-store-module decls*))
    (when (pair? plan-diags) (fail-legacy! plan-diags))
    (define plan-module
      (legacy-storage-plan-module-from-store store mid decls*))

    (define entry-fn (legacy-entry-function-for-module store mid decls*))
    (define entry-can-wrap?
      (and entry-fn
           (let ([fd (findf (lambda (fd)
                              (equal? (old:fun-decl-key fd)
                                      (old:entry-function-key entry-fn)))
                            (old:rt-declarations-funs decls*))])
             (and fd (null? (old:fun-decl-param-types fd))))))
    (define-values (lower-result lower-diags)
      (lower-module! session mid optimized-store-module decls* plan-module
                     #:entry-function entry-fn
                     #:image-init? (and image-init?
                                        (ci:module-id=? mid entry-mid)
                                        (or (not entry-fn) entry-can-wrap?))))
    (when (pair? lower-diags) (fail-legacy! lower-diags))

    (return (cons #t (append processed (list mid))))))

(define (analyze-body session store module-ids entry-module-id
                      image-init? initial-const-funs current-owner)
  (define scope-world
    (session-legacy-box session 'legacy-scope-world c:make-scope-world))
  (define graph (find-module-graph store module-ids))
  (define available (available-module-ids store module-ids graph))

  (define mm-by-mid
    (for/hash ([mid (in-list available)])
      (values mid (shared:expanded-module->legacy-macro-module store mid))))

  (define runtime-mids
    (for/list ([mid (in-list available)]
               #:when (rt-runtime-module? (hash-ref mm-by-mid mid #f)))
      mid))

  (cond
    [(null? runtime-mids)
     (ci:store-add-diagnostic!
      store
      (ci:make-diagnostic
       'driver 'error 'rt-program #f #f 'driver
       "no runtime module found in program"
       (list (cons 'modules
                   (for/list ([mid (in-list available)])
                     (ci:entity-id->datum mid))))
       #f))
     #f]
    [else
     (define-values (ordered-mids cycle-diag)
       (runtime-order runtime-mids graph))
     (cond
       [cycle-diag
        (ci:store-add-diagnostic! store cycle-diag)
        #f]
       [else
        (define entry-mid
          (cond
            [(and (ci:module-id? entry-module-id)
                  (member entry-module-id runtime-mids))
             entry-module-id]
            [(pair? runtime-mids) (car runtime-mids)]
            [else #f]))
        (define-values (ok? processed-mids)
          (let loop ([mids ordered-mids] [processed '()])
            (cond
              [(null? mids) (values #t processed)]
              [else
               (define mid (car mids))
               (set-box! current-owner mid)
               (define step-result
                 (analyze-module-step session store mid entry-mid scope-world
                                      processed initial-const-funs image-init?))
               (if (car step-result)
                   (loop (cdr mids) (cdr step-result))
                   (values #f processed))])))
        (if (not ok?)
            #f
            (let* ([module-cores
                    (for/list ([mid (in-list processed-mids)])
                      (ci:store-get store mid 'module/core))]
                   [function-ids (append* (map module-core-index-fids module-cores))]
                   [global-ids (append* (map module-core-index-gids module-cores))]
                   [entry-index (ci:store-get store entry-mid 'module/core)]
                   [program-key (ci:module-id-path entry-mid)]
                   [program-id (ci:make-program-id program-key)]
                   [program-index
                    (cm:make-program-core-index
                     program-id
                     processed-mids
                     function-ids
                     global-ids
                     (module-core-index-entry-label entry-index)
                     (module-core-index-image-init-label entry-index))])
              (ci:store-put! store
                             (ci:info-key program-id 'program/core-index)
                             program-index
                             #:producer 'rt-program)
              program-id))])]))
