#lang racket/base

;; Module macro environment: letrec bindings, require/provide, phase setup.
;;
;; The output is a macro-module.  Value/type/label semantics are not handled
;; here; protocol forms stay in the language-facing syntax.

(provide expand-module)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/error.rkt"
         "../common/protocol-path.rkt"
         "expand-basic.rkt"
         "phase-expand.rkt"
         "context.rkt"
         "phase-env.rkt"
         "phase-store.rkt"
         "initial-env.rkt"
         "head.rkt"
         "model.rkt"
         "binding.rkt"
         "interface.rkt"
         "module-env.rkt"
         "module-phase.rkt"
         "module-output.rkt")

;; ---------------------------------------------------------------------------
;; module expansion

;; require-handler : (require-form, replace?, phase-store, defs
;;                   -> (values macro-require-result phase-store))
;;
;; `phase-store` holds the opaque transformer values.  It is threaded through
;; expansion: a definition adds to it, an import reads from it, and the final
;; store is returned to the caller.  No mutable side table escapes.
(define (expand-module module-stx
                       [require-handler #f]
                       #:provide-handler [provide-handler #f]
                       #:phase-store [phase-store empty-phase-store]
                       #:scope-world [scope-world #f])
  (define world (or scope-world
                    (error 'expand-module "missing #:scope-world")))
  (define els (syntax-list-elements module-stx))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" module-stx))
  (match-define (list _ path-stx lang-stx body ...) els)
  (define path (stx->datum path-stx))
  (unless (module-path? path)
    (raise-syntax-error 'module "module path must be a symbol or path list" path-stx))
  (unless (symbol? (stx-e lang-stx))
    (raise-syntax-error 'module "module language must be a symbol" lang-stx))
  (define lang (stx-e lang-stx))
  (define source-dir (module-source-directory path))

  ;; Resolve source paths in protocol forms at the module boundary too, so
  ;; macro-generated require/provide with path strings use the same absolute
  ;; s-exp identifiers as reader-normalized source forms.
  (define (normalize-protocol-form form)
    (define-values (form* _deps) (resolve-protocol-form form source-dir))
    form*)

  (define module-scope (new-scope world 'module))
  (define module-scopes (scope-set-add empty-scope-set module-scope))

  (define body*
    (for/list ([f (in-list body)])
      (add-syntax-scope f module-scope)))

  (define mectx (make-ectx world (make-initial-env)
                           #:context 'module
                           #:phase-env (make-phase-frame)))

  (define syntax-rev '())
  (define require-resolutions-rev '())
  (define provide-requests-rev '())
  (define defined-table (hash))
  (define definitions-rev '())            ; macro-def, source order after reverse
  (define bindings-rev '())               ; local macro-binding
  (define import-bindings-rev '())        ; imported macro-binding
  (define form-counter 0)
  (define (next-form-index!)
    (begin0 form-counter (set! form-counter (add1 form-counter))))
  (define current-form-index (make-parameter 0))

  ;; Module-level definitions are collected before body expansion.  This is
  ;; the letrec environment: all names are visible everywhere in the module,
  ;; including macro uses before the macro definition.
  (define prepared-macros (make-hash))    ; id-key -> (id rhs hname binding state-box)
  (define prepared-macro-order '())       ; prepared macro records, source order
  (define prepared-phase (make-hash))    ; id-key -> macro-binding
  (define prepared-phase-items '())      ; (id rhs hname), source order
  (define handled-forms (make-hasheq))    ; original form -> skip | emit
  (define normalized-forms (make-hasheq)) ; original form -> normalized form
  (define prepare-counter 0)
  (define (next-prepare-index!)
    (begin0 prepare-counter (set! prepare-counter (add1 prepare-counter))))

  (define phase-mectx (struct-copy ectx mectx [phase phase-syntax]))

  (define (id-key phase space id)
    (list phase space (stx-e id) (scope-set-ids (stx-scopes id))))

  (define (same-name/phase? a b)
    (and (eq? (macro-binding-name a) (macro-binding-name b))
         (phase=? (macro-binding-phase a) (macro-binding-phase b))))

  (define (same-identity? a b)
    (and (same-name/phase? a b)
         (hname=? (macro-binding-hname a) (macro-binding-hname b))))

  (define (assign-definitions! reqs)
    (define-values (events table)
      (assign-macro-identities reqs path (scope-set-ids module-scopes) defined-table))
    (set! defined-table table)
    (set! definitions-rev
          (append (reverse (map macro-binding->macro-def events)) definitions-rev))
    (set! bindings-rev (append (reverse events) bindings-rev))
    events)

  (define (remove-definition-data! key-pred)
    (set! definitions-rev
          (filter (lambda (d) (not (key-pred (macro-def-key d))))
                  definitions-rev))
    (set! bindings-rev
          (filter (lambda (e) (not (key-pred (macro-binding-key e))))
                  bindings-rev))
    (set! import-bindings-rev
          (filter (lambda (e) (not (key-pred (macro-binding-key e))))
                  import-bindings-rev)))

  (define (remove-prepared-name-kind-phase! kind phase name scope-ids)
    (define-values (phase* space) (kind->phase/space kind))
    (define (matches? k)
      (and (eq? (list-ref k 0) phase*)
           (eq? (list-ref k 1) space)
           (eq? (list-ref k 2) name)
           (equal? (list-ref k 3) scope-ids)))
    (for ([k (in-list (hash-keys prepared-macros))] #:when (matches? k))
      (hash-remove! prepared-macros k))
    (for ([k (in-list (hash-keys prepared-phase))] #:when (matches? k))
      (hash-remove! prepared-phase k))
    (set! prepared-macro-order
          (filter (lambda (rec)
                    (not (matches? (id-key phase-runtime 'macro (car rec)))))
                  prepared-macro-order))
    (set! prepared-phase-items
          (filter (lambda (item)
                    (not (matches? (id-key phase-syntax 'value (car item)))))
                  prepared-phase-items)))

  (define (remove-name-kind-phase! kind phase name scope-ids)
    (remove-definition-data!
     (lambda (k)
       (and (eq? (list-ref k 0) kind)
            (phase=? (list-ref k 1) phase)
            (eq? (list-ref k 2) name)
            (equal? (list-ref k 4) scope-ids))))
    (remove-prepared-name-kind-phase! kind phase name scope-ids))

  (define (install-macro! local-name hname transformer replace?)
    (add-binding! world module-scopes 'macro local-name
                  (make-binding 'transformer (cons hname transformer) hname)
                  phase-runtime replace?)
    (set! phase-store (phase-store-set phase-store hname transformer)))

  ;; The handler parses the require form once and returns the macro projection,
  ;; imported bindings, effective local defs, and the updated phase store.
  (define (handle-require-form! req-form replace?)
    (unless require-handler
      (raise-syntax-error 'require "no require handler in this expansion" req-form))
    (define req-form* (normalize-protocol-form req-form))
    (hash-set! normalized-forms req-form req-form*)
    (define old-defs (reverse bindings-rev))
    (define-values (result store*)
      (require-handler req-form* replace? phase-store old-defs))
    (set! phase-store store*)
    (unless (macro-require-result? result)
      (raise-syntax-error 'require
                           "require handler must return a macro-require-result"
                           req-form))

    (define effective-defs (macro-require-result-effective-defs result))
    (define effective-keys
      (for/list ([e (in-list effective-defs)]) (macro-binding-key e)))
    (define removed
      (for/list ([e (in-list old-defs)]
                 #:unless (member (macro-binding-key e) effective-keys))
        e))
    (set! bindings-rev (reverse effective-defs))
    (when (pair? removed)
      (define removed-keys (map macro-binding-key removed))
      (set! definitions-rev
            (filter (lambda (d) (not (member (macro-def-key d) removed-keys)))
                    definitions-rev))
      (for ([e (in-list removed)])
        (remove-prepared-name-kind-phase! (macro-binding-kind e)
                                          (macro-binding-phase e)
                                          (macro-binding-name e)
                                          (macro-binding-scope-ids e))))

    (define new-imports
      (reverse
       (for/fold ([acc-rev '()]) ([be (in-list (macro-require-result-bindings result))])
         (if (for/or ([old (in-list acc-rev)]) (same-identity? old be))
             acc-rev
             (cons be acc-rev)))))
    (define old-imports (reverse import-bindings-rev))

    (define (old-import-for be)
      (findf (lambda (old) (same-name/phase? old be)) old-imports))

    ;; Re-requiring the same binding is idempotent.  A different identity with
    ;; the same name/phase is installed; add-binding! then either rejects it or,
    ;; under replace, supersedes the old scope binding.
    (define pending-imports
      (for/list ([be (in-list new-imports)]
                 #:unless (let ([old (old-import-for be)])
                            (and old (same-identity? old be))))
        be))

    ;; Install imported macro-language bindings.  Transformers go into the
    ;; macro space at runtime phase; phase values go into the value space at
    ;; the syntax phase and into this module's phase frame.
    (for ([be (in-list pending-imports)])
      (define hn (macro-binding-hname be))
      (define name (macro-binding-name be))
      (case (macro-binding-kind be)
        [(transformer)
         (define transformer (phase-store-ref store* hn))
         (unless transformer
           (raise-syntax-error 'require
                               (format "macro ~a from ~a has no implementation"
                                       name (macro-binding-source-path be))
                               req-form))
         (install-macro! name hn transformer replace?)]
        [(phase-value)
         (unless (phase-store-has? store* hn)
           (raise-syntax-error 'require
                               (format "phase value ~a from ~a has no implementation"
                                       name (macro-binding-source-path be))
                               req-form))
         (add-binding! world module-scopes 'value name
                       (make-binding 'variable (hname-id hn) hn)
                       phase-syntax replace?)
         (eval-frame-define-box! (ectx-phase-env mectx)
                                 (hname-id hn)
                                 (phase-store-ref store* hn))]
        [else (error 'module-expand "unknown macro binding kind: ~a"
                     (macro-binding-kind be))]))

    ;; Keep the printable import list in sync with the scope table.  A replacing
    ;; require drops the old binding for a name it actually replaces; identical
    ;; re-imports keep the existing record.
    (define superseded
      (if replace?
          (for/list ([old (in-list old-imports)]
                     #:when (for/or ([new (in-list new-imports)])
                              (and (same-name/phase? old new)
                                   (not (hname=? (macro-binding-hname old)
                                                 (macro-binding-hname new))))))
            old)
          '()))
    (set! import-bindings-rev
          (reverse (append pending-imports
                           (filter (lambda (old)
                                     (not (memq old superseded)))
                                   old-imports))))

    (define requests (macro-require-result-requests result))
    (define request-imports (macro-require-result-request-imports result))
    (set! require-resolutions-rev
          (append (reverse (map cons requests request-imports))
                  require-resolutions-rev))
    req-form*)

  (define (record-export-request! form replace?)
    (define form* (normalize-protocol-form form))
    (hash-set! normalized-forms form form*)
    (when provide-handler (provide-handler form*))
    (set! provide-requests-rev
          (cons (parse-macro-provide-form form* phase-runtime (syntax-origin form*)
                                          replace? (current-form-index))
                provide-requests-rev))
    form*)

  (define (define-parts h who)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error who (format "expected (~a (id ...) rhs)" who) h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error who "expected a list of identifiers" h))
    (values ids (caddr e)))

  (define (expand-define-values-form h)
    (define e (syntax-list-elements h))
    (define-values (ids rhs) (define-parts h '#%define-values))
    ;; Value definitions belong to the language core.  The macro frontend only
    ;; expands macros in the RHS and preserves the form; it does not allocate a
    ;; value binding or insert a value definition.
    (define rhs* (expand-generic rhs mectx))
    (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                      (list (make-syntax-list ids
                                              (stx-srcloc (cadr e))
                                              (stx-scopes (cadr e)))
                            rhs*)))

  (define (expand-define-values! h _replace?)
    (set! syntax-rev (cons (expand-define-values-form h) syntax-rev)))

  (define (expand-define-syntaxes! h replace?)
    (define-values (ids rhs) (define-parts h '#%define-syntaxes))
    (define prepared
      (for/list ([id (in-list ids)])
        (hash-ref prepared-macros (id-key phase-runtime 'macro id) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error '#%define-syntaxes
                           "mixed prepared/dynamic macro definition" h)]
      [else
       (define rhs* (expand-phase rhs phase-mectx))
       (define proc (evaluate-phase rhs* phase-mectx))
       (when replace?
         (for ([id (in-list ids)])
           (remove-name-kind-phase! 'transformer phase-runtime (stx-e id)
                                    (scope-set-ids (stx-scopes id)))))
       (define events
         (assign-definitions!
          (for/list ([id (in-list ids)])
            (macro-def-req 'transformer phase-runtime id (current-form-index) (syntax-origin h)))))
       (for ([id (in-list ids)] [be (in-list events)])
         (define hn (macro-binding-hname be))
         (define name (stx-e id))
         (add-binding! world (stx-scopes id) 'macro name
                       (make-binding 'transformer (cons hn proc) hn)
                       phase-runtime replace?)
         (set! phase-store (phase-store-set phase-store hn proc)))]))

  (define (expand-begin-for-syntax! h)
    (define phase-ctx (struct-copy ectx mectx [phase phase-syntax]))
    ;; Source begin-for-syntax forms were collected by the environment pass and
    ;; evaluated as one module-wide phase body.  Dynamic forms still use this
    ;; local path.
    (define items (phase-definition-items h phase-ctx))
    (define prepared
      (for/list ([item (in-list items)])
        (hash-ref prepared-phase (id-key phase-syntax 'value (car item)) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error 'begin-for-syntax
                           "mixed prepared/dynamic phase definition" h)]
      [else
       (define events
         (assign-definitions!
          (for/list ([item (in-list items)])
            (macro-def-req 'phase-value phase-syntax (car item) (current-form-index) (syntax-origin h)))))
       (for ([item (in-list items)] [be (in-list events)])
         (define id (car item))
         (add-binding! world (stx-scopes id) 'value (stx-e id)
                       (make-binding 'variable (hname-id (macro-binding-hname be))
                                     (macro-binding-hname be))
                       phase-syntax))
       (for ([item (in-list items)] [be (in-list events)])
         (define hn (macro-binding-hname be))
         (define rhs* (expand-phase (cadr item) phase-mectx))
         (define v (evaluate-phase rhs* phase-mectx))
         (eval-frame-define! (ectx-phase-env phase-mectx)
                             (hname-id hn) v)
         (set! phase-store
               (phase-store-set
                phase-store hn
                (eval-frame-lookup-box (ectx-phase-env phase-mectx)
                                       (hname-id hn)))))]))

  (define (make-replace-form outer inner)
    (make-form-syntax 'replace (stx-srcloc outer) (stx-scopes outer)
                      (list inner) (stx-props outer)))

  (define (wrap-language-replace h)
    (make-replace-form h (expand-generic h mectx)))

  ;; Classify a form's head.  #f means the form has no identifier head
  ;; (improper/atom), which is an expression as far as the walker is concerned.
  (define (classify-form h context)
    (define e (syntax-list-elements h))
    (and e
         (pair? e)
         (identifier? (car e))
         (classify-head (car e) mectx context)))

  (define (emit-expression! h replace?)
    (if replace?
        (set! syntax-rev (cons (wrap-language-replace h) syntax-rev))
        (set! syntax-rev (cons (expand-generic h mectx) syntax-rev))))

  ;; Run a walk step while collecting only the forms it emits, in source order.
  (define (collect-emissions thunk)
    (define saved syntax-rev)
    (set! syntax-rev '())
    (with-handlers ([exn? (lambda (e)
                            (set! syntax-rev saved)
                            (raise e))])
      (thunk)
      (define emitted (reverse syntax-rev))
      (set! syntax-rev saved)
      emitted))

  (define (handle-replace! h)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 2))
      (raise-syntax-error 'replace "expected (replace form)" h))
    (define inner (expand-head (cadr e) mectx))
    (define hr (classify-form inner 'module-top))
    (case (and hr (head-ref-kind hr))
      [(protocol)
       (case (head-ref-symbol hr)
         [(require)
          (define inner* (handle-require-form! inner #t))
          (set! syntax-rev
                (cons (make-replace-form h inner*) syntax-rev))]
         [(provide)
          (define inner* (record-export-request! inner #t))
          (set! syntax-rev
                (cons (make-replace-form h inner*) syntax-rev))]
         [(layout-bind bind-rt-entry)
          (set! syntax-rev (cons h syntax-rev))]
         [else
          (raise-syntax-error 'replace
                              "cannot replace this protocol form"
                              inner)])]
      [(core)
       (case (head-ref-tag hr)
         [(#%define-values)
          ;; Value definition: expand macros in the RHS, then keep the replace
          ;; wrapper so the language core applies replace semantics.
          (define inner* (expand-define-values-form inner))
          (set! syntax-rev (cons (make-replace-form h inner*) syntax-rev))]
         [(#%define-syntaxes) (expand-define-syntaxes! inner #t)]
         [(begin)
          ;; Rebuild the begin from language-facing children only; pure macro
          ;; definitions were prepared in the environment pass and must not
          ;; leak into the language core.
          (define ie (syntax-list-elements inner))
          ;; The outer replace wrapper covers every child, so emit the children
          ;; without individual replace wrappers.
          (define emitted
            (collect-emissions
             (lambda ()
               (for ([f (in-list (cdr ie))]) (walk! f #f)))))
          (unless (null? emitted)
            (define inner*
              (make-form-syntax 'begin (stx-srcloc inner) (stx-scopes inner)
                                emitted))
            (set! syntax-rev
                  (cons (make-form-syntax 'replace (stx-srcloc h)
                                          (stx-scopes h) (list inner*))
                        syntax-rev)))]
         [else
          (set! syntax-rev (cons (wrap-language-replace inner) syntax-rev))])]
      [else
       (set! syntax-rev (cons (wrap-language-replace inner) syntax-rev))]))

  ;; -------------------------------------------------------------------------
  ;; module environment pass (letrec bindings)

  (define (mark-handled! f [mode #t]) (hash-set! handled-forms f mode))

  (define (env-prepare-syntaxes! h replace?)
    (define-values (ids rhs) (define-parts h '#%define-syntaxes))
    (when replace?
      (for ([id (in-list ids)])
        (remove-name-kind-phase! 'transformer phase-runtime (stx-e id)
                                 (scope-set-ids (stx-scopes id)))))
    (define events
      (assign-definitions!
       (for/list ([id (in-list ids)])
         (macro-def-req 'transformer phase-runtime id (next-prepare-index!) (syntax-origin h)))))
    (for ([id (in-list ids)] [be (in-list events)])
      (define hn (macro-binding-hname be))
      (define rec (list id rhs hn be (box #f)))
      (hash-set! prepared-macros (id-key phase-runtime 'macro id) rec)
      (set! prepared-macro-order (append prepared-macro-order (list rec)))
      (define placeholder
        (lambda (stx)
          ((force-prepared-macro! rec) stx)))
      (add-binding! world (stx-scopes id) 'macro (stx-e id)
                    (make-binding 'transformer (cons hn placeholder) hn)
                    phase-runtime replace?)))

  (define (env-prepare-phase! h replace?)
    (define items (phase-definition-items h phase-mectx))
    (when replace?
      (for ([item (in-list items)])
        (define id (car item))
        (remove-name-kind-phase! 'phase-value phase-syntax (stx-e id)
                                 (scope-set-ids (stx-scopes id)))))
    (define events
      (assign-definitions!
       (for/list ([item (in-list items)])
         (macro-def-req 'phase-value phase-syntax (car item) (next-prepare-index!) (syntax-origin h)))))
    (for ([item (in-list items)] [be (in-list events)])
      (define id (car item))
      (define hn (macro-binding-hname be))
      (hash-set! prepared-phase (id-key phase-syntax 'value id) be)
      (set! prepared-phase-items
            (append prepared-phase-items (list (list id (cadr item) hn))))
      (add-binding! world (stx-scopes id) 'value (stx-e id)
                    (make-binding 'variable (hname-id hn) hn)
                    phase-syntax replace?)))

  (define (force-prepared-phase!)
    (for ([item (in-list prepared-phase-items)])
      (define rhs (cadr item))
      (define hn (caddr item))
      (define rhs* (expand-phase rhs phase-mectx))
      (define v (evaluate-phase rhs* phase-mectx))
      (eval-frame-define! (ectx-phase-env phase-mectx)
                          (hname-id hn) v)
      (set! phase-store
            (phase-store-set
             phase-store hn
             (eval-frame-lookup-box (ectx-phase-env phase-mectx)
                                    (hname-id hn))))))

  (define (force-prepared-macro! rec)
    (define id (car rec))
    (define rhs (cadr rec))
    (define hn (caddr rec))
    (define state (list-ref rec 4))
    (define st (unbox state))
    (cond
      [(procedure? st) st]
      [(eq? st 'evaluating)
       (raise-syntax-error 'macro
                           "macro transformer used before its initialization"
                           id)]
      [else
       (set-box! state 'evaluating)
       (define rhs* (expand-phase rhs phase-mectx))
       (define proc (evaluate-phase rhs* phase-mectx))
       (set-box! state proc)
       (add-binding! world (stx-scopes id) 'macro (stx-e id)
                     (make-binding 'transformer (cons hn proc) hn)
                     phase-runtime #t)
       (set! phase-store (phase-store-set phase-store hn proc))
       proc]))

  (define (force-prepared-macros!)
    (for ([rec (in-list prepared-macro-order)])
      (force-prepared-macro! rec)))

  ;; True only when `f` currently resolves to the named core form.  This keeps
  ;; a module-level macro that shadows `begin` / `begin-for-syntax` /
  ;; `#%define-syntaxes` from being treated as the core form by the env pass.
  (define (core-head? f tag)
    (define hr (classify-form f 'module-top))
    (and hr
         (eq? (head-ref-kind hr) 'core)
         (eq? (head-ref-tag hr) tag)))

  (define (env-handle-form! f replace?)
    (define head (syntax-head-symbol f))
    (case head
      [(begin)
       (if (core-head? f 'begin)
           (let ([e (syntax-list-elements f)])
             (for ([x (in-list (cdr e))]) (env-handle-form! x replace?)))
           (void))]
      [(replace)
       (define e (syntax-list-elements f))
       (unless (and e (= (length e) 2))
         (raise-syntax-error 'replace "expected (replace form)" f))
       (define inner0 (cadr e))
       ;; Expand a leading module-level macro (notably `define` ->
       ;; `#%define-values`) before classifying the wrapped form.
       (define inner (expand-head inner0 mectx))
       (env-handle-form! inner #t)
       (define inner-mode (hash-ref handled-forms inner #f))
       (define inner-head (syntax-head-symbol inner))
       (define inner*
         (hash-ref normalized-forms inner inner))
       (when (or (not (eq? inner* inner))
                 (not (eq? inner inner0)))
         (hash-set! normalized-forms f
                    (make-form-syntax 'replace (stx-srcloc f) (stx-scopes f)
                                      (list inner*) (stx-props f))))
       ;; Pure macro definitions are dropped; protocol forms were handled in
       ;; the env pass and are emitted as-is.  Begins, value definitions, and
       ;; expressions stay unhandled so the body pass expands their contents
       ;; and preserves the replace wrapper.
       (cond
         [(eq? inner-mode 'skip) (mark-handled! f 'skip)]
         [(eq? inner-mode 'emit) (mark-handled! f 'emit)]
         [else (void)])]
      [(define-syntax)
       (define h (expand-head f mectx))
       (env-prepare-syntaxes! h replace?)
       (mark-handled! f 'skip)]
      [(#%define-syntaxes)
       (if (core-head? f '#%define-syntaxes)
           (begin
             (env-prepare-syntaxes! f replace?)
             (mark-handled! f 'skip))
           (void))]
      [(begin-for-syntax)
       (if (core-head? f 'begin-for-syntax)
           (begin
             (env-prepare-phase! f replace?)
             (mark-handled! f 'skip))
           (void))]
      [(require)
       (handle-require-form! f replace?)
       (mark-handled! f 'emit)]
      [(provide)
       (record-export-request! f replace?)
       (mark-handled! f 'emit)]
      [(layout-bind) (mark-handled! f 'emit)]
      [(bind-rt-entry) (mark-handled! f 'emit)]
      [else (void)]))

  (define (walk! f [replace? #f])
    (parameterize ([current-form-index (next-form-index!)])
      (walk!* f replace?)))

  (define (walk!* f replace?)
    (define mode (hash-ref handled-forms f #f))
    (cond
      [(eq? mode 'emit)
       ;; Protocol forms are preserved for the language core; their macro
       ;; lifetime is already handled by the environment pass.
       (set! syntax-rev
             (cons (hash-ref normalized-forms f f) syntax-rev))]
      [mode (void)]
      [else (walk!*unhandled f replace?)]))

  (define (walk!*unhandled f replace?)
    (define h (expand-head f mectx))
    (define hr (classify-form h 'module-top))
    (case (and hr (head-ref-kind hr))
      [(protocol)
       (case (head-ref-symbol hr)
         [(require)
          (set! syntax-rev
                (cons (handle-require-form! h replace?) syntax-rev))]
         [(provide)
          (set! syntax-rev
                (cons (record-export-request! h replace?) syntax-rev))]
         [(layout-bind bind-rt-entry)
          (set! syntax-rev (cons h syntax-rev))]
         [(replace) (handle-replace! h)]
         [else (raise-syntax-error 'module "unknown protocol form" h)])]
      [(core)
       (case (head-ref-tag hr)
         [(begin)
          (define e (syntax-list-elements h))
          (for ([x (in-list (cdr e))]) (walk! x replace?))]
         [(#%define-values) (expand-define-values! h replace?)]
         [(#%define-syntaxes) (expand-define-syntaxes! h replace?)]
         [(begin-for-syntax) (expand-begin-for-syntax! h)]
         [else (emit-expression! h replace?)])]
      [else (emit-expression! h replace?)]))

  ;; Environment pass: collect module-level definitions/imports first so all
  ;; names are letrec-visible regardless of source position, then evaluate
  ;; phase values and macro transformers.
  (for ([f (in-list body*)]) (env-handle-form! f #f))
  (force-prepared-phase!)
  (force-prepared-macros!)
  (set! form-counter prepare-counter)

  (for ([f (in-list body*)]) (walk! f))

  (values
   (build-macro-module path lang module-scopes
                       (reverse syntax-rev)
                       (reverse definitions-rev)
                       (reverse bindings-rev)
                       (reverse import-bindings-rev)
                       (reverse provide-requests-rev)
                       (reverse require-resolutions-rev)
                       module-stx)
   phase-store))

