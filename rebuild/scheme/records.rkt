#lang racket/base

;; Typed records for Layer S2 (scheme language frontend).
;;
;; Every facet value emitted by the scheme frontend is built from these
;; transparent records plus the shared `rebuild/core/` records.  Legacy compat
;; tagged-list values never appear in facet-facing fields; boundary and core IR
;; conversion helpers keep legacy shapes local to bridge-data.rkt.

(provide
 ;; -------------------------------------------------------------------------
 ;; declarations / module projection

 (struct-out scheme-fun-decl)
 (struct-out scheme-global-decl)
 (struct-out scheme-record-field)
 (struct-out scheme-record-decl)
 (struct-out scheme-record-type-label)
 (struct-out scheme-import-decl)
 (struct-out scheme-entry)
 (struct-out scheme-language-binding-entry)

 ;; -------------------------------------------------------------------------
 ;; raw scheme AST

 (struct-out scheme-formal)
 (struct-out scheme-function-ast)
 (struct-out scheme-global-ast)
 (struct-out scheme-ast-node)
 (struct-out scheme-place-node)

 (struct-out s-lit)
 (struct-out s-const)
 (struct-out s-local)
 (struct-out s-global)
 (struct-out s-fun-ref)
 (struct-out s-prim-ref)
 (struct-out s-if)
 (struct-out s-begin)
 (struct-out s-app)
 (struct-out s-lambda)
 (struct-out s-case-lambda)
 (struct-out s-set-local)
 (struct-out s-set-global)
 (struct-out s-call)
 (struct-out s-prim)
 (struct-out s-boundary)
 (struct-out s-record-new)
 (struct-out s-record-pred)
 (struct-out s-record-ref)

 (struct-out scheme-const-null)
 (struct-out scheme-const-bool)
 (struct-out scheme-const-int)
 (struct-out scheme-const-char)
 (struct-out scheme-const-symbol)
 (struct-out scheme-const-string)
 (struct-out scheme-const-bytes)
 (struct-out scheme-const-vector)
 (struct-out scheme-const-pair)

 (struct-out scheme-prim-arg)
 (struct-out scheme-boundary-ref)

 ;; -------------------------------------------------------------------------
 ;; closure analysis

 (struct-out scheme-lambda-info)
 (struct-out scheme-case-clause-info)
 (struct-out scheme-case-lambda-info)
 (struct-out scheme-closure-info)

 ;; -------------------------------------------------------------------------
 ;; function metadata / core IR extra operands

 (struct-out scheme-meta-arity)
 (struct-out scheme-meta-case-lambda)
 (struct-out scheme-meta-other)
 (struct-out scheme-function-meta)

 (struct-out scheme-opcode)
 (struct-out scheme-boundary-shape)
 (struct-out scheme-boundary-call-sig)
 (struct-out scheme-boundary-call-flags)
 (struct-out scheme-boundary-call-spec)

 ;; Deterministic opaque tree used only for unusual legacy core operands that
 ;; have no typed scheme meaning.  It is a typed tree, not a legacy tagged-list.
 (struct-out scheme-opaque-atom)
 (struct-out scheme-opaque-pair)
 (struct-out scheme-opaque-vector)

 ;; -------------------------------------------------------------------------
 ;; program-level metadata

 (struct-out scheme-program-info))

;; ---------------------------------------------------------------------------
;; declarations

(struct scheme-fun-decl
  (symbol-id label name arity srcloc origin)
  #:transparent)

(struct scheme-global-decl
  (symbol-id label name srcloc origin)
  #:transparent)

;; A record field is nominal position + field name.  The accessor label is
;; derived from the record name and field name when needed by lowering.
(struct scheme-record-field (index name) #:transparent)

(struct scheme-record-decl
  (type-id symbol-id name type-code fields srcloc origin)
  #:transparent)

;; Typed form of the legacy `(record-type code fields)` import label.
(struct scheme-record-type-label (type-code fields) #:transparent)

(struct scheme-import-decl
  (local-name          ; symbol local spelling in importer
   space               ; 'value | 'type
   symbol-id           ; resolved provider symbol-id (or synthetic for rt boundary)
   kind                ; 'fun | 'global | 'boundary | 'type
   label               ; core label or scheme-record-type-label
   source-module       ; module-id or #f
   export-name         ; symbol or #f
   srcloc
   origin)
  #:transparent)

(struct scheme-entry
  (module-id
   entry-function       ; function-id or #f
   label)               ; core label or #f
  #:transparent)

;; Entry shape of `(module, binding/language)`.  Core defines the wrapper
;; `language-binding-index` but not the entry record.
(struct scheme-language-binding-entry
  (name space symbol-id kind srcloc origin)
  #:transparent)

;; ---------------------------------------------------------------------------
;; raw scheme AST

(struct scheme-formal (local-id name) #:transparent)

;; A function AST is an ID-addressed graph.  `nodes` is a deterministic list
;; sorted by `ast-id-index`; `body` is an ast-id in that graph.  Scheme has no
;; assignment place graph, so `places` is always '().
(struct scheme-function-ast
  (function-id label name formals rest-formal body nodes places srcloc origin)
  #:transparent)

;; A module global initializer expression graph, owned by a synthetic init
;; function-id but associated with the global-id.
(struct scheme-global-ast
  (global-id init-function-id label name init nodes places srcloc origin)
  #:transparent)

(struct scheme-ast-node
  (ast-id kind srcloc origin payload)
  #:transparent)

(struct scheme-place-node
  (place-id kind srcloc origin payload)
  #:transparent)

;; ---------------------------------------------------------------------------
;; typed AST payload variants

(struct s-lit (value) #:transparent)
(struct s-const (id datum) #:transparent)
(struct s-local (local-id) #:transparent)
(struct s-global (label) #:transparent)
(struct s-fun-ref (label) #:transparent)
(struct s-prim-ref (name label) #:transparent)
(struct s-if (test then else) #:transparent)
(struct s-begin (exprs) #:transparent)
(struct s-app (rator args) #:transparent)
(struct s-lambda (formals rest-formal body) #:transparent)
(struct s-case-lambda (clauses) #:transparent)
(struct s-set-local (local-id rhs) #:transparent)
(struct s-set-global (label rhs) #:transparent)
(struct s-call (label args) #:transparent)
(struct s-prim (name args) #:transparent) ; args : (listof scheme-prim-arg)
(struct s-boundary (entry args) #:transparent) ; entry : scheme-boundary-ref
(struct s-record-new (type-code fields) #:transparent)
(struct s-record-pred (type-code arg) #:transparent)
(struct s-record-ref (type-code index arg) #:transparent)

;; ---------------------------------------------------------------------------
;; typed constant descriptors

(struct scheme-const-null () #:transparent)
(struct scheme-const-bool (value) #:transparent)
(struct scheme-const-int (value) #:transparent)
(struct scheme-const-char (codepoint) #:transparent)
(struct scheme-const-symbol (utf8-name) #:transparent)
(struct scheme-const-string (value) #:transparent)
(struct scheme-const-bytes (value) #:transparent) ; mutable/immutable bytes
(struct scheme-const-vector (elements) #:transparent)
(struct scheme-const-pair (car cdr) #:transparent)

;; Typed first-class primitive argument reference.
(struct scheme-prim-arg (ast-id) #:transparent)

;; Typed boundary entry reference used by raw AST `s-boundary` nodes.
(struct scheme-boundary-ref (label) #:transparent)

;; ---------------------------------------------------------------------------
;; closure analysis

(struct scheme-lambda-info
  (function-id label free-local-ids)
  #:transparent)

(struct scheme-case-clause-info
  (index label arity rest? function-id)
  #:transparent)

(struct scheme-case-lambda-info
  (label free-local-ids clauses)
  #:transparent)

(struct scheme-closure-info
  (boxed-local-ids mutated-local-ids lambdas case-lambdas)
  #:transparent)

;; ---------------------------------------------------------------------------
;; scheme metadata

(struct scheme-meta-arity (rest? required) #:transparent)
(struct scheme-meta-case-lambda (owner index min-arity rest?) #:transparent)
;; Preserves an unrecognized printable metadata flag without keeping a legacy
;; tagged-list in the facet value.
(struct scheme-meta-other (opaque) #:transparent)

;; Typed form of legacy `(scheme (n-param n) (n-env m) (flags ...))`.
;; `flags` is a deterministic list of scheme-meta-* records.
(struct scheme-function-meta (n-param n-env flags) #:transparent)

;; ---------------------------------------------------------------------------
;; scheme core IR operand extras

;; Operator/condition/state-kind symbols (binop/cmp/state-get).
(struct scheme-opcode (name) #:transparent)

;; Boundary-call signature and flag operands.
;; Legacy sig shape: ((raw 8) ...); each shape becomes scheme-boundary-shape.
(struct scheme-boundary-shape (kind width) #:transparent)
(struct scheme-boundary-call-sig (shapes) #:transparent)

;; Legacy flags are '(leaf) or '(may-gc?).  Store only the kind symbol.
(struct scheme-boundary-call-flags (kind) #:transparent)

;; Convenience typed spec combining the fixed parts of a boundary call.
;; Core instructions still carry the individual operands; this record is
;; available for diagnostics/views/tools.
(struct scheme-boundary-call-spec
  (target label sig flags state-param)
  #:transparent)

;; Typed opaque tree for unusual legacy operands (e.g. inline-asm fields).
(struct scheme-opaque-atom (value) #:transparent)
(struct scheme-opaque-pair (car cdr) #:transparent)
(struct scheme-opaque-vector (elements) #:transparent)

;; ---------------------------------------------------------------------------
;; program metadata

(struct scheme-program-info
  (program-id
   module-ids
   entry-module-id
   entry-function-id
   entry-label
   start-label
   type-code-start
   type-code-next)
  #:transparent)
