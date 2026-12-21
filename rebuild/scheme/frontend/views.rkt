#lang racket/base

;; Deterministic read-only views for Layer S2 (scheme language frontend)
;; facets.  Views are pure projections of typed facet values.

(provide register-scheme-views!
         register-scheme-declare-views!
         register-scheme-parse-views!
         register-scheme-closure-views!
         register-scheme-lower-views!)

(require racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         "../../driver/session.rkt"
         "../records.rkt")

;; ---------------------------------------------------------------------------
;; generic datum projection

(define (datum-of v)
  (cond
    [(ci:label? v) (cons 'label (ci:label->chain v))]
    [(ci:srcloc? v) (ci:srcloc->datum v)]
    [(ci:origin? v)
     (list 'origin
           (ci:origin-kind v)
           (and (ci:origin-srcloc v)
                (ci:srcloc->datum (ci:origin-srcloc v)))
           (datum-of (ci:origin-parent v))
           (datum-of (ci:origin-reason v)))]
    [(ci:entity-id? v) (ci:entity-id->datum v)]
    [(ct:core-type? v)
     (list 'core-type
           (ct:core-type-kind v)
           (map datum-of (ct:core-type-fields v)))]
    [(cir:operand? v)
     (list 'operand (ci:printable-value v))]
    [(scheme-opaque-atom? v) (list 'opaque-atom (datum-of (scheme-opaque-atom-value v)))]
    [(scheme-opaque-pair? v)
     (list 'opaque-pair
           (datum-of (scheme-opaque-pair-car v))
           (datum-of (scheme-opaque-pair-cdr v)))]
    [(scheme-opaque-vector? v)
     (list 'opaque-vector
           (map datum-of (scheme-opaque-vector-elements v)))]
    [(struct? v)
     (define vals (vector->list (struct->vector v)))
     (cons (car vals) (map datum-of (cdr vals)))]
    [else (ci:printable-value v)]))

(define (register-both session facet entity-kind sexp-fn summary-fn)
  (session-register-view! session 'sexp facet entity-kind
                          (lambda (value _store) (sexp-fn value)))
  (session-register-view! session 'summary facet entity-kind
                          (lambda (value _store) (summary-fn value))))

(define (id-datum x) (datum-of x))

(define (core-type-label t)
  (cond
    [(ct:core-type? t) (ct:core-type->string t)]
    [(ct:type? t) (ct:type->string t)]
    [else (datum-of t)]))

;; ---------------------------------------------------------------------------
;; declarations views

(define (symbol-declaration-datum sd)
  (list 'symbol-declaration
        (list 'id (id-datum (cdecl:symbol-declaration-id sd)))
        (list 'name (cdecl:symbol-declaration-name sd))
        (list 'kind (cdecl:symbol-declaration-kind sd))
        (list 'srcloc (datum-of (cdecl:symbol-declaration-srcloc sd)))
        (list 'origin (datum-of (cdecl:symbol-declaration-origin sd)))
        (list 'payload (datum-of (cdecl:symbol-declaration-payload sd)))))

(define (declaration-index-datum v)
  (list 'declaration-index
        (list 'module-id (datum-of (cm:declaration-index-module-id v)))
        (list 'symbols (map datum-of (cm:declaration-index-symbols v)))
        (list 'funs (map datum-of (cm:declaration-index-funs v)))
        (list 'globals (map datum-of (cm:declaration-index-globals v)))
        (list 'types (map datum-of (cm:declaration-index-types v)))
        (list 'structs (map datum-of (cm:declaration-index-structs v)))))

(define (declaration-index-summary v)
  (list 'declaration-index
        (datum-of (cm:declaration-index-module-id v))
        (list 'symbols (length (cm:declaration-index-symbols v)))
        (list 'funs (length (cm:declaration-index-funs v)))
        (list 'globals (length (cm:declaration-index-globals v)))
        (list 'types (length (cm:declaration-index-types v)))
        (list 'structs (length (cm:declaration-index-structs v)))))

(define (register-scheme-declare-views! session)
  (register-both
   session 'module/declarations 'module
   (lambda (v)
     (if (cm:declaration-index? v)
         (declaration-index-datum v)
         (datum-of v)))
   (lambda (v)
     (if (cm:declaration-index? v)
         (declaration-index-summary v)
         (list 'module/declarations (datum-of v)))))

  (register-both
   session 'symbol/declaration 'symbol
   (lambda (v)
     (if (cdecl:symbol-declaration? v)
         (symbol-declaration-datum v)
         (datum-of v)))
   (lambda (v)
     (if (cdecl:symbol-declaration? v)
         (list 'symbol-declaration
               (datum-of (cdecl:symbol-declaration-id v))
               (cdecl:symbol-declaration-name v)
               (cdecl:symbol-declaration-kind v))
         (datum-of v))))

  (register-both
   session 'type/definition 'type
   (lambda (v)
     (if (ct:type-definition? v)
         (list 'type-definition
               (list 'id (datum-of (ct:type-definition-id v)))
               (list 'type (datum-of (ct:type-definition-type v)))
               (list 'srcloc (datum-of (ct:type-definition-srcloc v)))
               (list 'origin (datum-of (ct:type-definition-origin v))))
         (datum-of v)))
   (lambda (v)
     (if (ct:type-definition? v)
         (list 'type-definition
               (datum-of (ct:type-definition-id v))
               (core-type-label (ct:type-definition-type v)))
         (datum-of v))))

  (register-both
   session 'scheme/record-layout 'type
   (lambda (v)
     (if (scheme-record-decl? v)
         (list 'scheme-record-decl
               (list 'type-id (datum-of (scheme-record-decl-type-id v)))
               (list 'symbol-id (datum-of (scheme-record-decl-symbol-id v)))
               (list 'name (scheme-record-decl-name v))
               (list 'type-code (scheme-record-decl-type-code v))
               (list 'fields
                     (for/list ([f (in-list (scheme-record-decl-fields v))])
                       (list (scheme-record-field-index f)
                             (scheme-record-field-name f))))
               (list 'srcloc (datum-of (scheme-record-decl-srcloc v)))
               (list 'origin (datum-of (scheme-record-decl-origin v))))
         (datum-of v)))
   (lambda (v)
     (if (scheme-record-decl? v)
         (list 'scheme-record-decl
               (datum-of (scheme-record-decl-type-id v))
               (scheme-record-decl-name v)
               (scheme-record-decl-type-code v)
               (length (scheme-record-decl-fields v)))
         (datum-of v))))

  (register-both
   session 'module/exports 'module
   (lambda (v)
     (list 'exports
           (for/list ([e (in-list v)])
             (list 'export-decl
                   (cm:export-decl-name e)
                   (cm:export-decl-space e)
                   (datum-of (cm:export-decl-symbol-id e))
                   (datum-of (cm:export-decl-origin e))))))
   (lambda (v) (list 'exports (list 'count (length v)))))

  (register-both
   session 'module/imports 'module
   (lambda (v)
     (list 'imports
           (for/list ([i (in-list v)])
             (list 'import-decl
                   (cm:import-decl-local-name i)
                   (cm:import-decl-space i)
                   (datum-of (cm:import-decl-symbol-id i))
                   (datum-of (cm:import-decl-source-module i))
                   (cm:import-decl-export-name i)
                   (datum-of (cm:import-decl-srcloc i))
                   (datum-of (cm:import-decl-origin i))))))
   (lambda (v) (list 'imports (list 'count (length v)))))

  (register-both
   session 'scheme/imports 'module
   (lambda (v)
     (list 'scheme-imports
           (list 'count (length v))
           (for/list ([im (in-list v)])
             (list 'scheme-import-decl
                   (scheme-import-decl-local-name im)
                   (scheme-import-decl-space im)
                   (datum-of (scheme-import-decl-symbol-id im))
                   (scheme-import-decl-kind im)
                   (datum-of (scheme-import-decl-label im))
                   (datum-of (scheme-import-decl-source-module im))
                   (scheme-import-decl-export-name im)
                   (datum-of (scheme-import-decl-srcloc im))
                   (datum-of (scheme-import-decl-origin im))))))
   (lambda (v)
     (list 'scheme-imports (list 'count (length v)))))

  (register-both
   session 'module/entry 'module
   (lambda (v)
     (if (cm:module-entry? v)
         (list 'module-entry
               (list 'module-id (datum-of (cm:module-entry-module-id v)))
               (list 'entry-function
                     (let ([e (cm:module-entry-entry-function v)])
                       (and e (datum-of e)))))
         (datum-of v)))
   (lambda (v)
     (if (cm:module-entry? v)
         (list 'module-entry
               (datum-of (cm:module-entry-module-id v))
               (let ([e (cm:module-entry-entry-function v)])
                 (and e (datum-of e))))
         (datum-of v))))

  (register-both
   session 'binding/language 'module
   (lambda (v)
     (if (cm:language-binding-index? v)
         (list 'language-binding-index
               (list 'module-id
                     (datum-of (cm:language-binding-index-module-id v)))
               (list 'entries
                     (for/list ([e (in-list
                                    (cm:language-binding-index-entries v))])
                       (if (scheme-language-binding-entry? e)
                           (list 'language-binding-entry
                                 (scheme-language-binding-entry-name e)
                                 (scheme-language-binding-entry-space e)
                                 (datum-of
                                  (scheme-language-binding-entry-symbol-id e))
                                 (scheme-language-binding-entry-kind e)
                                 (datum-of
                                  (scheme-language-binding-entry-srcloc e))
                                 (datum-of
                                  (scheme-language-binding-entry-origin e)))
                           (datum-of e)))))
         (datum-of v)))
   (lambda (v)
     (if (cm:language-binding-index? v)
         (list 'language-binding-index
               (datum-of (cm:language-binding-index-module-id v))
               (list 'entries
                     (length (cm:language-binding-index-entries v))))
         (datum-of v)))))

;; ---------------------------------------------------------------------------
;; parse views

(define (ast-node-datum n)
  (list 'scheme-ast-node
        (list 'ast-id (datum-of (scheme-ast-node-ast-id n)))
        (list 'kind (scheme-ast-node-kind n))
        (list 'srcloc (datum-of (scheme-ast-node-srcloc n)))
        (list 'origin (datum-of (scheme-ast-node-origin n)))
        (list 'payload (datum-of (scheme-ast-node-payload n)))))

(define (function-ast-datum v)
  (list 'scheme-function-ast
        (list 'function-id (datum-of (scheme-function-ast-function-id v)))
        (list 'label (datum-of (scheme-function-ast-label v)))
        (list 'name (scheme-function-ast-name v))
        (list 'formals
              (for/list ([f (in-list (scheme-function-ast-formals v))])
                (list 'scheme-formal
                      (datum-of (scheme-formal-local-id f))
                      (scheme-formal-name f))))
        (list 'rest-formal
              (let ([rf (scheme-function-ast-rest-formal v)])
                (and rf (scheme-formal-name rf))))
        (list 'body (datum-of (scheme-function-ast-body v)))
        (list 'nodes (map ast-node-datum (scheme-function-ast-nodes v)))
        (list 'places (length (scheme-function-ast-places v)))
        (list 'srcloc (datum-of (scheme-function-ast-srcloc v)))
        (list 'origin (datum-of (scheme-function-ast-origin v)))))

(define (function-ast-summary v)
  (list 'scheme-function-ast
        (list 'function-id (datum-of (scheme-function-ast-function-id v)))
        (list 'label (datum-of (scheme-function-ast-label v)))
        (list 'name (scheme-function-ast-name v))
        (list 'formals (length (scheme-function-ast-formals v)))
        (list 'nodes (length (scheme-function-ast-nodes v)))
        (list 'body (datum-of (scheme-function-ast-body v)))))

(define (global-ast-datum v)
  (list 'scheme-global-ast
        (list 'global-id (datum-of (scheme-global-ast-global-id v)))
        (list 'init-function-id
              (datum-of (scheme-global-ast-init-function-id v)))
        (list 'label (datum-of (scheme-global-ast-label v)))
        (list 'name (scheme-global-ast-name v))
        (list 'init (datum-of (scheme-global-ast-init v)))
        (list 'nodes (map ast-node-datum (scheme-global-ast-nodes v)))
        (list 'places (length (scheme-global-ast-places v)))
        (list 'srcloc (datum-of (scheme-global-ast-srcloc v)))
        (list 'origin (datum-of (scheme-global-ast-origin v)))))

(define (global-ast-summary v)
  (list 'scheme-global-ast
        (list 'global-id (datum-of (scheme-global-ast-global-id v)))
        (list 'label (datum-of (scheme-global-ast-label v)))
        (list 'name (scheme-global-ast-name v))
        (list 'nodes (length (scheme-global-ast-nodes v)))
        (list 'init (datum-of (scheme-global-ast-init v)))))

(define (register-scheme-parse-views! session)
  (register-both
   session 'scheme/raw-ast 'function
   (lambda (v)
     (if (scheme-function-ast? v) (function-ast-datum v) (datum-of v)))
   (lambda (v)
     (if (scheme-function-ast? v) (function-ast-summary v) (datum-of v))))

  (register-both
   session 'scheme/raw-init 'global
   (lambda (v)
     (if (scheme-global-ast? v) (global-ast-datum v) (datum-of v)))
   (lambda (v)
     (if (scheme-global-ast? v) (global-ast-summary v) (datum-of v)))))

;; ---------------------------------------------------------------------------
;; closure views

(define (lambda-info-datum li)
  (list 'scheme-lambda-info
        (list 'function-id (datum-of (scheme-lambda-info-function-id li)))
        (list 'label (datum-of (scheme-lambda-info-label li)))
        (list 'free-local-ids
              (map datum-of (scheme-lambda-info-free-local-ids li)))))

(define (case-clause-datum cl)
  (list 'scheme-case-clause-info
        (list 'index (scheme-case-clause-info-index cl))
        (list 'label (datum-of (scheme-case-clause-info-label cl)))
        (list 'arity (scheme-case-clause-info-arity cl))
        (list 'rest? (scheme-case-clause-info-rest? cl))
        (list 'function-id (datum-of (scheme-case-clause-info-function-id cl)))))

(define (case-lambda-datum cl)
  (list 'scheme-case-lambda-info
        (list 'label (datum-of (scheme-case-lambda-info-label cl)))
        (list 'free-local-ids
              (map datum-of (scheme-case-lambda-info-free-local-ids cl)))
        (list 'clauses (map case-clause-datum (scheme-case-lambda-info-clauses cl)))))

(define (closure-info-datum ci)
  (list 'scheme-closure-info
        (list 'boxed-local-ids
              (map datum-of (scheme-closure-info-boxed-local-ids ci)))
        (list 'mutated-local-ids
              (map datum-of (scheme-closure-info-mutated-local-ids ci)))
        (list 'lambdas
              (map lambda-info-datum (scheme-closure-info-lambdas ci)))
        (list 'case-lambdas
              (map case-lambda-datum (scheme-closure-info-case-lambdas ci)))))

(define (closure-info-summary ci)
  (list 'scheme-closure-info
        (list 'boxed (length (scheme-closure-info-boxed-local-ids ci)))
        (list 'mutated (length (scheme-closure-info-mutated-local-ids ci)))
        (list 'lambdas (length (scheme-closure-info-lambdas ci)))
        (list 'case-lambdas (length (scheme-closure-info-case-lambdas ci)))))

(define (register-scheme-closure-views! session)
  (register-both
   session 'scheme/closures 'module
   (lambda (v)
     (if (scheme-closure-info? v) (closure-info-datum v) (datum-of v)))
   (lambda (v)
     (if (scheme-closure-info? v) (closure-info-summary v) (datum-of v))))

  (register-both
   session 'scheme/closure 'function
   (lambda (v)
     (cond
       [(scheme-closure-info? v) (closure-info-datum v)]
       [(scheme-lambda-info? v) (lambda-info-datum v)]
       [(scheme-case-clause-info? v) (case-clause-datum v)]
       [(scheme-case-lambda-info? v) (case-lambda-datum v)]
       [else (datum-of v)]))
   (lambda (v)
     (cond
       [(scheme-closure-info? v) (closure-info-summary v)]
       [(scheme-lambda-info? v)
        (list 'scheme-lambda-info
              (datum-of (scheme-lambda-info-function-id v))
              (datum-of (scheme-lambda-info-label v))
              (length (scheme-lambda-info-free-local-ids v)))]
       [(scheme-case-clause-info? v)
        (list 'scheme-case-clause-info
              (scheme-case-clause-info-index v)
              (datum-of (scheme-case-clause-info-label v))
              (scheme-case-clause-info-arity v)
              (scheme-case-clause-info-rest? v))]
       [(scheme-case-lambda-info? v)
        (list 'scheme-case-lambda-info
              (datum-of (scheme-case-lambda-info-label v))
              (length (scheme-case-lambda-info-free-local-ids v))
              (length (scheme-case-lambda-info-clauses v)))]
       [else (datum-of v)]))))

;; ---------------------------------------------------------------------------
;; meta / lower views

(define (meta-datum m)
  (list 'scheme-function-meta
        (list 'n-param (scheme-function-meta-n-param m))
        (list 'n-env (scheme-function-meta-n-env m))
        (list 'flags
              (for/list ([f (in-list (scheme-function-meta-flags m))])
                (datum-of f)))))

(define (core-instr-datum i)
  (cons (cir:core-instr-op i)
        (cons (datum-of (cir:core-instr-origin i))
              (map datum-of (cir:core-instr-operands i)))))

(define (core-term-datum t)
  (cons (cir:core-term-op t)
        (cons (datum-of (cir:core-term-origin t))
              (map datum-of (cir:core-term-operands t)))))

(define (core-function-datum f)
  (list 'core-function
        (list 'id (datum-of (cir:core-function-id f)))
        (list 'label (datum-of (cir:core-function-label f)))
        (list 'name (cir:core-function-name f))
        (list 'params
              (map cir:core-param-slot-id (cir:core-function-params f)))
        (list 'ret-type (datum-of (cir:core-function-ret-type f)))
        (list 'vregs
              (for/list ([v (in-list (cir:core-function-vregs f))])
                (list 'vreg
                      (cir:core-vreg-id v)
                      (datum-of (cir:core-vreg-type v))
                      (cir:core-vreg-kind v)
                      (cir:core-vreg-name v)
                      (datum-of (cir:core-vreg-key v)))))
        (list 'slots
              (for/list ([s (in-list (cir:core-function-slots f))])
                (list 'slot
                      (cir:core-slot-id s)
                      (datum-of (cir:core-slot-type s))
                      (cir:core-slot-kind s)
                      (cir:core-slot-name s)
                      (datum-of (cir:core-slot-key s)))))
        (list 'entry-block (datum-of (cir:core-function-entry-block f)))
        (list 'blocks
              (for/list ([b (in-list (cir:core-function-blocks f))])
                (list 'block
                      (list 'label (datum-of (cir:core-block-label b)))
                      (list 'instrs
                            (map core-instr-datum (cir:core-block-instrs b)))
                      (list 'term
                            (let ([t (cir:core-block-term b)])
                              (and t (core-term-datum t))))
                      (list 'srcloc (datum-of (cir:core-block-srcloc b))))))
        (list 'srcloc (datum-of (cir:core-function-srcloc f)))
        (list 'meta
              (let ([m (cir:core-function-meta f)])
                (and m (datum-of m))))))

(define (core-function-summary f)
  (list 'core-function
        (list 'id (datum-of (cir:core-function-id f)))
        (list 'label (datum-of (cir:core-function-label f)))
        (list 'name (cir:core-function-name f))
        (list 'params (length (cir:core-function-params f)))
        (list 'vregs (length (cir:core-function-vregs f)))
        (list 'slots (length (cir:core-function-slots f)))
        (list 'blocks (length (cir:core-function-blocks f)))))

(define (core-global-datum g)
  (list 'core-global
        (list 'id (datum-of (cir:core-global-id g)))
        (list 'label (datum-of (cir:core-global-label g)))
        (list 'type (datum-of (cir:core-global-type g)))
        (list 'init (datum-of (cir:core-global-init g)))
        (list 'srcloc (datum-of (cir:core-global-srcloc g)))))

(define (core-global-summary g)
  (list 'core-global
        (datum-of (cir:core-global-id g))
        (datum-of (cir:core-global-label g))
        (datum-of (cir:core-global-type g))))

(define (module-core-datum v)
  (cond
    [(cir:core-module-index? v)
     (list 'core-module-index
           (list 'module-id (datum-of (cir:core-module-index-module-id v)))
           (list 'global-ids (map datum-of (cir:core-module-index-global-ids v)))
           (list 'function-ids (map datum-of (cir:core-module-index-function-ids v)))
           (list 'entry-label
                 (let ([l (cir:core-module-index-entry-label v)])
                   (and l (datum-of l))))
           (list 'image-init-label
                 (let ([l (cir:core-module-index-image-init-label v)])
                   (and l (datum-of l)))))]
    [(cm:module-core-index? v)
     (list 'module-core-index
           (list 'module-id (datum-of (cm:module-core-index-module-id v)))
           (list 'global-ids (map datum-of (cm:module-core-index-global-ids v)))
           (list 'function-ids (map datum-of (cm:module-core-index-function-ids v)))
           (list 'entry-label
                 (let ([l (cm:module-core-index-entry-label v)])
                   (and l (datum-of l))))
           (list 'image-init-label
                 (let ([l (cm:module-core-index-image-init-label v)])
                   (and l (datum-of l)))))]
    [else (datum-of v)]))

(define (module-core-summary v)
  (cond
    [(cir:core-module-index? v)
     (list 'core-module-index
           (datum-of (cir:core-module-index-module-id v))
           (list 'globals (length (cir:core-module-index-global-ids v)))
           (list 'functions (length (cir:core-module-index-function-ids v)))
           (datum-of (cir:core-module-index-entry-label v))
           (datum-of (cir:core-module-index-image-init-label v)))]
    [(cm:module-core-index? v)
     (list 'module-core-index
           (datum-of (cm:module-core-index-module-id v))
           (list 'globals (length (cm:module-core-index-global-ids v)))
           (list 'functions (length (cm:module-core-index-function-ids v)))
           (datum-of (cm:module-core-index-entry-label v))
           (datum-of (cm:module-core-index-image-init-label v)))]
    [else (datum-of v)]))

(define (program-core-datum v)
  (list 'program-core-index
        (list 'program-id (datum-of (cm:program-core-index-program-id v)))
        (list 'module-ids (map datum-of (cm:program-core-index-module-ids v)))
        (list 'function-ids
              (map datum-of (cm:program-core-index-function-ids v)))
        (list 'global-ids (map datum-of (cm:program-core-index-global-ids v)))
        (list 'entry-label
              (let ([l (cm:program-core-index-entry-label v)])
                (and l (datum-of l))))
        (list 'image-init-label
              (let ([l (cm:program-core-index-image-init-label v)])
                (and l (datum-of l))))))

(define (program-core-summary v)
  (list 'program-core-index
        (datum-of (cm:program-core-index-program-id v))
        (list 'modules (length (cm:program-core-index-module-ids v)))
        (list 'functions (length (cm:program-core-index-function-ids v)))
        (list 'globals (length (cm:program-core-index-global-ids v)))
        (datum-of (cm:program-core-index-entry-label v))
        (datum-of (cm:program-core-index-image-init-label v))))

(define (scheme-program-datum v)
  (list 'scheme-program-info
        (list 'program-id (datum-of (scheme-program-info-program-id v)))
        (list 'module-ids (map datum-of (scheme-program-info-module-ids v)))
        (list 'entry-module-id
              (datum-of (scheme-program-info-entry-module-id v)))
        (list 'entry-function-id
              (datum-of (scheme-program-info-entry-function-id v)))
        (list 'entry-label (datum-of (scheme-program-info-entry-label v)))
        (list 'start-label (datum-of (scheme-program-info-start-label v)))
        (list 'type-code-start (scheme-program-info-type-code-start v))
        (list 'type-code-next (scheme-program-info-type-code-next v))))

(define (scheme-program-summary v)
  (list 'scheme-program-info
        (datum-of (scheme-program-info-program-id v))
        (list 'modules (length (scheme-program-info-module-ids v)))
        (datum-of (scheme-program-info-entry-function-id v))
        (datum-of (scheme-program-info-entry-label v))
        (datum-of (scheme-program-info-start-label v))
        (list 'type-code-start (scheme-program-info-type-code-start v))
        (list 'type-code-next (scheme-program-info-type-code-next v))))

(define (register-scheme-lower-views! session)
  (register-both
   session 'function/core 'function
   (lambda (v) (if (cir:core-function? v) (core-function-datum v) (datum-of v)))
   (lambda (v) (if (cir:core-function? v) (core-function-summary v) (datum-of v))))

  (register-both
   session 'global/core 'global
   (lambda (v) (if (cir:core-global? v) (core-global-datum v) (datum-of v)))
   (lambda (v) (if (cir:core-global? v) (core-global-summary v) (datum-of v))))

  (register-both
   session 'module/core 'module
   (lambda (v) (module-core-datum v))
   (lambda (v) (module-core-summary v)))

  (register-both
   session 'program/core-index 'program
   (lambda (v)
     (if (cm:program-core-index? v)
         (program-core-datum v)
         (datum-of v)))
   (lambda (v)
     (if (cm:program-core-index? v)
         (program-core-summary v)
         (datum-of v))))

  (register-both
   session 'scheme/meta 'function
   (lambda (v)
     (if (scheme-function-meta? v) (meta-datum v) (datum-of v)))
   (lambda (v)
     (if (scheme-function-meta? v)
         (list 'scheme-function-meta
               (scheme-function-meta-n-param v)
               (scheme-function-meta-n-env v)
               (length (scheme-function-meta-flags v)))
         (datum-of v))))

  (register-both
   session 'scheme/program 'program
   (lambda (v)
     (if (scheme-program-info? v) (scheme-program-datum v) (datum-of v)))
   (lambda (v)
     (if (scheme-program-info? v) (scheme-program-summary v) (datum-of v)))))

(define (register-scheme-views! session)
  (register-scheme-declare-views! session)
  (register-scheme-parse-views! session)
  (register-scheme-closure-views! session)
  (register-scheme-lower-views! session)
  (void))
