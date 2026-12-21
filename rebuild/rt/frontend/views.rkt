#lang racket/base

;; Deterministic read-only views for Layer 2 (rt language frontend) facets.

(provide register-rt-views!
         register-declare-views!
         register-parse-views!
         register-check-views!
         register-optimize-views!
         register-storage-views!
         register-lower-views!)

(require racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in cast: "../../core/ast.rkt")
         (prefix-in cst: "../../core/storage.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         "../../driver/session.rkt"
         (prefix-in bd: "bridge-data.rkt"))

;; ---------------------------------------------------------------------------
;; datum helpers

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
    [(ci:program-id? v) (list 'program-id (ci:program-id-key v))]
    [(ci:entity-id? v) (ci:entity-id->datum v)]
    [(ct:core-type? v)
     (list 'core-type
           (ct:core-type-kind v)
           (map datum-of (ct:core-type-fields v)))]
    [(cir:operand? v)
     (list 'operand (ci:printable-value v))]
    [else (ci:printable-value v)]))

(define (value-sexp value)
  (datum-of value))

(define (ast-value v)
  (cond
    [(cast:raw-function-ast? v) (cast:raw-function-ast-ast v)]
    [(cast:typed-function-ast? v) (cast:typed-function-ast-ast v)]
    [(cast:optimized-function-ast? v) (cast:optimized-function-ast-ast v)]
    [(cast:function-ast? v) v]
    [else #f]))

(define (ast-summary v kind)
  (define fast (ast-value v))
  (if (not fast)
      (list kind #f)
      (list kind
            (list 'function (datum-of (cast:function-ast-function-id fast)))
            (list 'formals (length (cast:function-ast-formals fast)))
            (list 'ret-type
                  (let ([t (cast:function-ast-ret-type fast)])
                    (if (ct:type? t) (ct:type->string t) (datum-of t))))
            (list 'ast-nodes (hash-count (cast:function-ast-nodes fast)))
            (list 'places (hash-count (cast:function-ast-places fast)))
            (list 'body (datum-of (cast:function-ast-body fast))))))

(define (register-both session facet entity-kind sexp-fn summary-fn)
  (session-register-view! session 'sexp facet entity-kind
                          (lambda (value store) (sexp-fn value store)))
  (session-register-view! session 'summary facet entity-kind
                          (lambda (value store) (summary-fn value store))))

;; ---------------------------------------------------------------------------
;; declare views

(define (symbol-decl-datum sd)
  (list 'symbol-declaration
        (list 'id (datum-of (cdecl:symbol-declaration-id sd)))
        (list 'name (cdecl:symbol-declaration-name sd))
        (list 'kind (cdecl:symbol-declaration-kind sd))
        (list 'srcloc (datum-of (cdecl:symbol-declaration-srcloc sd)))
        (list 'origin (datum-of (cdecl:symbol-declaration-origin sd)))
        (list 'payload (datum-of (cdecl:symbol-declaration-payload sd)))))

(define (register-declare-views! session)
  (register-both
   session 'module/declarations 'module
   (lambda (v _store)
     (list 'declaration-index
           (list 'module-id (datum-of (cm:declaration-index-module-id v)))
           (list 'symbols (map datum-of (cm:declaration-index-symbols v)))
           (list 'funs (map datum-of (cm:declaration-index-funs v)))
           (list 'globals (map datum-of (cm:declaration-index-globals v)))
           (list 'types (map datum-of (cm:declaration-index-types v)))
           (list 'structs (map datum-of (cm:declaration-index-structs v)))))
   (lambda (v _store)
     (list 'declaration-index
           (list 'module-id (datum-of (cm:declaration-index-module-id v)))
           (list 'symbols (length (cm:declaration-index-symbols v)))
           (list 'funs (length (cm:declaration-index-funs v)))
           (list 'globals (length (cm:declaration-index-globals v)))
           (list 'types (length (cm:declaration-index-types v)))
           (list 'structs (length (cm:declaration-index-structs v))))))

  (register-both
   session 'symbol/declaration 'symbol
   (lambda (v _store) (symbol-decl-datum v))
   (lambda (v _store)
     (list 'symbol-declaration
           (datum-of (cdecl:symbol-declaration-id v))
           (cdecl:symbol-declaration-name v)
           (cdecl:symbol-declaration-kind v))))

  (register-both
   session 'type/definition 'type
   (lambda (v _store)
     (list 'type-definition
           (list 'id (datum-of (ct:type-definition-id v)))
           (list 'type (datum-of (ct:type-definition-type v)))
           (list 'srcloc (datum-of (ct:type-definition-srcloc v)))
           (list 'origin (datum-of (ct:type-definition-origin v)))))
   (lambda (v _store)
     (list 'type-definition
           (datum-of (ct:type-definition-id v))
           (let ([t (ct:type-definition-type v)])
             (if (ct:type? t) (ct:type->string t) (datum-of t))))))

  (register-both
   session 'struct/layout 'type
   (lambda (v _store)
     (list 'struct-decl
           (list 'type-id (datum-of (ct:struct-decl-type-id v)))
           (list 'size (ct:struct-decl-size v))
           (list 'align (ct:struct-decl-align v))
           (list 'fields
                 (for/list ([f (in-list (ct:struct-decl-fields v))])
                   (list 'struct-field
                         (datum-of (ct:struct-field-id f))
                         (datum-of (ct:struct-field-type f))
                         (ct:struct-field-offset f)
                         (datum-of (ct:struct-field-srcloc f))
                         (datum-of (ct:struct-field-origin f)))))
           (list 'srcloc (datum-of (ct:struct-decl-srcloc v)))
           (list 'origin (datum-of (ct:struct-decl-origin v)))))
   (lambda (v _store)
     (list 'struct-decl
           (datum-of (ct:struct-decl-type-id v))
           (ct:struct-decl-size v)
           (ct:struct-decl-align v)
           (length (ct:struct-decl-fields v)))))

  (register-both
   session 'module/exports 'module
   (lambda (v _store)
     (list 'exports
           (for/list ([e (in-list v)])
             (list 'export-decl
                   (cm:export-decl-name e)
                   (cm:export-decl-space e)
                   (datum-of (cm:export-decl-symbol-id e))
                   (datum-of (cm:export-decl-origin e))))))
   (lambda (v _store)
     (list 'exports (list 'count (length v)))))

  (register-both
   session 'module/imports 'module
   (lambda (v _store)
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
   (lambda (v _store)
     (list 'imports (list 'count (length v)))))

  (register-both
   session 'module/entry 'module
   (lambda (v _store)
     (list 'module-entry
           (list 'module-id (datum-of (cm:module-entry-module-id v)))
           (list 'entry-function
                 (let ([e (cm:module-entry-entry-function v)])
                   (and e (datum-of e))))))
   (lambda (v _store)
     (list 'module-entry
           (datum-of (cm:module-entry-module-id v))
           (let ([e (cm:module-entry-entry-function v)])
             (and e (datum-of e))))))

  (register-both
   session 'binding/language 'module
   (lambda (v _store)
     (list 'language-binding-index
           (list 'module-id (datum-of (cm:language-binding-index-module-id v)))
           (list 'entries
                 (for/list ([e (in-list (cm:language-binding-index-entries v))])
                   (if (bd:language-binding-entry? e)
                       (list 'language-binding
                             (bd:language-binding-entry-name e)
                             (bd:language-binding-entry-space e)
                             (datum-of (bd:language-binding-entry-symbol-id e))
                             (bd:language-binding-entry-kind e)
                             (datum-of (bd:language-binding-entry-srcloc e))
                             (datum-of (bd:language-binding-entry-origin e)))
                       (datum-of e))))))
   (lambda (v _store)
     (list 'language-binding-index
           (datum-of (cm:language-binding-index-module-id v))
           (list 'entries (length (cm:language-binding-index-entries v)))))))

;; ---------------------------------------------------------------------------
;; parse / check / optimize views

(define (register-parse-views! session)
  (register-both
   session 'function/raw-ast 'function
   (lambda (v _store)
     (list 'raw-function-ast (datum-of (cast:raw-function-ast-ast v))))
   (lambda (v _store) (ast-summary v 'raw-function-ast)))

  (register-both
   session 'global/raw-init 'global
   (lambda (v _store)
     (list 'raw-init-ast
           (list 'global-id (datum-of (cast:raw-init-ast-global-id v)))
           (list 'ast
                 (let ([fast (cast:raw-init-ast-ast v)])
                   (and fast (datum-of fast))))))
   (lambda (v _store)
     (let ([fast (cast:raw-init-ast-ast v)])
       (list 'raw-init-ast
             (datum-of (cast:raw-init-ast-global-id v))
             (list 'ast-nodes
                   (if fast
                       (hash-count (cast:function-ast-nodes fast))
                       0)))))))

(define (register-check-views! session)
  (register-both
   session 'function/typed-ast 'function
   (lambda (v _store)
     (list 'typed-function-ast (datum-of (cast:typed-function-ast-ast v))))
   (lambda (v _store) (ast-summary v 'typed-function-ast))))

(define (register-optimize-views! session)
  (register-both
   session 'function/optimized-ast 'function
   (lambda (v _store)
     (list 'optimized-function-ast
           (datum-of (cast:optimized-function-ast-ast v))))
   (lambda (v _store) (ast-summary v 'optimized-function-ast)))

  (register-both
   session 'function/constness 'function
   (lambda (v _store)
     (list 'constness-fact
           (list 'constant? (cast:constness-fact-constant? v))
           (list 'value (datum-of (cast:constness-fact-value v)))))
   (lambda (v _store)
     (list 'constness-fact
           (cast:constness-fact-constant? v)
           (datum-of (cast:constness-fact-value v))))))

;; ---------------------------------------------------------------------------
;; storage views

(define (register-storage-views! session)
  (register-both
   session 'function/storage 'function
   (lambda (v _store)
     (list 'storage-plan
           (list 'vregs
                 (for/list ([vr (in-list (cst:storage-plan-vregs v))])
                   (list 'plan-vreg
                         (list 'id (cst:plan-vreg-id vr))
                         (list 'ref (datum-of (cst:plan-vreg-ref vr)))
                         (list 'type (datum-of (cst:plan-vreg-type vr)))
                         (list 'kind (cst:plan-vreg-kind vr))
                         (list 'name (cst:plan-vreg-name vr)))))
           (list 'slots
                 (for/list ([sl (in-list (cst:storage-plan-slots v))])
                   (list 'plan-slot
                         (list 'id (cst:plan-slot-id sl))
                         (list 'ref (datum-of (cst:plan-slot-ref sl)))
                         (list 'kind (cst:plan-slot-kind sl))
                         (list 'type (datum-of (cst:plan-slot-type sl)))
                         (list 'name (cst:plan-slot-name sl)))))
           (list 'params
                 (for/list ([p (in-list (cst:storage-plan-params v))])
                   (list 'plan-param
                         (list 'index (cst:plan-param-index p))
                         (list 'ref (datum-of (cst:plan-param-ref p)))
                         (list 'slot-id (cst:plan-param-slot-id p)))))
           (list 'sret (cst:storage-plan-sret v))))
   (lambda (v _store)
     (list 'storage-plan
           (list 'vregs (length (cst:storage-plan-vregs v)))
           (list 'slots (length (cst:storage-plan-slots v)))
           (list 'params (length (cst:storage-plan-params v)))
           (list 'sret (length (cst:storage-plan-sret v))))))

  (register-both
   session 'function/address-taken 'function
   (lambda (v _store) (list 'address-taken (map datum-of v)))
   (lambda (v _store) (list 'address-taken (list 'count (length v))))))

;; ---------------------------------------------------------------------------
;; lower views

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
              (for/list ([p (in-list (cir:core-function-params f))])
                (cir:core-param-slot-id p)))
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
        (list 'srcloc (datum-of (cir:core-function-srcloc f)))))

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

(define (register-lower-views! session)
  (register-both
   session 'function/core 'function
   (lambda (v _store) (core-function-datum v))
   (lambda (v _store) (core-function-summary v)))

  (register-both
   session 'global/core 'global
   (lambda (v _store) (core-global-datum v))
   (lambda (v _store)
     (list 'core-global
           (datum-of (cir:core-global-id v))
           (datum-of (cir:core-global-label v))
           (datum-of (cir:core-global-type v))
           (datum-of (cir:core-global-init v)))))

  (register-both
   session 'module/core 'module
   (lambda (v _store) (module-core-datum v))
   (lambda (v _store) (module-core-summary v)))

  (register-both
   session 'program/core-index 'program
   (lambda (v _store)
     (list 'program-core-index
           (list 'program-id (datum-of (cm:program-core-index-program-id v)))
           (list 'module-ids
                 (map datum-of (cm:program-core-index-module-ids v)))
           (list 'function-ids
                 (map datum-of (cm:program-core-index-function-ids v)))
           (list 'global-ids
                 (map datum-of (cm:program-core-index-global-ids v)))
           (list 'entry-label
                 (let ([l (cm:program-core-index-entry-label v)])
                   (and l (datum-of l))))
           (list 'image-init-label
                 (let ([l (cm:program-core-index-image-init-label v)])
                   (and l (datum-of l))))))
   (lambda (v _store)
     (list 'program-core-index
           (datum-of (cm:program-core-index-program-id v))
           (list 'modules (length (cm:program-core-index-module-ids v)))
           (list 'functions (length (cm:program-core-index-function-ids v)))
           (list 'globals (length (cm:program-core-index-global-ids v)))
           (datum-of (cm:program-core-index-entry-label v))
           (datum-of (cm:program-core-index-image-init-label v))))))

(define (register-rt-views! session)
  (register-declare-views! session)
  (register-parse-views! session)
  (register-check-views! session)
  (register-optimize-views! session)
  (register-storage-views! session)
  (register-lower-views! session)
  (void))
