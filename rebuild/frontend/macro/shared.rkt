#lang racket/base

;; Layer 1 shared macro-frontend translator.
;;
;; Runs compat macro expansion inside the session, translates the resulting
;; macro-program into per-module store facets, and reconstructs legacy
;; macro-modules strictly from those facets for downstream language layers.

(provide register-macro-facets!
         expand-program!
         expand-rt-program!
         expanded-module->legacy-macro-module
         ;; typed helper records used as workaround payloads
         (struct-out binding-id)
         (struct-out binding-extra)
         (struct-out require-raw-name)
         (struct-out require-raw-spec))

(require racket/list
         racket/string
         "../../core/info/api.rkt"
         "../../core/module.rkt"
         "../../core/syntax.rkt"
         "../../driver/session.rkt"
         "../bridge-syntax.rkt"
         "../views.rkt"
         "../reader/rt.rkt"
         (prefix-in c: "../../compat/compiler/common/api.rkt")
         (prefix-in cms: "../../compat/compiler/common/module-spec.rkt")
         (prefix-in cg: "../../compat/compiler/common/module-graph.rkt")
         (prefix-in cm: "../../compat/compiler/macro/api.rkt"))

;; ---------------------------------------------------------------------------
;; workaround records for fields core does not define

(struct binding-id (index) #:transparent)
;; Extra legacy binding facts not present in core binding-def.
(struct binding-extra (kind phase name form-index origin-symbol source-path)
  #:transparent)

(struct require-raw-name (space name) #:transparent)
(struct require-raw-spec (kind payload) #:transparent)

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-macro-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (make-facet-schema 'module/expanded-syntax 'module 'one
                             'expanded-module
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'binding/scope 'module 'one
                             'module-binding-index
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'macro/definitions 'module 'collection
                             'macro-def-list
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'macro/interface 'module 'one
                             'macro-interface
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'module/protocol 'module 'one
                             'module-protocol
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'module/graph 'module 'one
                             'module-graph
                             #:producer 'frontend-macro
                             #:views '(sexp summary))
          (make-facet-schema 'expansion/order 'module 'one
                             'module-id-list
                             #:producer 'frontend-macro
                             #:views '(sexp summary)))])
    (register-schema! store schema))
  (register-macro-views! session)
  (void))

(define (put-macro-facet! session entity facet value
                          #:origin [origin #f]
                          #:deps [deps '()])
  (store-put! (session-store session)
              (info-key entity facet)
              value
              #:producer 'frontend-macro
              #:deps deps
              #:origin origin))

(define (commit-compat-exn! session e owner)
  (define resolver (session-source-resolver session))
  (for ([d (in-list (legacy-exn->new-diagnostics
                     e #:owner owner #:resolver resolver))])
    (store-add-diagnostic! (session-store session) d)))

;; ---------------------------------------------------------------------------
;; hname / scope / origin conversion

(define (legacy-hname->hname h)
  (cond
    [(hname? h) h]
    [(c:hname? h)
     (define id (c:hname-id h))
     (define key
       (cond
         [(c:module-id? id)
          (make-module-key (c:module-id-path id)
                           (c:module-id-phase id)
                           (c:module-id-defined-sym id))]
         [(c:key? id)
          (make-local-key (c:key-name id) (c:key-id id))]
         [else id]))
     (make-hname (c:hname-space h) key (c:hname-spelling h))]
    [else
     (make-hname 'value (make-local-key (format "~a" h) 0) #f)]))

(define (hname->legacy-hname h)
  (cond
    [(c:hname? h) h]
    [(hname? h)
     (define key (hname-key h))
     (define id
       (cond
         [(module-key? key)
          (c:module-id (module-key-path key)
                       (module-key-phase key)
                       (module-key-defined-sym key))]
         [(local-key? key)
          (c:key (local-key-name key) (local-key-id key))]
         [else key]))
     (c:hname (hname-space h) id (hname-spelling h))]
    [else h]))

(define (scope-ids->scope-set ids [module-scope #f])
  (define by-id
    (if module-scope
        (for/hash ([sc (in-list (scope-set-scopes module-scope))])
          (values (scope-id sc) sc))
        (hash)))
  (make-scope-set
   (for/list ([id (in-list ids)])
     (hash-ref by-id id
               (lambda () (make-scope id 'binding-scope #f))))))

(define (legacy-origin-symbol->origin sym loc)
  (cond
    [(origin? sym) sym]
    [(eq? sym 'source) (origin 'source loc #f #f)]
    [(eq? sym 'macro) (synthetic-origin loc #f 'macro)]
    [(symbol? sym) (synthetic-origin loc #f sym)]
    [else (origin 'source loc #f #f)]))

(define (origin->legacy-symbol o [default 'source])
  (cond
    [(not o) default]
    [(origin? o)
     (case (origin-kind o)
       [(source) 'source]
       [(synthetic) (or (origin-reason o) 'macro)]
       [else default])]
    [(symbol? o) o]
    [else default]))

(define (kind->space kind)
  (case kind
    [(transformer) 'macro]
    [(phase-value) 'value]
    [else 'macro]))

(define (space->kind space)
  (case space
    [(macro) 'transformer]
    [(value) 'phase-value]
    [else 'transformer]))

;; ---------------------------------------------------------------------------
;; small syntax helpers

(define (legacy-form-head-symbol s)
  (and (c:stx? s)
       (let ([els (c:syntax-list-elements s)])
         (and els
              (pair? els)
              (c:identifier? (car els))
              (c:stx-e (car els))))))

(define (syntax-node->plain-datum tree id)
  (define node (syntax-tree-ref tree id))
  (define kind (syntax-node-kind node))
  (define p (syntax-node-payload node))
  (cond
    [(eq? kind 'atom) (atom-syntax-value p)]
    [(and (eq? kind 'literal-form)
          (literal-syntax? p)
          (eq? (literal-syntax-kind p) 'host-vector))
     (for/vector ([cid (in-list (or (syntax-node-child-ids node) '()))])
       (syntax-node->plain-datum tree cid))]
    [else
     (define elems
       (for/list ([cid (in-list (or (syntax-node-child-ids node) '()))])
         (syntax-node->plain-datum tree cid)))
     (define tail
       (and (syntax-node-tail-id node)
            (syntax-node->plain-datum tree (syntax-node-tail-id node))))
     (cond
       [(not tail) elems]
       [(null? elems) tail]
       [else
        (let loop ([xs elems])
          (if (null? (cdr xs))
              (cons (car xs) tail)
              (cons (car xs) (loop (cdr xs)))))] )]))

(define (make-form-index tree)
  (define table (make-hash))
  (define (walk id)
    (define node (syntax-tree-ref tree id))
    (define key (cons (syntax-node->plain-datum tree id)
                      (syntax-node-srcloc node)))
    (unless (hash-has-key? table key)
      (hash-set! table key id))
    (for ([cid (in-list (or (syntax-node-child-ids node) '()))])
      (walk cid))
    (when (syntax-node-tail-id node)
      (walk (syntax-node-tail-id node))))
  (for ([rid (in-list (syntax-tree-root-ids tree))])
    (walk rid))
  table)

(define (find-form-node-id tree index legacy-form)
  (and tree
       (let* ([loc (legacy-srcloc->srcloc (c:stx-srcloc legacy-form))]
              [datum (c:stx->datum legacy-form)])
         (or (and index (hash-ref index (cons datum loc) #f))
             (let ([head (legacy-form-head-symbol legacy-form)])
               (define (walk id)
                 (define node (syntax-tree-ref tree id))
                 (cond
                   [(and head
                         (eq? (syntax-node-kind node) 'protocol-form)
                         (protocol-form-syntax? (syntax-node-payload node))
                         (eq? (protocol-form-syntax-raw-head
                               (syntax-node-payload node))
                              head)
                         (equal? (syntax-node-srcloc node) loc))
                    id]
                   [else
                    (let loop ([ids
                                (append (or (syntax-node-child-ids node) '())
                                        (if (syntax-node-tail-id node)
                                            (list (syntax-node-tail-id node))
                                            '()))])
                      (and (pair? ids)
                           (or (walk (car ids)) (loop (cdr ids))))) ]))
               (let loop ([ids (syntax-tree-root-ids tree)])
                 (and (pair? ids)
                      (or (walk (car ids)) (loop (cdr ids))))))))))

(define (forms->form-ids tree index forms)
  (if (not tree)
      '()
      (reverse
       (for/fold ([acc '()]) ([f (in-list forms)])
         (define id (find-form-node-id tree index f))
         (if id (cons id acc) acc)))))

(define (store-header-srcloc store mid)
  (define h (store-get store mid 'module/header))
  (and h (module-header-header-srcloc h)))

;; ---------------------------------------------------------------------------
;; legacy -> core: macro records

(define (legacy-macro-def->core md module-scope fallback-loc)
  (define h (legacy-hname->hname (cm:macro-def-hname md)))
  (define ss (scope-ids->scope-set (cm:macro-def-scope-ids md) module-scope))
  (define loc fallback-loc)
  (make-macro-def h
                  (cm:macro-def-phase md)
                  (cm:macro-def-kind md)
                  ss
                  loc
                  (legacy-origin-symbol->origin
                   (cm:macro-def-origin md) loc)
                  #f))

(define (legacy-macro-binding->core b module-scope index fallback-loc)
  (define kind (cm:macro-binding-kind b))
  (define phase (cm:macro-binding-phase b))
  (define h (legacy-hname->hname (cm:macro-binding-hname b)))
  (define name (cm:macro-binding-name b))
  (define ss (scope-ids->scope-set (cm:macro-binding-scope-ids b)
                                   module-scope))
  (define origin-sym (cm:macro-binding-origin b))
  (define source-path (cm:macro-binding-source-path b))
  (define form-index (cm:macro-binding-form-index b))
  (define extra (binding-extra kind phase name form-index
                               origin-sym source-path))
  (define core-kind
    (cond
      [(eq? origin-sym 'imported) 'import]
      [(eq? kind 'transformer) 'macro-def]
      [(eq? kind 'phase-value) 'phase-value]
      [else kind]))
  (make-binding-def (binding-id index)
                    (kind->space kind)
                    h
                    ss
                    core-kind
                    extra
                    fallback-loc
                    (legacy-origin-symbol->origin origin-sym fallback-loc)))

(define (legacy-export->core e loc)
  (make-macro-export (cm:macro-export-name e)
                     (legacy-hname->hname (cm:macro-export-hname e))
                     (kind->space (cm:macro-export-kind e))
                     (cm:macro-export-phase e)
                     (legacy-origin-symbol->origin
                      (cm:macro-export-origin e) loc)))

(define (legacy-import->core i loc path->mid)
  (define source-path (cm:macro-import-source-path i))
  (make-macro-import (cm:macro-import-name i)
                     (legacy-hname->hname (cm:macro-import-hname i))
                     (kind->space (cm:macro-import-kind i))
                     (cm:macro-import-phase i)
                     (and source-path (path->mid source-path))
                     (synthetic-origin loc #f 'imported)))

;; ---------------------------------------------------------------------------
;; legacy -> core: protocol and graph

(define (legacy-require-result->core r tree index path->mid fallback-loc)
  (define form (cm:macro-require-form r))
  (define form-id (find-form-node-id tree index form))
  (define loc
    (or (legacy-srcloc->srcloc (c:stx-srcloc form))
        fallback-loc))
  (protocol-require-result
   form-id
   (map path->mid (cm:macro-require-paths r))
   (legacy-origin-symbol->origin (cm:macro-require-origin r) loc)
   (cm:macro-require-replace? r)
   (for/list ([im (in-list (cm:macro-require-imports r))])
     (legacy-import->core im loc path->mid))))

(define (legacy-provide-result->core p tree index path->mid fallback-loc)
  (define form (cm:macro-provide-form p))
  (define form-id (find-form-node-id tree index form))
  (define loc
    (or (legacy-srcloc->srcloc (c:stx-srcloc form))
        fallback-loc))
  (protocol-provide-result
   form-id
   (legacy-origin-symbol->origin (cm:macro-provide-origin p) loc)
   (cm:macro-provide-replace? p)
   (for/list ([ex (in-list (cm:macro-provide-exports p))])
     (legacy-export->core ex loc))))

(define (legacy-spec-kind spec)
  (cond
    [(cms:req-path? spec) 'path]
    [(cms:req-rename? spec) 'rename]
    [(cms:req-prefix? spec) 'prefix]
    [(cms:req-only? spec) 'only]
    [(cms:req-except? spec) 'except]
    [(cms:req-for-phase? spec) 'for-phase]
    [else 'path]))

(define (legacy-name-spec->raw n)
  (require-raw-name (cms:name-spec-space n)
                    (cms:name-spec-name n)))

(define (legacy-spec->raw spec path->mid)
  (define kind (legacy-spec-kind spec))
  (define payload
    (case kind
      [(path) (path->mid (cms:req-path-path spec))]
      [(rename)
       (list (path->mid (cms:req-rename-path spec))
             (for/list ([pr (in-list (cms:req-rename-pairs spec))])
               (list (legacy-name-spec->raw (car pr)) (cadr pr))))]
      [(prefix)
       (list (cms:req-prefix-prefix spec)
             (legacy-spec->raw (cms:req-prefix-inner spec) path->mid))]
      [(only)
       (list (path->mid (cms:req-only-path spec))
             (map legacy-name-spec->raw (cms:req-only-names spec)))]
      [(except)
       (list (path->mid (cms:req-except-path spec))
             (map legacy-name-spec->raw (cms:req-except-names spec)))]
      [(for-phase)
       (list (cms:req-for-phase-phase spec)
             (map (lambda (s) (legacy-spec->raw s path->mid))
                  (cms:req-for-phase-specs spec)))]
      [else #f]))
  (require-raw-spec kind payload))

(define (legacy-spec->core spec path->mid)
  (define kind (legacy-spec-kind spec))
  (require-spec kind
                (map path->mid (cms:require-spec-paths spec))
                (legacy-spec->raw spec path->mid)))

(define (legacy-module-graph->core g path->mid tree-for-mid index-for-mid store)
  (define source-paths (cg:module-graph-source-order g))
  (define source-order (map path->mid source-paths))
  (define nodes
    (for/list ([p (in-list source-paths)])
      (define mid (path->mid p))
      (define ln (cg:module-graph-node g p))
      (define tree (tree-for-mid mid))
      (define index (index-for-mid mid))
      (make-module-node
       mid
       (cg:module-node-lang ln)
       (store-header-srcloc store mid)
       (forms->form-ids tree index (cg:module-node-require-forms ln))
       (forms->form-ids tree index (cg:module-node-provide-forms ln)))))
  (define edges
    (for/list ([e (in-list (cg:module-graph-require-edges g))])
      (define from (path->mid (cg:require-edge-from e)))
      (define to (path->mid (cg:require-edge-to e)))
      (define form (cg:require-edge-form e))
      (define loc (legacy-srcloc->srcloc (c:stx-srcloc form)))
      (define tree (tree-for-mid from))
      (define index (index-for-mid from))
      (define form-id (find-form-node-id tree index form))
      (make-require-edge
       from to form-id
       (legacy-spec->core (cg:require-edge-spec e) path->mid)
       (cg:require-edge-phase e)
       (legacy-origin-symbol->origin (cg:require-edge-origin e) loc)
       (cg:require-edge-replace? e)
       (cg:require-edge-form-index e)
       loc)))
  (make-module-graph source-order nodes edges))

;; ---------------------------------------------------------------------------
;; core -> legacy reconstruction helpers

(define (core-export->legacy e)
  (cm:make-macro-export
   (macro-export-name e)
   (space->kind (macro-export-space e))
   (hname->legacy-hname (macro-export-hname e))
   (macro-export-phase e)
   (origin->legacy-symbol (macro-export-origin e) 'defined)))

(define (core-import->legacy i)
  (cm:make-macro-import
   (macro-import-local-name i)
   (space->kind (macro-import-space i))
   (hname->legacy-hname (macro-import-hname i))
   (macro-import-phase i)
   (and (macro-import-source-module i)
        (module-id-path (macro-import-source-module i)))))

(define (core-binding->legacy b)
  (define extra (binding-def-payload-id b))
  (define h (binding-def-hname b))
  (cond
    [(binding-extra? extra)
     (cm:make-macro-binding
      (binding-extra-kind extra)
      (binding-extra-phase extra)
      (hname->legacy-hname h)
      (binding-extra-name extra)
      (scope-set-ids (binding-def-scope-set b))
      (binding-extra-form-index extra)
      (binding-extra-origin-symbol extra)
      (binding-extra-source-path extra))]
    [else
     (cm:make-macro-binding
      (space->kind (binding-def-space b))
      c:phase-runtime
      (hname->legacy-hname h)
      (or (hname-spelling h) 'anonymous)
      (scope-set-ids (binding-def-scope-set b))
      0
      (origin->legacy-symbol (binding-def-origin b) 'source)
      #f)]))

(define (core-macro-def->legacy d bindings)
  (define h (macro-def-hname d))
  (define extra
    (for/first ([b (in-list bindings)]
                #:when (let ([x (binding-def-payload-id b)])
                         (and (binding-extra? x)
                              (hname? (binding-def-hname b))
                              (hname=? (binding-def-hname b) h)
                              (eq? (binding-extra-kind x) (macro-def-kind d)))))
      (binding-def-payload-id b)))
  (define name
    (cond
      [(and (binding-extra? extra) (binding-extra-name extra))
       (binding-extra-name extra)]
      [(hname-spelling h) (hname-spelling h)]
      [else 'anonymous]))
  (define form-index
    (if (binding-extra? extra) (binding-extra-form-index extra) 0))
  (cm:make-macro-def
   (macro-def-kind d)
   (macro-def-phase d)
   (hname->legacy-hname h)
   name
   (scope-set-ids (macro-def-scope-set d))
   form-index
   (origin->legacy-symbol (macro-def-origin d) 'source)))

(define (core-require-result->legacy r tree)
  (define form-id (protocol-require-result-form-id r))
  (define form
    (if (and tree form-id)
        (syntax-tree-node->legacy-stx tree form-id)
        (c:datum->syntax #f (list 'require))))
  (cm:make-macro-require
   form
   (map module-id-path (protocol-require-result-paths r))
   (origin->legacy-symbol (protocol-require-result-origin r) 'source)
   (protocol-require-result-replace? r)
   (map core-import->legacy (protocol-require-result-imports r))))

(define (core-provide-result->legacy p tree)
  (define form-id (protocol-provide-result-form-id p))
  (define form
    (if (and tree form-id)
        (syntax-tree-node->legacy-stx tree form-id)
        (c:datum->syntax #f (list 'provide))))
  (cm:make-macro-provide
   form
   (origin->legacy-symbol (protocol-provide-result-origin p) 'source)
   (protocol-provide-result-replace? p)
   (map core-export->legacy (protocol-provide-result-exports p))))

(define (core-protocol->legacy proto tree)
  (cm:make-macro-protocol
   (map (lambda (r) (core-require-result->legacy r tree))
        (module-protocol-requires proto))
   (map (lambda (p) (core-provide-result->legacy p tree))
        (module-protocol-provides proto))))

(define (core-interface->legacy iface module-id)
  (cm:make-macro-interface
   (module-id-path module-id)
   (module-id-lang module-id)
   (map core-export->legacy (macro-interface-exports iface))
   (map core-import->legacy (macro-interface-imports iface))))

(define (make-legacy-module-source-form store module-id else-forms)
  (define path (module-id-path module-id))
  (define lang (module-id-lang module-id))
  (define header (store-get store module-id 'module/header))
  (define loc
    (if header
        (srcloc->legacy-srcloc (module-header-header-srcloc header))
        #f))
  (define reader-tree (store-get store module-id 'syntax/tree))
  (define body-forms
    (if reader-tree
        (syntax-tree->legacy-stx reader-tree)
        else-forms))
  (c:syntax-list-rebuild
   (append (list (c:datum->syntax #f 'module)
                 (c:datum->syntax #f path)
                 (c:datum->syntax #f lang))
           body-forms)
   loc
   c:empty-scope-set
   '()))

(define (expanded-module->legacy-macro-module store module-id)
  (define expanded (store-get store module-id 'module/expanded-syntax))
  (unless expanded
    (error 'expanded-module->legacy-macro-module
           "missing module/expanded-syntax facet for ~s"
           (entity-id->datum module-id)))
  (define tree (expanded-module-syntax-tree expanded))
  (define forms
    (syntax-tree->legacy-stx tree (expanded-module-form-ids expanded)))
  (define bindex (store-get store module-id 'binding/scope))
  (define module-scope
    (if bindex
        (scope-set->legacy-scope-set
         (module-binding-index-module-scope bindex))
        c:empty-scope-set))
  (define core-bindings
    (if bindex (module-binding-index-bindings bindex) '()))
  (define legacy-bindings (map core-binding->legacy core-bindings))
  (define defs
    (let ([ds (store-get store module-id 'macro/definitions)])
      (for/list ([d (in-list (or ds '()))])
        (core-macro-def->legacy d core-bindings))))
  (define iface
    (let ([if* (store-get store module-id 'macro/interface)])
      (if if*
          (core-interface->legacy if* module-id)
          (cm:make-macro-interface (module-id-path module-id)
                                   (module-id-lang module-id)
                                   '() '()))))
  (define proto
    (let ([p* (store-get store module-id 'module/protocol)])
      (if p*
          (core-protocol->legacy p* tree)
          (cm:make-macro-protocol '() '()))))
  (define source-form
    (make-legacy-module-source-form store module-id forms))
  (cm:make-macro-module
   (module-id-path module-id)
   (module-id-lang module-id)
   module-scope
   forms
   defs
   legacy-bindings
   proto
   iface
   source-form))

;; ---------------------------------------------------------------------------
;; expand-rt-program!

(define (program-module-lang program path)
  (define mm (cm:program-module program path))
  (and mm (cm:macro-module-lang mm)))

(define (expand-rt-program! session module-ids #:entry-module [entry-id #f])
  (expand-program! session module-ids
                   #:entry-module entry-id
                   #:load-module (lambda (dep)
                                   (read-legacy-module-file session dep))))

(define (expand-program! session module-ids
                         #:entry-module [entry-id #f]
                         #:load-module [load-module #f])
  (register-macro-facets! session)
  (define store (session-store session))
  (define scope-world
    (session-legacy-box session 'legacy-scope-world c:make-scope-world))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'frontend-macro)
                     (values '() '()))])
    (define resolver (session-source-resolver session))
    (define forms
      (for/fold ([acc '()]) ([mid (in-list module-ids)])
        (define stx
          (session-legacy-ref session
                              (list 'legacy-reader-module mid)
                              #f))
        (if (c:stx? stx) (append acc (list stx)) acc)))
    (define program
      (parameterize ([current-legacy-source-id-resolver resolver])
        (cm:expand-program
         forms
         #:load-module (or load-module
                           (lambda (dep)
                             (read-legacy-module-file session dep)))
         #:scope-world scope-world)))
    (session-legacy-set! session 'legacy-macro-program program)

    (define source-order (cm:macro-program-source-order program))
    (define expansion-order-paths
      (cm:macro-program-expansion-order program))

    (parameterize ([current-legacy-source-id-resolver resolver])
      (define path->mid-table (make-hash))
      (for ([m (in-list module-ids)])
        (hash-set! path->mid-table (module-id-path m) m))
      (define (path->mid p)
        (hash-ref!
         path->mid-table p
         (lambda ()
           (module-id p
                      (let ([lang (program-module-lang program p)])
                        (or lang 'rt))))))
      (define all-mids
        (for/list ([p (in-list source-order)])
          (path->mid p)))
      (define expansion-order
        (for/list ([p (in-list expansion-order-paths)])
          (path->mid p)))

      ;; Convert each module's macro-module to core values first so graph
      ;; conversion can consult all expanded trees.
      (define records
        (for/list ([p (in-list source-order)])
          (define mid (path->mid p))
          (define mm (cm:program-module program p))
          (define expanded
            (if mm
                (legacy-module-stx->expanded-module mid mm)
                (let ([tree-id (make-syntax-tree-id mid 1)])
                  (make-expanded-module
                   mid '()
                   (make-syntax-tree tree-id '() (make-hash))))))
          (define tree (expanded-module-syntax-tree expanded))
          (define index (make-form-index tree))
          (define module-scope
            (if mm
                (legacy-scope-set->scope-set (cm:macro-module-scope mm))
                empty-scope-set))
          (define header-loc (store-header-srcloc store mid))
          (define legacy-bindings
            (if mm (cm:macro-module-bindings mm) '()))
          (define core-bindings
            (for/list ([b (in-list legacy-bindings)] [i (in-naturals)])
              (legacy-macro-binding->core b module-scope i header-loc)))
          (define by-hname
            (for/fold ([h (hash)])
                      ([b (in-list core-bindings)])
              (hash-set h (binding-def-hname b) b)))
          (define bindex
            (make-module-binding-index module-scope core-bindings by-hname))
          (define defs
            (if mm
                (for/list ([d (in-list (cm:macro-module-definitions mm))])
                  (legacy-macro-def->core d module-scope header-loc))
                '()))
          (define iface
            (if mm
                (let ([if* (cm:macro-module-interface mm)])
                  (make-macro-interface
                   mid
                   (for/list ([e (in-list (cm:macro-interface-exports if*))])
                     (legacy-export->core e header-loc))
                   (for/list ([i (in-list (cm:macro-interface-imports if*))])
                     (legacy-import->core i header-loc path->mid))))
                (make-macro-interface mid '() '())))
          (define proto
            (if mm
                (let ([pr (cm:macro-module-protocol mm)])
                  (make-module-protocol
                   mid
                   (for/list ([r (in-list (cm:macro-protocol-requires pr))])
                     (legacy-require-result->core
                      r tree index path->mid header-loc))
                   (for/list ([p* (in-list (cm:macro-protocol-provides pr))])
                     (legacy-provide-result->core
                      p* tree index path->mid header-loc))))
                (make-module-protocol mid '() '())))
          (list mid mm expanded tree index bindex defs iface proto)))

      (define tree-map
        (for/hash ([rec (in-list records)])
          (values (car rec) (list-ref rec 3))))
      (define index-map
        (for/hash ([rec (in-list records)])
          (values (car rec) (list-ref rec 4))))
      (define graph
        (legacy-module-graph->core
         (cm:program-module-graph program)
         path->mid
         (lambda (mid) (hash-ref tree-map mid #f))
         (lambda (mid) (hash-ref index-map mid #f))
         store))

      (for ([rec (in-list records)])
        (define-values (mid mm expanded _tree _index bindex defs iface proto)
          (apply values rec))
        (put-macro-facet! session mid 'module/expanded-syntax expanded)
        (put-macro-facet! session mid 'binding/scope bindex)
        (put-macro-facet! session mid 'macro/definitions defs)
        (put-macro-facet! session mid 'macro/interface iface)
        (put-macro-facet! session mid 'module/protocol proto)
        (put-macro-facet! session mid 'module/graph graph)
        (put-macro-facet! session mid 'expansion/order expansion-order)
        (when mm
          (session-legacy-set!
           session (list 'legacy-macro-module mid) mm)))

      (values all-mids expansion-order))))
