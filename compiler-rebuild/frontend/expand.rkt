#lang racket/base

;; Generic macro expander and module walker.
;;
;; Phase 0 is language-neutral: it expands macros wherever they appear and
;; understands only the module protocol plus macro-definition forms.  Language
;; forms remain opaque syntax.

(provide (struct-out syntax-exn)
         make-ectx
         expand
         expand-head
         apply-transformer
         local-expand
         expand-module
         expand-phase1
         expand-generic
         resolve-binding
         resolve-head-binding
         current-expansion-context
         current-introduction-scopes
         flip-syntax-scope
         add-syntax-scope
         make-form-syntax
         make-syntax-list
         syntax-list-elements
         raise-syntax-error
         ;; re-export the syntax/scope surface used by consumers
         stx? stx-e stx-scopes stx-srcloc stx-props
         identifier? stx->datum stx->list
         stx-property stx-property-set stx-track-origin
         scope? new-scope new-interned-scope add-binding! resolve
         binding? binding-kind binding-payload binding-hname
         scope-set-add scope-set-remove scope-set-flip scope-set-member?
         empty-scope-set scope-set?)

(require racket/list
         racket/match
         "../common/api.rkt"
         "macro-binding.rkt"
         "macro-interface.rkt"
         "macro-model.rkt"
         "macro-projection.rkt"
         "context.rkt"
         "error.rkt"
         "initial-env.rkt"
         "head.rkt"
         "phase1-env.rkt"
         "phase1-eval.rkt"
         "phase1-prims.rkt"
         "phase1-store.rkt"
         "syntax-pattern.rkt")

;; ---------------------------------------------------------------------------
;; basic helpers

(define (next-local-key) (make-key 'local))

(define (initial-lookup* ctx)
  (initial-lookup (ectx-env ctx)))

(define (resolve-binding id ctx [space 'value])
  (resolve id (ectx-phase ctx) space (initial-lookup* ctx)))

(define (resolve-head-binding id ctx)
  (define mb (resolve-binding id ctx 'macro))
  (cond
    [(eq? mb 'ambiguous) 'ambiguous]
    [(transformer-binding? mb) mb]
    [else (resolve-binding id ctx 'value)]))

(define (transformer-procedure t)
  (if (and (pair? t) (procedure? (cdr t))) (cdr t) t))

;; ---------------------------------------------------------------------------
;; expansion entry

(define (expand s ctx)
  (if (= (ectx-phase ctx) 1)
      (expand-phase1 s ctx)
      (expand-generic s ctx)))

(define (expand-generic s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(symbol? e)
     ;; Macro application is an operator-position operation.  A macro name in
     ;; a binding or argument position is just an identifier; the language
     ;; consumer decides whether it is a valid reference.
     s]
    [(pair? e)
     (define head (car e))
     (cond
       [(and (identifier? head)
             (transformer-binding? (resolve-head-binding head ctx)))
        (expand-generic
         (apply-transformer
          (binding-payload (resolve-head-binding head ctx)) s ctx)
         ctx (sub1 fuel))]
       [(and (identifier? head)
             (core-form-binding? (resolve-head-binding head ctx)))
        (expand-generic-core
         (binding-payload (resolve-head-binding head ctx)) s ctx)]
       [else (expand-generic-list s ctx)])]
    [(vector? e)
     (stx (for/vector ([x (in-vector e)]) (expand-generic x ctx))
          (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [else s]))

(define (expand-generic-list s ctx)
  (cond
    [(syntax-end? s) s]
    [else
     (define e (stx-e s))
     (cond
       [(pair? e)
        (stx (cons (expand-generic (car e) ctx)
                   (expand-generic-tail (cdr e) ctx))
             (stx-scopes s) (stx-srcloc s) (stx-props s))]
       [else (expand-generic s ctx)])]))

(define (expand-generic-tail s ctx)
  (cond
    [(syntax-end? s) s]
    [else
     (define e (stx-e s))
     (cond
       [(pair? e)
        (stx (cons (expand-generic (car e) ctx)
                   (expand-generic-tail (cdr e) ctx))
             (stx-scopes s) (stx-srcloc s) (stx-props s))]
       [else (expand-generic s ctx)])]))

(define (expand-generic-core tag s ctx)
  (case tag
    [(quote quote-syntax #%datum) s]
    [(begin)
     (define els (syntax-list-elements s))
     (unless els (raise-syntax-error 'begin "malformed begin" s))
     (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                       (for/list ([x (in-list (cdr els))])
                         (expand-generic x ctx)))]
    [(#%define-values)
     (raise-syntax-error '#%define-values
                         "definition is only valid at module/top level" s)]
    [(#%define-syntaxes)
     (raise-syntax-error '#%define-syntaxes
                         "local macros are not supported; define the macro at module top level"
                         s)]
    [(begin-for-syntax)
     (raise-syntax-error 'begin-for-syntax
                         "begin-for-syntax is only valid at module/top level" s)]
    [(module)
     (raise-syntax-error 'module "nested modules are not supported" s)]
    [(require provide replace layout-bind bind-rt-entry)
     (raise-syntax-error 'module
                         (format "~a is only valid at module top level" tag)
                         s)]
    [else
     (raise-syntax-error 'expand (format "unknown generic core form: ~a" tag) s)]))

;; Expand only macro heads.  Language forms are left alone.
(define (expand-head s ctx)
  (let loop ([s s] [fuel 10000])
    (when (zero? fuel)
      (raise-syntax-error 'expand "macro expansion does not terminate" s))
    (define e (stx-e s))
    (if (and (pair? e) (identifier? (car e)))
        (let ([b (resolve-head-binding (car e) ctx)])
          (if (transformer-binding? b)
              (loop (apply-transformer (binding-payload b) s ctx) (sub1 fuel))
              s))
        s)))

;; ---------------------------------------------------------------------------
;; macro application

(define (apply-transformer t s ctx)
  (define proc (transformer-procedure t))
  (unless (procedure? proc)
    (raise-syntax-error 'expand "macro transformer is not a procedure" s))
  (define intro (new-scope 'macro))
  (define in (flip-syntax-scope s intro))
  (define out
    (parameterize ([current-expansion-context ctx]
                   [current-introduction-scopes
                    (cons intro (ectx-intro ctx))])
      (proc in)))
  (unless (stx? out)
    (raise-syntax-error 'expand "macro transformer returned a non-syntax value" s))
  (define out* (flip-syntax-scope out intro))
  (stx-track-origin out* s))

(define (local-expand s ctx)
  (let loop ([s s] [fuel 10000])
    (when (zero? fuel)
      (raise-syntax-error 'local-expand "macro expansion does not terminate" s))
    (define e (stx-e s))
    (define b
      (and (pair? e) (identifier? (car e))
           (resolve-head-binding (car e) ctx)))
    (if (transformer-binding? b)
        (loop (apply-transformer (binding-payload b) s ctx) (sub1 fuel))
        s)))

;; ---------------------------------------------------------------------------
;; module expansion

;; require-handler : (require-form, replace?, phase1-store, defs
;;                   -> (values macro-require-result phase1-store))
;;
;; `phase1-store` holds the opaque transformer values.  It is threaded through
;; expansion: a definition adds to it, an import reads from it, and the final
;; store is returned to the caller.  No mutable side table escapes.
(define (expand-module module-stx
                       [require-handler #f]
                       #:phase1-store [phase1-store empty-phase1-store])
  (define els (syntax-list-elements module-stx))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" module-stx))
  (match-define (list _ path-stx lang-stx body ...) els)
  (unless (symbol? (stx-e path-stx))
    (raise-syntax-error 'module "module path must be a symbol" path-stx))
  (unless (symbol? (stx-e lang-stx))
    (raise-syntax-error 'module "module language must be a symbol" lang-stx))
  (define path (stx-e path-stx))
  (define lang (stx-e lang-stx))

  (define module-scope (new-scope 'module))
  (define module-scopes (scope-set-add empty-scope-set module-scope))

  (define body*
    (for/list ([f (in-list body)])
      (add-syntax-scope f module-scope)))

  (define mectx (make-ectx (make-initial-env)
                           #:context 'module
                           #:phase1-env (make-phase1-frame)))

  (define syntax-rev '())
  (define require-requests-rev '())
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
  (define prepared-phase1 (make-hash))    ; id-key -> macro-binding
  (define prepared-phase1-items '())      ; (id rhs hname), source order
  (define handled-forms (make-hasheq))    ; original form -> skip | emit
  (define prepare-counter 0)
  (define (next-prepare-index!)
    (begin0 prepare-counter (set! prepare-counter (add1 prepare-counter))))

  (define phase1-mectx (struct-copy ectx mectx [phase 1]))

  (define (id-key phase space id)
    (list phase space (stx-e id) (scope-set-ids (stx-scopes id))))

  (define (macro-binding->def b)
    (macro-def (macro-binding-kind b)
               (macro-binding-phase b)
               (macro-binding-hname b)
               (macro-binding-name b)
               (macro-binding-scope-ids b)
               (macro-binding-form-index b)
               (macro-binding-origin b)))

  (define (assign-definitions! reqs)
    (define-values (events table)
      (assign-macro-identities reqs path (scope-set-ids module-scopes) defined-table))
    (set! defined-table table)
    (set! definitions-rev
          (append (reverse (map macro-binding->def events)) definitions-rev))
    (set! bindings-rev (append (reverse events) bindings-rev))
    events)

  (define (entry-key kind phase name form-index scopes)
    (list kind phase name form-index scopes))

  (define (macro-def-req-key r)
    (define id (macro-def-req-name-id r))
    (entry-key (macro-def-req-kind r) (macro-def-req-phase r) (stx-e id)
               (macro-def-req-form-index r) (scope-set-ids (stx-scopes id))))

  (define (macro-def-key d)
    (entry-key (macro-def-kind d) (macro-def-phase d) (macro-def-name d)
               (macro-def-form-index d) (macro-def-scope-ids d)))

  (define (macro-binding-key e)
    (entry-key (macro-binding-kind e) (macro-binding-phase e)
               (macro-binding-name e) (macro-binding-form-index e)
               (macro-binding-scope-ids e)))

  (define (kind->phase/space kind)
    (case kind
      [(transformer) (values 0 'macro)]
      [(phase1-value) (values 1 'value)]
      [else (error 'expand "unknown macro kind: ~a" kind)]))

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

  (define (remove-prepared-name-kind-phase! kind phase name)
    (define-values (phase* space) (kind->phase/space kind))
    (define (matches? k)
      (and (= (list-ref k 0) phase*)
           (eq? (list-ref k 1) space)
           (eq? (list-ref k 2) name)))
    (for ([k (in-list (hash-keys prepared-macros))] #:when (matches? k))
      (hash-remove! prepared-macros k))
    (for ([k (in-list (hash-keys prepared-phase1))] #:when (matches? k))
      (hash-remove! prepared-phase1 k))
    (set! prepared-macro-order
          (filter (lambda (rec)
                    (not (matches? (id-key 0 'macro (car rec)))))
                  prepared-macro-order))
    (set! prepared-phase1-items
          (filter (lambda (item)
                    (not (matches? (id-key 1 'value (car item)))))
                  prepared-phase1-items)))

  (define (remove-name-kind-phase! kind phase name)
    (remove-definition-data!
     (lambda (k)
       (and (eq? (list-ref k 0) kind)
            (= (list-ref k 1) phase)
            (eq? (list-ref k 2) name))))
    (remove-prepared-name-kind-phase! kind phase name))

  (define (form-origin h)
    (if (stx-property h 'origin) 'macro 'source))

  (define (install-macro! local-name hname transformer replace?)
    (add-binding! module-scopes 'macro local-name
                  (make-binding 'transformer (cons hname transformer) hname)
                  0 replace?)
    (set! phase1-store (phase1-store-set phase1-store hname transformer)))

  ;; The handler parses the require form once and returns the macro projection,
  ;; imported bindings, effective local defs, and the updated phase-1 store.
  (define (handle-require-form! req-form replace?)
    (unless require-handler
      (raise-syntax-error 'require "no require handler in this expansion" req-form))
    (define old-defs (reverse bindings-rev))
    (define-values (result store*)
      (require-handler req-form replace? phase1-store old-defs))
    (set! phase1-store store*)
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
      (set! definitions-rev
            (filter (lambda (d)
                      (not (member (entry-key (macro-def-kind d)
                                              (macro-def-phase d)
                                              (macro-def-name d)
                                              (macro-def-form-index d)
                                              (macro-def-scope-ids d))
                                    (for/list ([e (in-list removed)])
                                      (macro-binding-key e)))))
                    definitions-rev))
      (for ([e (in-list removed)])
        (remove-prepared-name-kind-phase! (macro-binding-kind e)
                                          (macro-binding-phase e)
                                          (macro-binding-name e))))

    ;; Install imported transformer bindings.  Phase-1 values and their store
    ;; are a later slice; the macro binding data already records them.
    (for ([be (in-list (macro-require-result-bindings result))]
          #:when (eq? (macro-binding-kind be) 'transformer))
      (define hn (macro-binding-hname be))
      (define transformer (phase1-store-ref store* hn))
      (unless transformer
        (raise-syntax-error 'require
                            (format "macro ~a from ~a has no implementation"
                                    (macro-binding-name be)
                                    (macro-binding-source-path be))
                            req-form))
      (install-macro! (macro-binding-name be) hn transformer replace?))

    (set! require-requests-rev
          (append (reverse (macro-require-result-requests result)) require-requests-rev))
    (set! import-bindings-rev
          (append (reverse (macro-require-result-bindings result)) import-bindings-rev)))

  (define (syntax-origin f)
    (if (stx-property f 'origin) 'macro 'source))

  (define (record-export-request! form replace?)
    (set! provide-requests-rev
          (cons (parse-macro-provide-form form 0 (syntax-origin form)
                                          replace? (current-form-index))
                provide-requests-rev)))

  (define (expand-define-values! h replace?)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error '#%define-values
                          "expected (#%define-values (id ...) rhs)" h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error '#%define-values "expected a list of identifiers" h))
    ;; Value definitions belong to the language core.  The macro frontend only
    ;; expands macros in the RHS and preserves the form; it does not allocate a
    ;; value binding or insert a value definition.
    (define rhs* (expand-generic (caddr e) mectx))
    (set! syntax-rev
          (cons (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                                  (list (make-syntax-list ids
                                                          (stx-srcloc (cadr e))
                                                          (stx-scopes (cadr e)))
                                        rhs*))
                syntax-rev)))

  (define (expand-define-syntaxes! h replace?)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error '#%define-syntaxes
                          "expected (#%define-syntaxes (id ...) rhs)" h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error '#%define-syntaxes "expected a list of identifiers" h))
    (define prepared
      (for/list ([id (in-list ids)])
        (hash-ref prepared-macros (id-key 0 'macro id) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error '#%define-syntaxes
                           "mixed prepared/dynamic macro definition" h)]
      [else
       (define rhs (caddr e))
       (define rhs* (expand-phase1 rhs phase1-mectx))
       (define proc (evaluate-phase1 rhs* phase1-mectx))
       (when replace?
         (for ([id (in-list ids)])
           (remove-name-kind-phase! 'transformer 0 (stx-e id))))
       (define events
         (assign-definitions!
          (for/list ([id (in-list ids)])
            (macro-def-req 'transformer 0 id (current-form-index) (form-origin h)))))
       (for ([id (in-list ids)] [be (in-list events)])
         (define hn (macro-binding-hname be))
         (define name (stx-e id))
         (add-binding! (stx-scopes id) 'macro name
                       (make-binding 'transformer (cons hn proc) hn)
                       0 replace?)
         (set! phase1-store (phase1-store-set phase1-store hn proc)))]))

  (define (expand-begin-for-syntax! h)
    (define els (syntax-list-elements h))
    (unless els (raise-syntax-error 'begin-for-syntax "malformed" h))
    (define phase1-ctx (struct-copy ectx mectx [phase 1]))
    (define defs
      (for/list ([form (in-list (cdr els))])
        (define hd (expand-head form phase1-ctx))
        (define fe (syntax-list-elements hd))
        (unless (and fe (eq? (stx-e (car fe)) '#%define-values))
          (raise-syntax-error 'begin-for-syntax
                              "body must contain only definitions" form))
        hd))
    ;; Source begin-for-syntax forms were collected by the environment pass and
    ;; evaluated as one module-wide phase body.  Dynamic forms still use this
    ;; local path.
    (define items
      (for/list ([def (in-list defs)])
        (define fe (syntax-list-elements def))
        (define ids (syntax-list-elements (cadr fe)))
        (unless (and ids (= (length ids) 1) (identifier? (car ids)))
          (raise-syntax-error 'begin-for-syntax
                              "only single definitions are supported" def))
        (list (car ids) (caddr fe))))
    (define prepared
      (for/list ([item (in-list items)])
        (hash-ref prepared-phase1 (id-key 1 'value (car item)) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error 'begin-for-syntax
                           "mixed prepared/dynamic phase-1 definition" h)]
      [else
       (define events
         (assign-definitions!
          (for/list ([item (in-list items)])
            (macro-def-req 'phase1-value 1 (car item) (current-form-index) (form-origin h)))))
       (for ([item (in-list items)] [be (in-list events)])
         (define id (car item))
         (add-binding! (stx-scopes id) 'value (stx-e id)
                       (make-binding 'variable (hname-id (macro-binding-hname be))
                                     (macro-binding-hname be))
                       1))
       (for ([item (in-list items)] [be (in-list events)])
         (define rhs* (expand-phase1 (cadr item) phase1-mectx))
         (define v (evaluate-phase1 rhs* phase1-mectx))
         (eval-frame-define! (ectx-phase1-env phase1-mectx)
                             (hname-id (macro-binding-hname be)) v))]))

  (define (wrap-language-replace h)
    (make-form-syntax 'replace (stx-srcloc h) (stx-scopes h)
                      (list (expand-generic h mectx))))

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
          (handle-require-form! inner #t)
          (set! syntax-rev (cons h syntax-rev))]
         [(provide)
          (record-export-request! inner #t)
          (set! syntax-rev (cons h syntax-rev))]
         [(layout-bind bind-rt-entry)
          (set! syntax-rev (cons h syntax-rev))]
         [else
          (raise-syntax-error 'replace
                              "cannot replace this protocol form"
                              inner)])]
      [(core)
       (case (head-ref-tag hr)
         [(#%define-values)
          ;; value definition: keep the replace wrapper for the language core
          (set! syntax-rev (cons h syntax-rev))]
         [(#%define-syntaxes) (expand-define-syntaxes! inner #t)]
         [(begin)
          (define ie (syntax-list-elements inner))
          (for ([f (in-list (cdr ie))]) (walk! f #t))]
         [else
          (set! syntax-rev (cons (wrap-language-replace inner) syntax-rev))])]
      [else
       (set! syntax-rev (cons (wrap-language-replace inner) syntax-rev))]))

  ;; -------------------------------------------------------------------------
  ;; module environment pass (letrec bindings)

  (define (raw-head-name f)
    (define e (syntax-list-elements f))
    (and e (pair? e) (identifier? (car e)) (stx-e (car e))))

  (define (mark-handled! f [mode #t]) (hash-set! handled-forms f mode))

  (define (env-prepare-syntaxes! h replace?)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error '#%define-syntaxes
                          "expected (#%define-syntaxes (id ...) rhs)" h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error '#%define-syntaxes "expected a list of identifiers" h))
    (define rhs (caddr e))
    (when replace?
      (for ([id (in-list ids)])
        (remove-name-kind-phase! 'transformer 0 (stx-e id))))
    (define events
      (assign-definitions!
       (for/list ([id (in-list ids)])
         (macro-def-req 'transformer 0 id (next-prepare-index!) (form-origin h)))))
    (for ([id (in-list ids)] [be (in-list events)])
      (define hn (macro-binding-hname be))
      (define rec (list id rhs hn be (box #f)))
      (hash-set! prepared-macros (id-key 0 'macro id) rec)
      (set! prepared-macro-order (append prepared-macro-order (list rec)))
      (define placeholder
        (lambda (stx)
          ((force-prepared-macro! rec) stx)))
      (add-binding! (stx-scopes id) 'macro (stx-e id)
                    (make-binding 'transformer (cons hn placeholder) hn)
                    0 replace?)))

  (define (env-prepare-phase1! h)
    (define els (syntax-list-elements h))
    (unless els (raise-syntax-error 'begin-for-syntax "malformed" h))
    (define defs
      (for/list ([form (in-list (cdr els))])
        (define hd (expand-head form phase1-mectx))
        (define fe (syntax-list-elements hd))
        (unless (and fe (eq? (stx-e (car fe)) '#%define-values))
          (raise-syntax-error 'begin-for-syntax
                              "body must contain only definitions" form))
        hd))
    (define items
      (for/list ([def (in-list defs)])
        (define fe (syntax-list-elements def))
        (define ids (syntax-list-elements (cadr fe)))
        (unless (and ids (= (length ids) 1) (identifier? (car ids)))
          (raise-syntax-error 'begin-for-syntax
                              "only single definitions are supported" def))
        (list (car ids) (caddr fe))))
    (define events
      (assign-definitions!
       (for/list ([item (in-list items)])
         (macro-def-req 'phase1-value 1 (car item) (next-prepare-index!) (form-origin h)))))
    (for ([item (in-list items)] [be (in-list events)])
      (define id (car item))
      (define hn (macro-binding-hname be))
      (hash-set! prepared-phase1 (id-key 1 'value id) be)
      (set! prepared-phase1-items
            (append prepared-phase1-items (list (list id (cadr item) hn))))
      (add-binding! (stx-scopes id) 'value (stx-e id)
                    (make-binding 'variable (hname-id hn) hn)
                    1)))

  (define (force-prepared-phase1!)
    (for ([item (in-list prepared-phase1-items)])
      (define rhs (cadr item))
      (define hn (caddr item))
      (define rhs* (expand-phase1 rhs phase1-mectx))
      (define v (evaluate-phase1 rhs* phase1-mectx))
      (eval-frame-define! (ectx-phase1-env phase1-mectx)
                          (hname-id hn) v)))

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
       (define rhs* (expand-phase1 rhs phase1-mectx))
       (define proc (evaluate-phase1 rhs* phase1-mectx))
       (set-box! state proc)
       (add-binding! (stx-scopes id) 'macro (stx-e id)
                     (make-binding 'transformer (cons hn proc) hn)
                     0 #t)
       (set! phase1-store (phase1-store-set phase1-store hn proc))
       proc]))

  (define (force-prepared-macros!)
    (for ([rec (in-list prepared-macro-order)])
      (force-prepared-macro! rec)))

  (define (env-handle-form! f replace?)
    (define head (raw-head-name f))
    (case head
      [(begin)
       (define e (syntax-list-elements f))
       (for ([x (in-list (cdr e))]) (env-handle-form! x replace?))]
      [(replace)
       (define e (syntax-list-elements f))
       (unless (and e (= (length e) 2))
         (raise-syntax-error 'replace "expected (replace form)" f))
       (define inner (cadr e))
       (env-handle-form! inner #t)
       (define inner-mode (hash-ref handled-forms inner #f))
       (mark-handled! f (if (eq? inner-mode 'skip) 'skip 'emit))]
      [(define-syntax)
       (define h (expand-head f mectx))
       (env-prepare-syntaxes! h replace?)
       (mark-handled! f 'skip)]
      [(#%define-syntaxes)
       (env-prepare-syntaxes! f replace?)
       (mark-handled! f 'skip)]
      [(begin-for-syntax)
       (env-prepare-phase1! f)
       (mark-handled! f 'skip)]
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
       (set! syntax-rev (cons f syntax-rev))]
      [mode (void)]
      [else (walk!*unhandled f replace?)]))

  (define (walk!*unhandled f replace?)
    (define h (expand-head f mectx))
    (define hr (classify-form h 'module-top))
    (case (and hr (head-ref-kind hr))
      [(protocol)
       (case (head-ref-symbol hr)
         [(require)
          (handle-require-form! h replace?)
          (set! syntax-rev (cons h syntax-rev))]
         [(provide)
          (record-export-request! h replace?)
          (set! syntax-rev (cons h syntax-rev))]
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
  ;; phase-1 values and macro transformers.
  (for ([f (in-list body*)]) (env-handle-form! f #f))
  (force-prepared-phase1!)
  (force-prepared-macros!)
  (set! form-counter prepare-counter)

  (for ([f (in-list body*)]) (walk! f))

  ;; Macro-only export resolution.
  (define provide-requests (reverse provide-requests-rev))
  (define local-bindings (reverse bindings-rev))
  (define imported-bindings (reverse import-bindings-rev))
  (define-values (macro-exports provide-diags)
    (resolve-macro-provides provide-requests local-bindings imported-bindings))
  (raise-diagnostics! provide-diags)

  (define macro-imports
    (for/list ([b (in-list imported-bindings)])
      (macro-import (macro-binding-name b)
                    (macro-binding-kind b)
                    (macro-binding-hname b)
                    (macro-binding-phase b)
                    (macro-binding-source-path b))))

  (define iface (assemble-macro-interface path lang macro-exports macro-imports))

  (define require-requests (reverse require-requests-rev))
  (define protocol
    (macro-protocol
     (for/list ([r (in-list require-requests)])
       (define paths (macro-require-request-paths r))
       (macro-require (macro-require-request-form r)
                      paths
                      (macro-require-request-phase r)
                      (macro-require-request-origin r)
                      (macro-require-request-replace? r)
                      (for/list ([im (in-list macro-imports)]
                                 #:when (memq (macro-import-source-path im) paths))
                        im)))
     (for/list ([r (in-list provide-requests)])
       (macro-provide (macro-provide-request-form r)
                      (macro-provide-request-phase r)
                      (macro-provide-request-origin r)
                      (macro-provide-request-replace? r)
                      macro-exports))))

  (values
   (macro-module path lang module-scopes
                 (reverse syntax-rev)
                 (reverse definitions-rev)
                 (append local-bindings imported-bindings)
                 protocol
                 iface
                 module-stx)
   phase1-store))

;; ---------------------------------------------------------------------------
;; phase-1 expansion

(define (evaluate-phase1 stx ctx)
  (define frame (or (ectx-phase1-env ctx) (make-phase1-frame)))
  (eval-for-syntax stx ctx frame (make-phase1-primitives)))

(define (expand-phase1 s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "phase-1 macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(and (symbol? e) (eq? e 'nil)) s]
    [(symbol? e) (expand-phase1-identifier s ctx fuel)]
    [(and (pair? e) (identifier? (car e))) (expand-phase1-form s ctx fuel)]
    [(or (pair? e) (null? e)) (expand-phase1-implicit '#%app s ctx)]
    [else (expand-phase1-implicit '#%datum s ctx)]))

(define (expand-phase1-identifier s ctx [fuel 10000])
  (define b (resolve-binding s ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b)
     (if (eq? (ectx-context ctx) 'module)
         (raise-syntax-error 'expand
                             (format "unbound identifier in module: ~a" (stx-e s))
                             s)
         (expand-phase1-implicit '#%top s ctx))]
    [(core-form-binding? b)
     (raise-syntax-error 'expand "core form used as an identifier" s)]
    [else s]))

(define (expand-phase1-form s ctx [fuel 10000])
  (define e (stx-e s))
  (define head (car e))
  (define b (resolve-head-binding head ctx))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b) (expand-phase1-implicit '#%app s ctx)]
    [(core-form-binding? b)
     (if (ectx-only-immediate? ctx)
         s
         (expand-phase1-core (binding-payload b) s ctx))]
    [(transformer-binding? b)
     (define out (apply-transformer (binding-payload b) s ctx))
     (if (ectx-only-immediate? ctx) out (expand-phase1 out (phase1-expression-ctx ctx) (sub1 fuel)))]
    [else (expand-phase1-implicit '#%app s ctx)]))

(define (expand-phase1-core tag s ctx)
  (case tag
    [(module) (raise-syntax-error 'module "nested modules are not supported" s)]
    [(#%define-values) (expand-phase1-define-values s ctx)]
    [(#%letrec-values)
     (raise-syntax-error '#%letrec-values "internal form is not allowed in source" s)]
    [(#%app) (expand-phase1-app s ctx)]
    [(#%datum) s]
    [(#%top)
     (define e (stx-e s))
     (unless (pair? e)
       (raise-syntax-error '#%top "bad #%top form" s))
     (when (eq? (ectx-context ctx) 'module)
       (raise-syntax-error '#%top
                           (format "unbound identifier in module: ~a"
                                   (stx->datum (cdr e)))
                           s))
     s]
    [(quote) (require-arity 'quote s 2) s]
    [(quote-syntax)
     (require-arity 'quote-syntax s 2)
     s]
    [(if) (expand-phase1-if s ctx)]
    [(begin) (expand-phase1-begin s ctx)]
    [(lambda) (expand-phase1-lambda s ctx)]
    [(set!) (expand-phase1-set! s ctx)]
    [(syntax-rules) s]
    [else (raise-syntax-error 'expand (format "unknown core form: ~a" tag) s)]))

(define (require-arity who s n)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) n))
    (raise-syntax-error who (format "expected ~a elements" n) s))
  els)

(define (expand-phase1-implicit name s ctx)
  (cond
    [(ectx-only-immediate? ctx) s]
    [else
     (define form
       (case name
         [(#%app)
          (define els (syntax-list-elements s))
          (unless els
            (raise-syntax-error '#%app "application must be a proper list" s))
          (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s) els)]
         [(#%datum)
          (define hid (stx '#%datum (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]
         [(#%top)
          (define hid (stx '#%top (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]))
     (expand-phase1 form ctx)]))

;; Add the body's inside-edge scope to expanded forms, but do not walk into
;; quoted syntax: quote/quote-syntax capture their own binding context.
(define (add-body-scope s sc)
  (define (walk x)
    (define e (stx-e x))
    (cond
      [(and (pair? e) (identifier? (car e))
            (memq (stx-e (car e)) '(quote quote-syntax)))
       x]
      [else
       (define e*
         (cond
           [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
           [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
           [else e]))
       (struct-copy stx x
                    [e e*]
                    [scopes (scope-set-add (stx-scopes x) sc)])]))
  (walk s))

(define (phase1-expression-ctx ctx)
  (if (eq? (ectx-context ctx) 'expression)
      ctx
      (struct-copy ectx ctx [context 'expression])))

(define (expand-phase1-app s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase1 x expr-ctx))))

(define (expand-phase1-if s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) 4))
    (raise-syntax-error 'if "expected (if test then else)" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase1 x expr-ctx))))

(define (expand-phase1-begin s ctx)
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define body (cdr els))
  (when (and (null? body)
             (not (memq (ectx-context ctx) '(module top))))
    (raise-syntax-error 'begin "empty begin is only allowed in a definition context" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list body)]) (expand-phase1 x expr-ctx))))

(define (expand-phase1-lambda s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'lambda "expected (lambda (id ...) body ...)" s))
  (define formals (syntax-list-elements (cadr els)))
  (unless (and formals (andmap identifier? formals))
    (raise-syntax-error 'lambda "lambda formals must be identifiers" s))
  (define names (map stx-e formals))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-syntax-error 'lambda "duplicate lambda formal" s))
  (define local-scope (new-scope 'local))
  (define formals*
    (for/list ([id (in-list formals)]) (add-syntax-scope id local-scope)))
  (define body*
    (for/list ([b (in-list (cddr els))]) (add-syntax-scope b local-scope)))
  (for ([id (in-list formals*)])
    (add-binding! (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable (make-key (stx-e id)))
                  1))
  (define body-expanded (expand-phase1-body body* ctx))
  (make-form-syntax 'lambda (stx-srcloc s) (stx-scopes s)
                    (cons (make-syntax-list formals* (stx-srcloc (cadr els))
                                            (stx-scopes (cadr els)))
                          body-expanded)))

;; Expand a phase-1 body with internal definitions.  This follows the shape of
;; Racket's expand-body: add an inside-edge scope, partially expand to discover
;; definitions, install their bindings, then rewrite to #%letrec-values.
(define (expand-phase1-body forms ctx)
  (define body-scope (new-scope 'local))
  (define forms* (for/list ([f (in-list forms)]) (add-syntax-scope f body-scope)))
  (define expr-ctx (struct-copy ectx ctx [context 'expression]))
  (define clauses-rev '())
  (define exprs-rev '())

  (define (walk! f)
    (define h (add-body-scope (expand-head f ctx) body-scope))
    (define e (syntax-list-elements h))
    (define head (and e (identifier? (car e)) (stx-e (car e))))
    (case head
      [(begin)
       (for ([x (in-list (cdr e))]) (walk! x))]
      [(#%define-values)
       (unless (= (length e) 3)
         (raise-syntax-error '#%define-values "expected (#%define-values (id) rhs)" h))
       (define ids (syntax-list-elements (cadr e)))
       (unless (and ids (= (length ids) 1) (identifier? (car ids)))
         (raise-syntax-error '#%define-values
                             "phase-1 internal definitions support one identifier"
                             h))
       (define id (car ids))
       (add-binding! (stx-scopes id) 'value (stx-e id)
                     (make-binding 'variable (make-key (stx-e id)))
                     1)
       (set! clauses-rev (cons (list id (caddr e)) clauses-rev))]
      [(#%define-syntaxes)
       (raise-syntax-error '#%define-syntaxes
                           "local macros are not supported; define the macro at module top level"
                           h)]
      [else
       (set! exprs-rev (cons h exprs-rev))]))

  (for ([f (in-list forms*)]) (walk! f))
  (define clauses (reverse clauses-rev))
  (define exprs (reverse exprs-rev))
  (define expanded-exprs
    (for/list ([e (in-list exprs)])
      (add-body-scope (expand-phase1 e expr-ctx) body-scope)))
  (cond
    [(null? clauses) expanded-exprs]
    [else
     (define expanded-clauses
       (for/list ([cl (in-list clauses)])
         (define id (car cl))
         (define rhs (cadr cl))
         (make-syntax-list
          (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                (add-body-scope (expand-phase1 rhs expr-ctx) body-scope))
          (stx-srcloc id) (stx-scopes id))))
     (define loc (stx-srcloc (car forms*)))
     (define scopes (stx-scopes (car forms*)))
     (list (make-form-syntax '#%letrec-values loc scopes
                             (cons (make-syntax-list expanded-clauses loc scopes)
                                   expanded-exprs)))]))

(define (expand-phase1-set! s ctx)
  (define els (require-arity 'set! s 3))
  (match-define (list _ id rhs) els)
  (unless (identifier? id)
    (raise-syntax-error 'set! "set! target must be an identifier" s))
  (define b (resolve-binding id ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'set! "ambiguous set! target" s)]
    [(not b) (raise-syntax-error 'set! "set! target is unbound" id)]
    [(variable-binding? b) (void)]
    [else (raise-syntax-error 'set! "set! target is not a phase-1 variable" id)])
  (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
                    (list id (expand-phase1 rhs (phase1-expression-ctx ctx)))))

(define (expand-phase1-define-values s ctx)
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-values "definition is not in a definition context" s))
  (define els (require-arity '#%define-values s 3))
  (define ids (syntax-list-elements (cadr els)))
  (unless (and ids (= (length ids) 1) (identifier? (car ids)))
    (raise-syntax-error '#%define-values "only single definitions are supported" s))
  (define id (car ids))
  (add-binding! (stx-scopes id) 'value (stx-e id)
                (make-binding 'variable (make-key (stx-e id)))
                1)
  (make-form-syntax '#%define-values (stx-srcloc s) (stx-scopes s)
                    (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                          (expand-phase1 (caddr els) (phase1-expression-ctx ctx)))))
