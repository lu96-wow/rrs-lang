#lang racket/base

;; Bridge between compat rt frontend s-exp data and typed core records.
;;
;; All exported facet values are built from rebuild/core records.  Legacy
;; tagged-list values only live inside translator calls and local conversion
;; helpers; they are never stored directly in CompileStore facets.

(provide (all-defined-out))

(require racket/list
         racket/match
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in cast: "../../core/ast.rkt")
         (prefix-in cst: "../../core/storage.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in bs: "../../frontend/bridge-syntax.rkt")
         (prefix-in c: "../../compat/compiler/common/api.rkt")
         (prefix-in cd: "../../compat/compiler/common/diagnostic.rkt")
         (prefix-in ce: "../../compat/compiler/common/error.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in ocore: "../../compat/compiler/core/api.rkt"))

;; ---------------------------------------------------------------------------
;; workaround records for core contracts that are not defined there

;; Raw AST type variables are mentioned by the language-core design but not
;; defined in core/ast.rkt.  They never leave raw-AST construction.
(struct type-var (id) #:transparent)

;; Entries of (module, binding/language).  Core defines the index wrapper but
;; not the entry record.
(struct language-binding-entry
  (name space symbol-id kind srcloc origin) #:transparent)

;; Core declarations bundle: values ready to commit to per-entity facets.
(struct declarations-bundle
  (index
   symbols          ; (listof symbol-declaration)
   type-definitions ; (listof type-definition)
   struct-decls     ; (listof struct-decl)
   exports          ; (listof export-decl)
   imports          ; (listof import-decl)
   language-index)  ; language-binding-index
  #:transparent)

;; ---------------------------------------------------------------------------
;; source locations / origins

(define (legacy-source->source-id src)
  (cond
    [(ci:source-id? src) src]
    [(or (string? src) (path? src)) (ci:path-source-id src)]
    [(symbol? src) (ci:virtual-source-id (symbol->string src))]
    [else (ci:virtual-source-id (format "~a" src))]))

(define (legacy-src->core-srcloc src)
  (cond
    [(not src) #f]
    [(ci:srcloc? src) src]
    [(ci:origin? src) (ci:origin-srcloc src)]
    [(and (pair? src) (memq (car src) '(src srcloc)) (= 4 (length src)))
     ;; Use bridge-syntax's resolver-aware compat srcloc conversion.
     (bs:legacy-srcloc->srcloc
      (c:srcloc (cadr src) (caddr src) (cadddr src)))]
    [(c:srcloc? src) (bs:legacy-srcloc->srcloc src)]
    [(c:stx? src)
     (bs:legacy-srcloc->srcloc (c:stx-srcloc src))]
    [else #f]))

(define (core-srcloc->legacy-src loc)
  (cond
    [(not loc) #f]
    [(ci:srcloc? loc)
     (list 'src
           (ci:source-id->display (ci:srcloc-source-id loc))
           (ci:srcloc-start loc)
           (ci:srcloc-end loc))]
    [(ci:origin? loc)
     (let ([l (ci:origin-srcloc loc)])
       (and l (core-srcloc->legacy-src l)))]
    [(and (pair? loc) (memq (car loc) '(src srcloc)) (= 4 (length loc))) loc]
    [else #f]))

(define (core-origin->legacy-src o)
  (cond
    [(not o) #f]
    [(ci:origin? o) (core-srcloc->legacy-src (ci:origin-srcloc o))]
    [(ci:srcloc? o) (core-srcloc->legacy-src o)]
    [else #f]))

(define (legacy-src->core-origin src)
  (define loc (legacy-src->core-srcloc src))
  (and loc (ci:source-origin loc)))

;; ---------------------------------------------------------------------------
;; legacy diagnostics -> core diagnostics

(define (legacy-diagnostic->core-diagnostic d [owner 'rt-frontend])
  (define who (cd:diagnostic-who d))
  (define legacy-kind (cd:diagnostic-kind d))
  (define inferred (cd:infer-error-kind who))
  (define loc (legacy-src->core-srcloc (cd:diagnostic-srcloc d)))
  (define kind
    (cond
      [(symbol? legacy-kind) legacy-kind]
      [(symbol? inferred) inferred]
      [else 'internal]))
  (define code (if (symbol? who) who (if (symbol? inferred) inferred 'internal)))
  (ci:make-diagnostic
   kind
   'error
   owner
   loc
   (and loc (ci:source-origin loc))
   code
   (cd:diagnostic-msg d)
   (list (cons 'legacy-who who)
         (cons 'legacy-form (cd:diagnostic-form d)))
   #f))

(define (legacy-diagnostics->core-diagnostics ds [owner 'rt-frontend])
  (for/list ([d (in-list ds)])
    (legacy-diagnostic->core-diagnostic d owner)))

(define (legacy-exn->core-diagnostics e [owner 'rt-frontend])
  (legacy-diagnostics->core-diagnostics
   (ce:exn->diagnostics e)
   owner))

;; ---------------------------------------------------------------------------
;; keys / identities

(define (legacy-module-ref->symbol-id key [space 'value])
  (cond
    [(ci:symbol-id? key) key]
    [(and (pair? key) (eq? (car key) 'module-ref) (= 4 (length key)))
     (ci:make-symbol-id
      (ci:module-id (cadr key) 'rt)
      space
      (caddr key)
      (cadddr key))]
    [(and (c:hname? key))
     (let ([id (c:hname-id key)])
       (cond
         [(c:module-id? id)
          (ci:make-symbol-id
           (ci:module-id (c:module-id-path id) 'rt)
           (or space (c:hname-space key))
           (c:module-id-phase id)
           (c:module-id-defined-sym id))]
         [else
          (ci:make-symbol-id
           (ci:module-id '<local> 'rt)
           (or space 'value)
           'runtime
           (if (symbol? id) id '<anonymous>))]))]
    [(symbol? key)
     (ci:make-symbol-id (ci:module-id '<anonymous> 'rt)
                        space 'runtime key)]
    [else
     (ci:make-symbol-id (ci:module-id '<anonymous> 'rt)
                        space 'runtime
                        (if (symbol? key) key '<anonymous>))]))

(define (symbol-id->legacy-key sid)
  (define m (ci:symbol-id-module sid))
  (list 'module-ref
        (ci:module-id-path m)
        (ci:symbol-id-phase sid)
        (ci:symbol-id-defined-sym sid)))

(define (legacy-local-ref->local-id key fid)
  (cond
    [(ci:local-id? key) key]
    [(and (pair? key) (eq? (car key) 'local-ref) (= 3 (length key)))
     (define name (cadr key))
     (define id (caddr key))
     (ci:make-local-id fid (ci:make-local-key name id) name)]
    [(and (c:hname? key))
     (let ([k (c:hname-id key)])
       (if (c:key? k)
           (ci:make-local-id
            fid
            (ci:make-local-key (c:key-name k) (c:key-id k))
            (c:key-name k))
           #f))]
    [(and (pair? key) (eq? (car key) 'key) (= 3 (length key)))
     (ci:make-local-id fid
                       (ci:make-local-key (cadr key) (caddr key))
                       (cadr key))]
    [else #f]))

(define (local-id->legacy-key lid)
  (if (ci:local-id? lid)
      (let ([k (ci:local-id-key lid)])
        (list 'local-ref (ci:local-key-name k) (ci:local-key-id k)))
      lid))

(define (legacy-key->core-ref key fid [space 'value])
  (cond
    [(or (ci:symbol-id? key) (ci:local-id? key)) key]
    [(and (pair? key) (eq? (car key) 'local-ref))
     (or (legacy-local-ref->local-id key fid)
         (ci:make-local-id fid (ci:make-local-key 'anonymous 0) 'anonymous))]
    [(and (pair? key) (eq? (car key) 'module-ref))
     (legacy-module-ref->symbol-id key space)]
    [(ci:symbol-id? key) key]
    [else
     (if (ci:local-id? key)
         key
         (legacy-module-ref->symbol-id key space))]))

(define (core-ref->legacy-key ref)
  (cond
    [(ci:symbol-id? ref) (symbol-id->legacy-key ref)]
    [(ci:local-id? ref) (local-id->legacy-key ref)]
    [(cdecl:symbol-ref? ref) (symbol-id->legacy-key (cdecl:symbol-ref-symbol-id ref))]
    [(and (pair? ref) (memq (car ref) '(module-ref local-ref))) ref]
    [else ref]))

(define (core-ref->symbol-id ref)
  (cond
    [(ci:symbol-id? ref) ref]
    [(cdecl:symbol-ref? ref) (cdecl:symbol-ref-symbol-id ref)]
    [else #f]))

(define (legacy-key->symbol-id key [space 'value])
  (cond
    [(ci:symbol-id? key) key]
    [(and (pair? key) (eq? (car key) 'module-ref))
     (legacy-module-ref->symbol-id key space)]
    [(and (pair? key) (eq? (car key) 'local-ref))
     ;; A local key has no module identity; synthesize a module-local id only
     ;; when called in a module context elsewhere.  For declaration keys this
     ;; case is not expected.
     (legacy-module-ref->symbol-id (list 'module-ref '<local> 'runtime (cadr key))
                                   space)]
    [(symbol? key) (legacy-module-ref->symbol-id key space)]
    [else (legacy-module-ref->symbol-id key space)]))

(define (symbol-id->type-id sid [name #f])
  (define nm (or name
                 (let ([d (ci:symbol-id-defined-sym sid)])
                   (if (symbol? d) d (string->symbol (format "~a" d))))))
  (ci:make-type-id 'nominal sid nm))

(define (legacy-type-key->type-id key [name #f])
  (cond
    [(ci:type-id? key) key]
    [(ci:symbol-id? key) (symbol-id->type-id key name)]
    [else
     (define sid (legacy-key->symbol-id key 'type))
     (symbol-id->type-id sid name)]))

(define (type-id->legacy-key tid)
  (symbol-id->legacy-key (ci:type-id-symbol-id tid)))

(define (legacy-key->function-id module-id key)
  (ci:make-function-id module-id (legacy-key->symbol-id key 'value)))

(define (legacy-key->global-id module-id key)
  (ci:make-global-id module-id (legacy-key->symbol-id key 'value)))

(define (symbol-id->function-id module-id sid)
  (ci:make-function-id module-id sid))

(define (symbol-id->global-id module-id sid)
  (ci:make-global-id module-id sid))

(define (function-id->legacy-key fid)
  (symbol-id->legacy-key (ci:function-id-symbol fid)))

(define (global-id->legacy-key gid)
  (symbol-id->legacy-key (ci:global-id-symbol gid)))

(define (function-id-name fid)
  (let ([s (ci:symbol-id-defined-sym (ci:function-id-symbol fid))])
    (if (symbol? s) s (string->symbol (format "~a" s)))))

(define (legacy-label->core-label l)
  (cond
    [(ci:label? l) l]
    [(list? l) (ci:make-label l)]
    [(symbol? l) (ci:make-label (list l))]
    [(string? l) (ci:make-label (list l))]
    [(exact-integer? l) (ci:make-label (list l))]
    [else (ci:make-label (list l))]))

(define (core-label->legacy-label l)
  (cond
    [(ci:label? l)
     (define chain (ci:label->chain l))
     (cond
       [(null? chain) '()]
       [(null? (cdr chain)) (car chain)]
       [else chain])]
    [else l]))

;; ---------------------------------------------------------------------------
;; field keys / field ids

(define (legacy-field-key->field-key fk)
  (cond
    [(ci:field-key? fk) fk]
    [(and (pair? fk) (eq? (car fk) 'field) (= 3 (length fk)))
     (ci:make-field-key (cadr fk) (caddr fk))]
    [(ci:field-id? fk)
     (ci:field-id-key fk)]
    [(and (ci:local-id? fk))
     (ci:make-field-key (ci:local-id-name fk) '())]
    [(symbol? fk) (ci:make-field-key fk '())]
    [else (ci:make-field-key (if (symbol? fk) fk '<unknown>) '())]))

(define (field-key->legacy-field-key fk)
  (cond
    [(ci:field-key? fk)
     (list 'field (ci:field-key-name fk) (ci:field-key-scope-ids fk))]
    [(ci:field-id? fk)
     (field-key->legacy-field-key (ci:field-id-key fk))]
    [(and (pair? fk) (eq? (car fk) 'field)) fk]
    [else fk]))

(define (legacy-field-key->field-id struct-type-id fk)
  (ci:make-field-id struct-type-id (legacy-field-key->field-key fk)))

(define (field-id->legacy-field-key fid)
  (field-key->legacy-field-key (ci:field-id-key fid)))

;; ---------------------------------------------------------------------------
;; types

(define (legacy-type->language-type t)
  (cond
    [(not t) #f]
    [(type-var? t) t]
    [(ct:type? t) t]
    [(symbol? t)
     (cond
       [(ct:builtin-type-lookup t) => values]
       [(eq? t 'bytevector) ct:bytes-type]
       [(eq? t 'char) ct:char-type]
       [(eq? t 'string) ct:string-type]
       [(eq? t 'bytes) ct:bytes-type]
       [(eq? t 'bool) ct:bool-type]
       [(eq? t 'void) ct:void-type]
       [(eq? t 'never) ct:never-type]
       [(eq? t 'addr) ct:addr-type]
       [(eq? t 'val) ct:val-type]
       [else (ci:make-symbol-id (ci:module-id '<unknown> 'rt) 'type 'runtime t)])]
    [(pair? t)
     (case (car t)
       [(bnum)
        (ct:make-bnum-type (cadr t) (and (caddr t) #t))]
       [(ivar)
        (type-var (cadr t))]
       [(ptr)
        (ct:make-ptr-type (legacy-type->language-type (cadr t)))]
       [(lambda-ptr)
        (ct:make-lambda-ptr-type
         (for/list ([p (in-list (cadr t))])
           (legacy-type->language-type p))
         (legacy-type->language-type (caddr t)))]
       [(struct)
        (ct:make-struct-type (legacy-type-key->type-id (cadr t)))]
       [(array)
        (ct:make-array-type (legacy-type->language-type (cadr t)) (caddr t))]
       [(vector)
        (ct:make-vector-type (legacy-type->language-type (cadr t)) (caddr t))]
       [else
        (if (ct:builtin-type-lookup (car t))
            (ct:builtin-type-lookup (car t))
            (ct:make-ptr-type (legacy-type->language-type (cadr t))))])]
    [else t]))

(define (language-type->legacy-type t)
  (cond
    [(not t) #f]
    [(type-var? t) (list 'ivar (type-var-id t))]
    [(ct:bnum-type? t)
     (list 'bnum (ct:bnum-type-width t) (and (ct:bnum-type-signed? t) #t))]
    [(ct:builtin-type? t)
     (define n (ct:builtin-type-name t))
     (if (eq? n 'bytevector) 'bytes n)]
    [(ct:ptr-type? t)
     (list 'ptr (language-type->legacy-type (ct:ptr-type-pointee t)))]
    [(ct:lambda-ptr-type? t)
     (list 'lambda-ptr
           (for/list ([p (in-list (ct:lambda-ptr-type-params t))])
             (language-type->legacy-type p))
           (language-type->legacy-type (ct:lambda-ptr-type-ret t)))]
    [(ct:struct-type? t)
     (list 'struct (type-id->legacy-key (ct:struct-type-type-id t)))]
    [(ct:array-type? t)
     (list 'array
           (language-type->legacy-type (ct:array-type-elem t))
           (ct:array-type-n t))]
    [(ct:vector-type? t)
     (list 'vector
           (language-type->legacy-type (ct:vector-type-elem t))
           (ct:vector-type-n t))]
    [else t]))

(define (legacy-lower-type->core-type t)
  (cond
    [(not t) #f]
    [(ct:core-type? t) t]
    [(symbol? t)
     (case t
       [(bool void never addr val) (ct:make-core-type t '())]
       [(char) (ct:make-core-type 'bnum (list 32 #f))]
       [(string bytes) (ct:make-core-type 'ptr (list (ct:make-core-type 'bnum (list 8 #f))))]
       [else
        (cond
          [(ct:builtin-type-lookup t)
           (ct:type->core-type (ct:builtin-type-lookup t))]
          [else (ct:make-core-type t '())])])]
    [(pair? t)
     (case (car t)
       [(bnum)
        (ct:make-core-type 'bnum (list (cadr t) (and (caddr t) #t)))]
       [(ptr)
        (ct:make-core-type 'ptr
                           (list (legacy-lower-type->core-type (cadr t))))]
       [(lambda-ptr)
        (ct:make-core-type
         'lambda-ptr
         (list (for/list ([p (in-list (cadr t))])
                 (legacy-lower-type->core-type p))
               (legacy-lower-type->core-type (caddr t))))]
       [(struct)
        (define tid (legacy-type-key->type-id (cadr t)))
        (define size (and (>= (length t) 3) (caddr t)))
        (define align (and (>= (length t) 4) (cadddr t)))
        (ct:make-core-type 'struct (list tid size align))]
       [(array vector)
        (ct:make-core-type 'array
                           (list (legacy-lower-type->core-type (cadr t))
                                 (caddr t)))]
       [else (ct:make-core-type (car t) (cdr t))])]
    [else t]))

(define (core-type->legacy-lower-type t)
  (cond
    [(not t) #f]
    [(ct:core-type? t)
     (define kind (ct:core-type-kind t))
     (define fields (ct:core-type-fields t))
     (define (fld i [default #f])
       (if (< i (length fields)) (list-ref fields i) default))
     (case kind
       [(bnum)
        (list 'bnum (fld 0 64) (and (fld 1 #f) #t))]
       [(bool void never addr val) kind]
       [(char) '(bnum 32 #f)]
       [(string bytes) '(ptr (bnum 8 #f))]
       [(ptr) (list 'ptr (core-type->legacy-lower-type (fld 0 '(bnum 8 #f))))]
       [(lambda-ptr)
        (list 'lambda-ptr
              (for/list ([p (in-list (fld 0 '()))])
                (core-type->legacy-lower-type p))
              (core-type->legacy-lower-type (fld 1 'void)))]
       [(struct)
        (define tid (fld 0 #f))
        (define key (if (ci:type-id? tid) (type-id->legacy-key tid) tid))
        (define size (fld 1 #f))
        (define align (fld 2 #f))
        (if size
            (list 'struct key size align)
            (list 'struct key))]
       [(array vector)
        (list 'array
              (core-type->legacy-lower-type (fld 0 '(bnum 8 #f)))
              (fld 1 0))]
       [else (list kind fields)])]
    [else t]))

;; legacy lower types are the source-level-ish type s-exp after type projection
(define (legacy-lower-type? t)
  (or (and (symbol? t)
           (memq t '(bool void never addr val char string bytes b8 b16 b32
                     b64 s8 s16 s32 s64)))
      (and (pair? t)
           (memq (car t) '(bnum ptr lambda-ptr struct array vector)))))

;; ---------------------------------------------------------------------------
;; legacy literal <-> core literal datum

(define (legacy-literal-datum->core d)
  (cond
    [(and (pair? d) (eq? (car d) 'char) (= 2 (length d)))
     (cast:make-char-value (cadr d))]
    [(and (pair? d) (eq? (car d) 'string))
     (cast:make-string-value (list->bytes (cdr d)))]
    [(and (pair? d) (eq? (car d) 'bytes))
     (cast:make-bytes-value (list->bytes (cdr d)))]
    [(and (pair? d) (eq? (car d) 'layout-ref) (= 3 (length d)))
     (cast:make-layout-ref-value (cadr d) (caddr d))]
    [(or (boolean? d) (exact-integer? d)) d]
    [(bytes? d) (cast:make-bytes-value d)]
    [else d]))

(define (core-literal-datum->legacy d)
  (cond
    [(cast:char-value? d) (list 'char (cast:char-value-codepoint d))]
    [(cast:string-value? d)
     (cons 'string (bytes->list (cast:string-value-bytes d)))]
    [(cast:bytes-value? d)
     (cons 'bytes (bytes->list (cast:bytes-value-bytes d)))]
    [(cast:layout-ref-value? d)
     (list 'layout-ref (cast:layout-ref-value-name d)
           (cast:layout-ref-value-kind d))]
    [(bytes? d) (cons 'bytes (bytes->list d))]
    [else d]))

(define (legacy-const-datum->core d)
  (legacy-literal-datum->core d))

(define (core-const-datum->legacy d)
  (core-literal-datum->legacy d))

;; ---------------------------------------------------------------------------
;; field resolver helper

(define (apply-field-resolver resolver struct-type-id legacy-fk)
  (define key (legacy-field-key->field-key legacy-fk))
  (define from-resolver
    (cond
      [(not resolver) #f]
      [(procedure? resolver)
       (or (resolver legacy-fk)
           (resolver key)
           (resolver (field-key->legacy-field-key key)))]
      [(hash? resolver)
       (or (hash-ref resolver legacy-fk #f)
           (hash-ref resolver key #f)
           (hash-ref resolver (field-key->legacy-field-key key) #f))]
      [else #f]))
  (cond
    [(ci:field-id? from-resolver)
     (if (and struct-type-id
              (not (ci:field-id-struct-type-id from-resolver)))
         (ci:make-field-id struct-type-id (ci:field-id-key from-resolver))
         from-resolver)]
    [(ci:field-key? from-resolver)
     (ci:make-field-id struct-type-id from-resolver)]
    [else
     (ci:make-field-id struct-type-id key)]))

(define (field-resolver-from-declarations decls)
  (define h (make-hash))
  (for ([sd (in-list (old:rt-declarations-structs decls))])
    (define key (old:struct-decl-key sd))
    (define tid (legacy-type-key->type-id key))
    (for ([fld (in-list (old:struct-decl-fields sd))])
      (define fk (car fld))
      (define fid (legacy-field-key->field-id tid fk))
      (hash-set! h fk fid)
      (hash-set! h (legacy-field-key->field-key fk) fid)))
  h)

(define (label-map-from-declarations decls)
  ;; Returns values: legacy-label -> symbol-id, symbol-id-key -> legacy-label.
  (define label->sid (make-hash))
  (define sid->label (make-hash))
  (for ([fd (in-list (old:rt-declarations-funs decls))])
    (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
    (define label (old:fun-decl-label fd))
    (hash-set! label->sid label sid)
    (hash-set! sid->label sid label))
  (values label->sid sid->label))

(define (lookup-label-symbol-id label->sid label)
  (cond
    [(procedure? label->sid) (or (label->sid label) #f)]
    [(hash? label->sid) (hash-ref label->sid label #f)]
    [else #f]))

(define (lookup-sid-label sid->label sid)
  (cond
    [(procedure? sid->label) (or (sid->label sid) #f)]
    [(hash? sid->label) (hash-ref sid->label sid #f)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; legacy AST -> core AST graph

(struct ast-builder
  (function-id next-ast next-place nodes places field-resolver label->symbol-id)
  #:mutable)

(define (make-ast-builder fid #:field-resolver [fr #f]
                           #:label->symbol-id [l2s #f])
  (ast-builder fid 0 0 (make-hash) (make-hash) fr l2s))

(define (alloc-ast-id! b)
  (define i (ast-builder-next-ast b))
  (set-ast-builder-next-ast! b (add1 i))
  (ci:make-ast-id (ast-builder-function-id b) i))

(define (alloc-place-id! b)
  (define i (ast-builder-next-place b))
  (set-ast-builder-next-place! b (add1 i))
  (ci:make-place-id (ast-builder-function-id b) i))

(define (finish-ast-builder b)
  (values (make-immutable-hash (hash->list (ast-builder-nodes b)))
          (make-immutable-hash (hash->list (ast-builder-places b)))))

(define (legacy-struct-type-id t)
  (cond
    [(ct:struct-type? t) (ct:struct-type-type-id t)]
    [(and (pair? t) (eq? (car t) 'struct) (>= (length t) 2))
     (legacy-type-key->type-id (cadr t))]
    [(ci:type-id? t) t]
    [else #f]))

(define (legacy-base-place-struct-type-id base)
  (define t (and (old:place? base) (old:place-type base)))
  (define lt (and t (legacy-type->language-type t)))
  (and (ct:struct-type? lt) (ct:struct-type-type-id lt)))

(define (legacy-expr->core! b e)
  (define tag (old:ast-tag e))
  (define loc (legacy-src->core-srcloc (old:ast-src e)))
  (define origin (and loc (ci:source-origin loc)))
  (define type (legacy-type->language-type (old:ast-type e)))
  (define id (alloc-ast-id! b))
  (define fid (ast-builder-function-id b))
  (define (conv x) (legacy-expr->core! b x))
  (define (conv-place p) (legacy-place->core! b p))
  (define (conv-ids xs) (for/list ([x (in-list xs)]) (conv x)))
  (define payload
    (case tag
      [(literal)
       (cast:make-literal-ast
        (legacy-literal-datum->core (old:ast-ref e 0)))]
      [(var)
       (cast:make-var-ast
        (legacy-key->core-ref (old:ast-ref e 0) fid 'value))]
      [(set)
       (cast:make-set-ast (conv-place (old:ast-ref e 0))
                          (conv (old:ast-ref e 1)))]
      [(if)
       (cast:make-if-ast (conv (old:ast-ref e 0))
                         (conv (old:ast-ref e 1))
                         (conv (old:ast-ref e 2)))]
      [(when)
       (cast:make-when-ast (conv (old:ast-ref e 0))
                           (conv (old:ast-ref e 1)))]
      [(while)
       (cast:make-while-ast (conv (old:ast-ref e 0))
                            (conv (old:ast-ref e 1)))]
      [(return)
       (cast:make-return-ast
        (let ([v (old:ast-ref e 0)]) (and v (conv v))))]
      [(block)
       (cast:make-block-ast (conv-ids (old:ast-ref e 0)))]
      [(let)
       (define bindings
         (for/list ([bf (in-list (old:ast-ref e 0))])
           (cast:make-let-binding
            (legacy-key->core-ref (old:binding-key bf) fid 'value)
            (legacy-type->language-type (old:binding-type bf))
            (conv (old:binding-init bf))
            (legacy-src->core-srcloc (old:binding-src bf)))))
       (cast:make-let-ast bindings (conv (old:ast-ref e 1)))]
      [(call)
       (define target (old:ast-ref e 0))
       (define callee
         (cond
           [(and (pair? target) (memq (car target) '(module-ref local-ref)))
            (legacy-key->core-ref target fid 'value)]
           [(ci:symbol-id? target) target]
           [(ci:local-id? target) target]
           [else
            (or (lookup-label-symbol-id (ast-builder-label->symbol-id b) target)
                (legacy-module-ref->symbol-id target 'value))]))
       (cast:make-call-ast callee (conv-ids (old:ast-ref e 1)))]
      [(call-ptr)
       (cast:make-call-ptr-ast (conv (old:ast-ref e 0))
                               (conv-ids (old:ast-ref e 1)))]
      [(lambda-ptr)
       (define target (old:ast-ref e 0))
       (define sid
         (cond
           [(ci:symbol-id? target) target]
           [(ci:local-id? target) target]
           [(and (pair? target) (memq (car target) '(module-ref local-ref)))
            (legacy-key->core-ref target fid 'value)]
           [(symbol? target) (legacy-module-ref->symbol-id target 'value)]
           [else
            (or (lookup-label-symbol-id (ast-builder-label->symbol-id b) target)
                (legacy-module-ref->symbol-id target 'value))]))
       (cast:make-lambda-ptr-ast sid)]
      [(prim)
       (define name (old:ast-ref e 0))
       (define operands
         (for/list ([r (in-list (old:ast-ref e 1))])
           (cond
             [(old:ast? r) (cast:make-prim-expr-operand (conv r))]
             [(old:prim-type? r)
              (cast:make-prim-type-operand
               (legacy-type->language-type (old:prim-type-value r)))]
             [(old:prim-field? r)
              (cast:make-prim-field-operand
               (legacy-field-key->field-key (old:prim-field-value r)))]
             [else (cast:make-prim-expr-operand (conv r))])))
       (cast:make-prim-ast name operands)]
      [(define-var)
       (cast:make-define-var-ast
        (legacy-key->core-ref (old:ast-define-var-key e) fid 'value)
        (legacy-type->language-type (old:ast-define-var-btype e))
        (let ([init (old:ast-define-var-init e)]) (and init (conv init))))]
      [(asm)
       (define binds
         (for/list ([bf (in-list (old:ast-asm-bind e))])
           (define name (car bf))
           (define mode (cadr bf))
           (define key (caddr bf))
           (define btype (cadddr bf))
           (cast:make-asm-binding
            name mode
            (and key (legacy-key->core-ref key fid 'value))
            (legacy-type->language-type btype)
            loc)))
       (define fixed (old:ast-asm-fixed e))
       (define effects (old:ast-asm-effects e))
       (define instrs
         (for/list ([ins (in-list (old:ast-asm-instrs e))])
           (list (car ins) (legacy-src->core-srcloc (cadr ins)))))
       (cast:make-asm-ast binds fixed effects instrs)]
      [(vector-literal)
       (cast:make-vector-ast
        (legacy-type->language-type (old:ast-vector-literal-elem-type e))
        (conv-ids (old:ast-vector-literal-elems e)))]
      [(make)
       (define st (legacy-type->language-type (old:ast-make-struct-type e)))
       (define tid (legacy-struct-type-id st))
       (define fr (ast-builder-field-resolver b))
       (define fields
         (for/list ([entry (in-list (old:ast-make-fields e))])
           (cons (apply-field-resolver fr tid (car entry))
                 (conv (cdr entry)))))
       (cast:make-make-ast tid fields)]
      [(zero)
       (cast:make-zero-ast
        (legacy-type->language-type (old:ast-zero-target-type e)))]
      [(array-of)
       (cast:make-array-ast
        (legacy-type->language-type (old:ast-array-of-elem-type e))
        (conv-ids (old:ast-array-of-elems e)))]
      [(addr-of)
       (cast:make-addr-of-ast (conv-place (old:ast-addr-of-place e)))]
      [(read)
       (cast:make-read-ast (conv-place (old:ast-read-place e)))]
      [else
       (cast:make-block-ast '())]))
  (hash-set! (ast-builder-nodes b) id
             (cast:make-ast-node id tag loc origin type payload))
  id)

(define (legacy-place->core! b p)
  (define tag (old:place-tag p))
  (define loc (legacy-src->core-srcloc (old:place-src p)))
  (define origin (and loc (ci:source-origin loc)))
  (define type (legacy-type->language-type (old:place-type p)))
  (define id (alloc-place-id! b))
  (define fid (ast-builder-function-id b))
  (define (conv x) (legacy-expr->core! b x))
  (define (conv-place base) (legacy-place->core! b base))
  (define payload
    (case tag
      [(var)
       (cast:make-place-var
        (legacy-key->core-ref (old:place-ref p 0) fid 'value))]
      [(field)
       (define base (old:place-ref p 0))
       (define fk (old:place-ref p 1))
       (define base-tid (legacy-base-place-struct-type-id base))
       (define field-id
         (apply-field-resolver (ast-builder-field-resolver b) base-tid fk))
       (cast:make-place-field (conv-place base) field-id)]
      [(index)
       (cast:make-place-index (conv-place (old:place-ref p 0))
                              (conv (old:place-ref p 1)))]
      [(deref)
       (cast:make-place-deref (conv (old:place-ref p 0))
                              (legacy-type->language-type (old:place-deref-explicit p)))]
      [else (cast:make-place-var #f)]))
  (hash-set! (ast-builder-places b) id
             (cast:make-place-node id tag loc origin type payload))
  id)

(define (legacy-typed-fun->core-function-ast ltf fid
                                             #:field-resolver [fr #f]
                                             #:label->symbol-id [l2s #f])
  (define b (make-ast-builder fid #:field-resolver fr #:label->symbol-id l2s))
  (define body-id (legacy-expr->core! b (old:typed-fun-body ltf)))
  (define-values (nodes places) (finish-ast-builder b))
  (define formals
    (for/list ([fm (in-list (old:typed-fun-formals ltf))] [i (in-naturals)])
      (define key (old:typed-formal-key fm))
      (define lid (legacy-local-ref->local-id key fid))
      (define lid* (or lid
                       (ci:make-local-id fid
                                         (ci:make-local-key
                                          (old:typed-formal-name fm) i)
                                         (old:typed-formal-name fm))))
      (cdecl:make-formal-param
       i lid*
       (legacy-type->language-type (old:typed-formal-type fm))
       (old:typed-formal-name fm)
       #f)))
  (define loc (legacy-src->core-srcloc (old:typed-fun-src ltf)))
  (cast:make-function-ast
   fid
   formals
   (legacy-type->language-type (old:typed-fun-ret ltf))
   body-id
   nodes
   places
   loc
   (and loc (ci:source-origin loc))))

(define (legacy-init->core-raw-init module-id global-id legacy-global-type init-ast
                                    #:field-resolver [fr #f]
                                    #:label->symbol-id [l2s #f])
  (if (not init-ast)
      (cast:make-raw-init-ast global-id #f)
      (let* ([sid (ci:global-id-symbol global-id)]
             [init-fid
              (ci:make-function-id
               module-id
               (ci:make-symbol-id
                module-id 'value 'runtime
                (string->symbol
                 (format "#%global-init:~a"
                         (ci:symbol-id-defined-sym sid)))))]
             [ltf (old:make-typed-fun '#%global-init '#%global-init
                                      '() legacy-global-type init-ast #f)]
             [fast (legacy-typed-fun->core-function-ast
                    ltf init-fid #:field-resolver fr #:label->symbol-id l2s)])
        (cast:make-raw-init-ast global-id fast))))

;; ---------------------------------------------------------------------------
;; core AST graph -> legacy AST

(define (resolve-call-key fast callee call-mode sid->label)
  (define sid (core-ref->symbol-id callee))
  (cond
    [(not sid) (core-ref->legacy-key callee)]
    [(eq? call-mode 'key) (symbol-id->legacy-key sid)]
    [else
     (or (lookup-sid-label sid->label sid)
         (symbol-id->legacy-key sid))]))

(define (resolve-symbol-label fast target sid->label)
  (define sid (core-ref->symbol-id target))
  (if (not sid)
      (core-ref->legacy-key target)
      (or (lookup-sid-label sid->label sid)
          (symbol-id->legacy-key sid))))

(define (core-ast-id->legacy-expr fast id call-mode sid->label)
  (define node (hash-ref (cast:function-ast-nodes fast) id))
  (define tag (cast:ast-node-tag node))
  (define src (core-srcloc->legacy-src (cast:ast-node-srcloc node)))
  (define type (language-type->legacy-type (cast:ast-node-type node)))
  (define p (cast:ast-node-payload node))
  (define (expr aid) (core-ast-id->legacy-expr fast aid call-mode sid->label))
  (define (place pid) (core-place-id->legacy-place fast pid call-mode sid->label))
  (define (exprs ids) (for/list ([aid (in-list ids)]) (expr aid)))
  (case tag
    [(literal)
     (old:ast-literal src type
                      (core-literal-datum->legacy (cast:literal-ast-datum p)))]
    [(var)
     (old:ast-var src type (core-ref->legacy-key (cast:var-ast-ref p)))]
    [(set)
     (old:ast-set src type
                  (place (cast:set-ast-place p))
                  (expr (cast:set-ast-value p)))]
    [(if)
     (old:ast-if src type
                 (expr (cast:if-ast-test p))
                 (expr (cast:if-ast-then p))
                 (expr (cast:if-ast-else p)))]
    [(when)
     (old:ast-when src type
                   (expr (cast:when-ast-test p))
                   (expr (cast:when-ast-body p)))]
    [(while)
     (old:ast-while src type
                    (expr (cast:while-ast-test p))
                    (expr (cast:while-ast-body p)))]
    [(return)
     (old:ast-return src type
                     (let ([v (cast:return-ast-value p)]) (and v (expr v))))]
    [(block)
     (old:ast-block src type (exprs (cast:block-ast-expr-ids p)))]
    [(let)
     (old:ast-let src type
                  (for/list ([bf (in-list (cast:let-ast-bindings p))])
                    (old:make-let-binding
                     (core-ref->legacy-key (cast:let-binding-local-id bf))
                     (language-type->legacy-type (cast:let-binding-type bf))
                     (expr (cast:let-binding-init bf))
                     (core-srcloc->legacy-src (cast:let-binding-srcloc bf))))
                  (expr (cast:let-ast-body p)))]
    [(call)
     (old:ast-call src type
                   (resolve-call-key fast (cast:call-ast-callee p)
                                     call-mode sid->label)
                   (exprs (cast:call-ast-arg-ids p)))]
    [(call-ptr)
     (old:ast-call-ptr src type
                       (expr (cast:call-ptr-ast-target p))
                       (exprs (cast:call-ptr-ast-arg-ids p)))]
    [(lambda-ptr)
     (old:ast-lambda-ptr src type
                         (resolve-symbol-label fast (cast:lambda-ptr-ast-target p)
                                               sid->label))]
    [(prim)
     (old:ast-prim
      src type
      (cast:prim-ast-prim-name p)
      (for/list ([o (in-list (cast:prim-ast-operands p))])
        (cond
          [(cast:prim-expr-operand? o)
           (expr (cast:prim-expr-operand-ast-id o))]
          [(cast:prim-type-operand? o)
           (old:make-prim-type
            (language-type->legacy-type (cast:prim-type-operand-type o)))]
          [(cast:prim-field-operand? o)
           (old:make-prim-field
            (field-key->legacy-field-key (cast:prim-field-operand-field-key o)))]
          [else o])))]
    [(define-var)
     (old:ast-define-var
      src
      (core-ref->legacy-key (cast:define-var-ast-local-id p))
      (language-type->legacy-type (cast:define-var-ast-type p))
      (let ([init (cast:define-var-ast-init p)]) (and init (expr init))))]
    [(asm)
     (old:ast-asm
      src type
      (for/list ([bf (in-list (cast:asm-ast-bindings p))])
        (list (cast:asm-binding-name bf)
              (cast:asm-binding-mode bf)
              (let ([r (cast:asm-binding-ref bf)])
                (and r (core-ref->legacy-key r)))
              (language-type->legacy-type (cast:asm-binding-type bf))))
      (cast:asm-ast-fixed p)
      (cast:asm-ast-effects p)
      (for/list ([ins (in-list (cast:asm-ast-instrs p))])
        (list (car ins) (core-srcloc->legacy-src (cadr ins)))))]
    [(vector-literal)
     (old:ast-vector-literal
      src type
      (language-type->legacy-type (cast:vector-ast-elem-type p))
      (exprs (cast:vector-ast-elem-ids p)))]
    [(make)
     (define tid (cast:make-ast-struct-type-id p))
     (define st (list 'struct (type-id->legacy-key tid)))
     (old:ast-make
      src type st
      (for/list ([pair (in-list (cast:make-ast-field-pairs p))])
        (cons (field-id->legacy-field-key (car pair))
              (expr (cdr pair)))))]
    [(zero)
     (old:ast-zero src type
                   (language-type->legacy-type (cast:zero-ast-target-type p)))]
    [(array-of)
     (old:ast-array-of
      src type
      (language-type->legacy-type (cast:array-ast-elem-type p))
      (exprs (cast:array-ast-elem-ids p)))]
    [(addr-of)
     (old:ast-addr-of src type (place (cast:addr-of-ast-place-id p)))]
    [(read)
     (old:ast-read src type (place (cast:read-ast-place-id p)))]
    [else (old:ast-block src type '())]))

(define (core-place-id->legacy-place fast id call-mode sid->label)
  (define node (hash-ref (cast:function-ast-places fast) id))
  (define tag (cast:place-node-tag node))
  (define src (core-srcloc->legacy-src (cast:place-node-srcloc node)))
  (define type (language-type->legacy-type (cast:place-node-type node)))
  (define p (cast:place-node-payload node))
  (define (expr aid) (core-ast-id->legacy-expr fast aid call-mode sid->label))
  (define (place pid) (core-place-id->legacy-place fast pid call-mode sid->label))
  (case tag
    [(var)
     (old:place-var src type (core-ref->legacy-key (cast:place-var-ref p)))]
    [(field)
     (old:place-field src type
                      (place (cast:place-field-base p))
                      (field-id->legacy-field-key (cast:place-field-field-id p)))]
    [(index)
     (old:place-index src type
                      (place (cast:place-index-base p))
                      (expr (cast:place-index-index p)))]
    [(deref)
     (old:place-deref src type
                      (expr (cast:place-deref-ptr p))
                      (language-type->legacy-type (cast:place-deref-explicit p)))]
    [else (old:place-var src type #f)]))

(define (core-function-ast->legacy-typed-fun fast
                                             #:label [label #f]
                                             #:name [name #f]
                                             #:call-mode [call-mode 'label]
                                             #:symbol-id->label [sid->label #f])
  (define fid (cast:function-ast-function-id fast))
  (define sid (ci:function-id-symbol fid))
  (define label* (or label
                     (lookup-sid-label sid->label sid)
                     (symbol-id->legacy-key sid)))
  (define name* (or name
                    (let ([d (ci:symbol-id-defined-sym sid)])
                      (if (symbol? d) d 'anonymous))))
  (define formals
    (for/list ([fp (in-list (cast:function-ast-formals fast))])
      (old:make-typed-formal
       (core-ref->legacy-key (cdecl:formal-param-local-id fp))
       (language-type->legacy-type (cdecl:formal-param-type fp))
       (cdecl:formal-param-name fp))))
  (define body (core-ast-id->legacy-expr fast
                                         (cast:function-ast-body fast)
                                         call-mode sid->label))
  (old:make-typed-fun
   label*
   name*
   formals
   (language-type->legacy-type (cast:function-ast-ret-type fast))
   body
   (core-srcloc->legacy-src (cast:function-ast-srcloc fast))))

(define (core-raw-init->legacy-init raw-init call-mode sid->label)
  (define fast (cast:raw-init-ast-ast raw-init))
  (and fast
       (core-ast-id->legacy-expr fast (cast:function-ast-body fast)
                                 call-mode sid->label)))

;; ---------------------------------------------------------------------------
;; declarations <-> core facets

(define (dedupe-by-key items key)
  (define seen (make-hash))
  (for/fold ([out '()]) ([x (in-list items)])
    (define k (key x))
    (if (hash-has-key? seen k)
        out
        (begin (hash-set! seen k #t) (append out (list x))))))

(define (legacy-declarations->core-bundle module-id decls
                                          #:entry-function-id [entry-fid #f])
  (define funs (old:rt-declarations-funs decls))
  (define globals (old:rt-declarations-globals decls))
  (define types (old:rt-declarations-types decls))
  (define structs (old:rt-declarations-structs decls))
  (define exports (old:rt-declarations-exports decls))
  (define imports (old:rt-declarations-imports decls))

  ;; type keys -> type-id table
  (define type-table (make-hash))
  (define type-defs
    (for/list ([td (in-list types)])
      (define key (old:type-decl-key td))
      (define name (old:type-decl-name td))
      (define sid (legacy-key->symbol-id key 'type))
      (define tid (symbol-id->type-id sid))
      (hash-set! type-table key tid)
      (hash-set! type-table sid tid)
      (ct:make-type-definition
       tid
       (legacy-type->language-type (old:type-decl-type td))
       #f #f)))

  (define (tid-for-key key)
    (cond
      [(hash-ref type-table key #f) => values]
      [(ci:type-id? key) key]
      [else (legacy-type-key->type-id key)]))

  (define fun-symbol-decls
    (for/list ([fd (in-list funs)])
      (define key (old:fun-decl-key fd))
      (define sid (legacy-key->symbol-id key 'value))
      (define payload
        (cdecl:make-fun-decl
         sid
         (legacy-label->core-label (old:fun-decl-label fd))
         (legacy-type->language-type (old:fun-decl-ret fd))
         (for/list ([t (in-list (old:fun-decl-param-types fd))])
           (legacy-type->language-type t))
         #f #f))
      (cdecl:make-symbol-declaration
       sid
       (let ([d (ci:symbol-id-defined-sym sid)])
         (if (symbol? d) d 'anonymous))
       'function #f #f payload)))

  (define global-symbol-decls
    (for/list ([gd (in-list globals)])
      (define key (old:global-decl-key gd))
      (define sid (legacy-key->symbol-id key 'value))
      (define payload
        (cdecl:make-global-decl
         sid
         (legacy-label->core-label (old:global-decl-label gd))
         (legacy-type->language-type (old:global-decl-type gd))
         #f #f))
      (cdecl:make-symbol-declaration
       sid
       (let ([d (ci:symbol-id-defined-sym sid)])
         (if (symbol? d) d 'anonymous))
       'global #f #f payload)))

  (define type-symbol-decls
    (for/list ([td (in-list types)])
      (define key (old:type-decl-key td))
      (define sid (legacy-key->symbol-id key 'type))
      (define tid (symbol-id->type-id sid))
      (define payload (cdecl:make-type-decl sid tid #f #f))
      (cdecl:make-symbol-declaration
       sid
       (old:type-decl-name td)
       'type #f #f payload)))

  (define symbol-decls
    (dedupe-by-key
     (append fun-symbol-decls global-symbol-decls type-symbol-decls)
     cdecl:symbol-declaration-id))

  (define declaration-index
    (cm:make-declaration-index
     module-id
     (map cdecl:symbol-declaration-id symbol-decls)
     (map cdecl:symbol-declaration-id fun-symbol-decls)
     (map cdecl:symbol-declaration-id global-symbol-decls)
     (map (lambda (sd)
            (let ([p (cdecl:symbol-declaration-payload sd)])
              (cdecl:type-decl-type-id p)))
          type-symbol-decls)
     '()))

  (define struct-decls
    (for/list ([sd (in-list structs)])
      (define key (old:struct-decl-key sd))
      (define tid (tid-for-key key))
      (define fields
        (for/list ([fld (in-list (old:struct-decl-fields sd))])
          (define fk (car fld))
          (define off (cadr fld))
          (define ft (caddr fld))
          (ct:make-struct-field
           (legacy-field-key->field-id tid fk)
           (legacy-type->language-type ft)
           off
           #f #f)))
      (ct:make-struct-decl
       tid
       (old:struct-decl-size sd)
       (old:struct-decl-align sd)
       fields #f #f)))

  ;; put struct-decls into declaration-index via struct-copy
  (set! declaration-index
        (struct-copy cm:declaration-index declaration-index
                     [structs struct-decls]))

  (define core-exports
    (for/list ([ex (in-list exports)])
      (define name (old:export-decl-name ex))
      (define space (old:export-decl-space ex))
      (define key (old:export-decl-key ex))
      (define sid (legacy-key->symbol-id key space))
      (cm:make-export-decl name space sid #f)))

  (define core-imports
    (for/list ([im (in-list imports)])
      (define local-name (old:import-decl-name im))
      (define space (old:import-decl-space im))
      (define key (old:import-decl-key im))
      (define sid (legacy-key->symbol-id key space))
      (define smod (ci:symbol-id-module sid))
      (define export-name
        (let ([d (ci:symbol-id-defined-sym sid)])
          (if (symbol? d) d local-name)))
      (cm:make-import-decl local-name space sid smod export-name #f #f)))

  ;; language binding entries: local declarations then import aliases
  (define (local-sid? sid)
    (ci:module-id=? (ci:symbol-id-module sid) module-id))
  (define local-fun-entries
    (for/list ([sd (in-list fun-symbol-decls)]
               #:when (local-sid? (cdecl:symbol-declaration-id sd)))
      (define sid (cdecl:symbol-declaration-id sd))
      (language-binding-entry
       (cdecl:symbol-declaration-name sd) 'value sid 'function #f #f)))
  (define local-global-entries
    (for/list ([sd (in-list global-symbol-decls)]
               #:when (local-sid? (cdecl:symbol-declaration-id sd)))
      (define sid (cdecl:symbol-declaration-id sd))
      (language-binding-entry
       (cdecl:symbol-declaration-name sd) 'value sid 'global #f #f)))
  (define local-type-entries
    (for/list ([sd (in-list type-symbol-decls)]
               #:when (local-sid? (cdecl:symbol-declaration-id sd)))
      (define sid (cdecl:symbol-declaration-id sd))
      (language-binding-entry
       (cdecl:symbol-declaration-name sd) 'type sid 'type #f #f)))
  (define import-entries
    (for/list ([im (in-list core-imports)])
      (language-binding-entry
       (cm:import-decl-local-name im)
       (cm:import-decl-space im)
       (cm:import-decl-symbol-id im)
       'import
       (cm:import-decl-srcloc im)
       (cm:import-decl-origin im))))
  (define language-index
    (cm:make-language-binding-index
     module-id
     (append local-fun-entries local-global-entries local-type-entries
             import-entries)))

  (declarations-bundle declaration-index symbol-decls type-defs struct-decls
                       core-exports core-imports language-index))

(define (legacy-declarations-from-store store module-id)
  (define index (ci:store-get store module-id 'module/declarations))
  (and index
       (let* ([path (ci:module-id-path module-id)]
              [funs
               (for/list ([sid (in-list (cm:declaration-index-funs index))])
                 (define sd (ci:store-get store sid 'symbol/declaration))
                 (define fd (cdecl:symbol-declaration-payload sd))
                 (old:make-fun-decl
                  (symbol-id->legacy-key sid)
                  (core-label->legacy-label (cdecl:fun-decl-label fd))
                  (language-type->legacy-type (cdecl:fun-decl-ret-type fd))
                  (for/list ([t (in-list (cdecl:fun-decl-param-types fd))])
                    (language-type->legacy-type t))))]
              [globals
               (for/list ([sid (in-list (cm:declaration-index-globals index))])
                 (define sd (ci:store-get store sid 'symbol/declaration))
                 (define gd (cdecl:symbol-declaration-payload sd))
                 (old:make-global-decl
                  (symbol-id->legacy-key sid)
                  (core-label->legacy-label (cdecl:global-decl-label gd))
                  (language-type->legacy-type (cdecl:global-decl-type gd))))]
              [types
               (for/list ([tid (in-list (cm:declaration-index-types index))])
                 (define sid (ci:type-id-symbol-id tid))
                 (define sd (ci:store-get store sid 'symbol/declaration))
                 (define td (cdecl:symbol-declaration-payload sd))
                 (define def (ci:store-get store tid 'type/definition))
                 (old:make-type-decl
                  (symbol-id->legacy-key sid)
                  (cdecl:symbol-declaration-name sd)
                  (language-type->legacy-type (ct:type-definition-type def))))]
              [structs
               (for/list ([sd (in-list (cm:declaration-index-structs index))])
                 (define key (type-id->legacy-key (ct:struct-decl-type-id sd)))
                 (define fields
                   (for/list ([fld (in-list (ct:struct-decl-fields sd))])
                     (list (field-id->legacy-field-key (ct:struct-field-id fld))
                           (ct:struct-field-offset fld)
                           (language-type->legacy-type
                            (ct:struct-field-type fld)))))
                 (old:make-struct-decl key
                                       (ct:struct-decl-size sd)
                                       (ct:struct-decl-align sd)
                                       fields))]
              [exports
               (for/list ([ex (in-list (or (ci:store-get store module-id 'module/exports) '()))])
                 (old:make-export-decl
                  (cm:export-decl-name ex)
                  (cm:export-decl-space ex)
                  (symbol-id->legacy-key (cm:export-decl-symbol-id ex))))]
              [imports
               (for/list ([im (in-list (or (ci:store-get store module-id 'module/imports) '()))])
                 (old:make-import-decl
                  (cm:import-decl-local-name im)
                  (cm:import-decl-space im)
                  (symbol-id->legacy-key (cm:import-decl-symbol-id im))))])
         (old:make-rt-declarations path funs globals structs types exports imports))))

;; ---------------------------------------------------------------------------
;; module <-> core typed AST facets from/to store

(define (local-symbol-id-for-module? module-id sid)
  (ci:module-id=? (ci:symbol-id-module sid) module-id))

(define (local-fun-decls decls module-id)
  (filter (lambda (fd)
            (local-symbol-id-for-module?
             module-id
             (legacy-key->symbol-id (old:fun-decl-key fd) 'value)))
          (old:rt-declarations-funs decls)))

(define (local-global-decls decls module-id)
  (filter (lambda (gd)
            (local-symbol-id-for-module?
             module-id
             (legacy-key->symbol-id (old:global-decl-key gd) 'value)))
          (old:rt-declarations-globals decls)))

(define (function-ast-facet-name stage)
  (case stage
    [(raw) 'function/raw-ast]
    [(typed) 'function/typed-ast]
    [(optimized) 'function/optimized-ast]
    [else 'function/optimized-ast]))

(define (function-facet-ast value)
  (cond
    [(cast:raw-function-ast? value) (cast:raw-function-ast-ast value)]
    [(cast:typed-function-ast? value) (cast:typed-function-ast-ast value)]
    [(cast:optimized-function-ast? value) (cast:optimized-function-ast-ast value)]
    [(cast:function-ast? value) value]
    [else #f]))

(define (legacy-module-from-store store module-id decls stage)
  (define store* store)
  (define facet (function-ast-facet-name stage))
  (define-values (label->sid sid->label) (label-map-from-declarations decls))
  (define call-mode (if (eq? stage 'raw) 'key 'label))
  (define funs
    (for/list ([fd (in-list (local-fun-decls decls module-id))])
      (define key (old:fun-decl-key fd))
      (define sid (legacy-key->symbol-id key 'value))
      (define fid (ci:make-function-id module-id sid))
      (define value (ci:store-get store* fid facet))
      (define fast (and value (function-facet-ast value)))
      (unless fast
        (error 'legacy-module-from-store
               "missing ~a facet for ~s" facet (ci:function-id->datum fid)))
      (core-function-ast->legacy-typed-fun
       fast
       #:label (old:fun-decl-label fd)
       #:name (let ([d (ci:symbol-id-defined-sym sid)])
                (if (symbol? d) d 'anonymous))
       #:call-mode call-mode
       #:symbol-id->label sid->label)))
  (define globals
    (for/list ([gd (in-list (local-global-decls decls module-id))])
      (define key (old:global-decl-key gd))
      (define sid (legacy-key->symbol-id key 'value))
      (define gid (ci:make-global-id module-id sid))
      (define raw-init (ci:store-get store* gid 'global/raw-init))
      (define init
        (and raw-init
             (core-raw-init->legacy-init raw-init call-mode sid->label)))
      (old:make-rt-global key
                          (old:global-decl-label gd)
                          (old:global-decl-type gd)
                          init)))
  (old:make-rt-module (ci:module-id-path module-id) globals funs))

;; ---------------------------------------------------------------------------
;; storage plan <-> core storage

(define (legacy-plan-ref->core ref fid)
  (cond
    [(eq? ref 'sret) 'sret]
    [(ci:local-id? ref) ref]
    [(ci:symbol-id? ref) ref]
    [(and (pair? ref) (memq (car ref) '(local-ref module-ref)))
     (legacy-key->core-ref ref fid 'value)]
    [(and (pair? ref) (eq? (car ref) 'key))
     (legacy-key->core-ref (list 'local-ref (cadr ref) (caddr ref)) fid 'value)]
    [else ref]))

(define (core-plan-ref->legacy ref)
  (cond
    [(eq? ref 'sret) 'sret]
    [(or (ci:local-id? ref) (ci:symbol-id? ref))
     (core-ref->legacy-key ref)]
    [(and (pair? ref) (memq (car ref) '(local-ref module-ref))) ref]
    [else ref]))

(define (legacy-storage-plan->core plan fid)
  (define vregs
    (for/list ([v (in-list (old:storage-plan-vregs plan))])
      (cst:make-plan-vreg
       (old:plan-vreg-id v)
       (legacy-plan-ref->core (old:plan-vreg-key v) fid)
       (legacy-type->language-type (old:plan-vreg-type v))
       (old:plan-vreg-kind v)
       (old:plan-vreg-name v))))
  (define slots
    (for/list ([s (in-list (old:storage-plan-slots plan))])
      (cst:make-plan-slot
       (old:plan-slot-id s)
       (legacy-plan-ref->core (old:plan-slot-key s) fid)
       (old:plan-slot-kind s)
       (legacy-type->language-type (old:plan-slot-type s))
       (old:plan-slot-name s))))
  (define params
    (for/list ([p (in-list (old:storage-plan-params plan))])
      (cst:make-plan-param
       (old:plan-param-index p)
       (legacy-plan-ref->core (old:plan-param-key p) fid)
       (old:plan-param-slot p))))
  (cst:make-storage-plan vregs slots params
                         (old:storage-plan-sret plan)))

(define (core-storage-plan->legacy plan)
  (old:make-storage-plan
   (for/list ([v (in-list (cst:storage-plan-vregs plan))])
     (old:make-plan-vreg
      (cst:plan-vreg-id v)
      (core-plan-ref->legacy (cst:plan-vreg-ref v))
      (language-type->legacy-type (cst:plan-vreg-type v))
      (cst:plan-vreg-kind v)
      (cst:plan-vreg-name v)))
   (for/list ([s (in-list (cst:storage-plan-slots plan))])
     (old:make-plan-slot
      (cst:plan-slot-id s)
      (core-plan-ref->legacy (cst:plan-slot-ref s))
      (cst:plan-slot-kind s)
      (language-type->legacy-type (cst:plan-slot-type s))
      (cst:plan-slot-name s)))
   (for/list ([p (in-list (cst:storage-plan-params plan))])
     (old:make-plan-param
      (cst:plan-param-index p)
      (core-plan-ref->legacy (cst:plan-param-ref p))
      (cst:plan-param-slot-id p)))
   (cst:storage-plan-sret plan)))

(define (legacy-address-taken-keys->local-ids keys fid)
  (for/list ([k (in-list keys)]
             #:when (and (pair? k) (eq? (car k) 'local-ref)))
    (legacy-local-ref->local-id k fid)))

(define (legacy-storage-plan-module-from-store store module-id decls)
  (define sid->label (let-values ([(l2s s2l) (label-map-from-declarations decls)])
                       s2l))
  (define entries
    (for/list ([fd (in-list (local-fun-decls decls module-id))])
      (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
      (define fid (ci:make-function-id module-id sid))
      (define plan (ci:store-get store fid 'function/storage))
      (unless plan
        (error 'legacy-storage-plan-module-from-store
               "missing function/storage facet for ~s"
               (ci:function-id->datum fid)))
      (list (old:fun-decl-label fd)
            (core-storage-plan->legacy plan))))
  (old:make-storage-plan-module entries))

;; ---------------------------------------------------------------------------
;; core IR conversion (legacy core module <-> core/ir records)

(define (legacy-operand? x)
  (and (pair? x) (pair? (cdr x)) (memq (car x) '(v s g c i p))))

(define (legacy-operand->core-operand x)
  (case (car x)
    [(v) (cir:make-vreg-operand (cadr x))]
    [(s) (cir:make-slot-operand (cadr x))]
    [(g) (cir:make-global-operand (legacy-label->core-label (cadr x)))]
    [(c) (cir:make-code-operand (legacy-label->core-label (cadr x)))]
    [(i) (cir:make-imm-operand (cadr x))]
    [(p) (cir:make-preg-operand (cadr x))]
    [else #f]))

(define (core-operand->legacy-operand op)
  (cond
    [(cir:vreg-operand? op) (list 'v (cir:vreg-operand-id op))]
    [(cir:slot-operand? op) (list 's (cir:slot-operand-id op))]
    [(cir:global-operand? op)
     (list 'g (core-label->legacy-label (cir:global-operand-label op)))]
    [(cir:code-operand? op)
     (list 'c (core-label->legacy-label (cir:code-operand-label op)))]
    [(cir:imm-operand? op) (list 'i (cir:imm-operand-value op))]
    [(cir:preg-operand? op) (list 'p (cir:preg-operand-preg op))]
    [else op]))

(define (legacy-asm-instr->core-pair ins)
  (cond
    [(and (list? ins) (= 2 (length ins)))
     (list (car ins) (legacy-src->core-srcloc (cadr ins)))]
    [(and (pair? ins) (not (list? ins)))
     (list (car ins) (legacy-src->core-srcloc (cdr ins)))]
    [else (list ins #f)]))

(define (core-asm-instr-pair->legacy ins)
  (cond
    [(and (list? ins) (= 2 (length ins)))
     (list (car ins) (core-srcloc->legacy-src (cadr ins)))]
    [(and (pair? ins) (not (list? ins)))
     (list (car ins) (core-srcloc->legacy-src (cdr ins)))]
    [else (list ins #f)]))

(define (legacy-asm-field fields key)
  (cond
    [(assq key fields) => cadr]
    [else '()]))

(define (legacy-fixed->core-pair x)
  (cond
    [(and (pair? x) (not (list? x))) x]
    [(and (list? x) (= 2 (length x))) (cons (car x) (cadr x))]
    [else x]))

(define (core-fixed->legacy-list x)
  (cond
    [(and (pair? x) (not (list? x))) (list (car x) (cdr x))]
    [(list? x) x]
    [else x]))

(define (legacy-instr->core-instr i)
  (define op (ocore:core-instr-op i))
  (define origin (legacy-src->core-origin (ocore:core-instr-src i)))
  (if (eq? op 'asm)
      (let* ([fields (cddr i)]
             [bind (legacy-asm-field fields 'bind)]
             [fixed (legacy-asm-field fields 'fixed)]
             [effects (legacy-asm-field fields 'effects)]
             [reads (legacy-asm-field fields 'reads)]
             [writes (legacy-asm-field fields 'writes)]
             [instrs (legacy-asm-field fields 'instrs)]
             [bindings
              (for/list ([b (in-list bind)])
                (cir:make-asm-bind (car b) (cadr b) (caddr b)))]
             [fixed* (for/list ([f (in-list fixed)])
                       (legacy-fixed->core-pair f))]
             [instrs* (for/list ([ins (in-list instrs)])
                        (legacy-asm-instr->core-pair ins))])
        (cir:make-core-instr
         'asm origin
         (list (cir:make-inline-asm bindings fixed* effects reads writes
                                    instrs*))))
      (let* ([args (ocore:core-instr-args i)]
             [n (length args)])
        (define (label-pos? pos)
          (case op
            [(jump) (= pos 0)]
            [(brz brnz) (or (= pos 1) (= pos 2))]
            [(call call-ptr) (= pos (sub1 n))]
            [else #f]))
        (cir:make-core-instr
         op origin
         (for/list ([a (in-list args)] [pos (in-naturals)])
           (cond
             [(legacy-operand? a) (legacy-operand->core-operand a)]
             [(and (label-pos? pos)
                   (or (symbol? a) (string? a) (exact-integer? a) (list? a)))
              (legacy-label->core-label a)]
             [(legacy-lower-type? a)
              (legacy-lower-type->core-type a)]
             [else a]))))))

(define (legacy-instr->core-term i)
  (define ci (legacy-instr->core-instr i))
  (cir:make-core-term (cir:core-instr-op ci)
                      (cir:core-instr-origin ci)
                      (cir:core-instr-operands ci)))

(define (legacy-block->core-block b)
  (cir:make-core-block
   (legacy-label->core-label (ocore:core-block-label b))
   (for/list ([i (in-list (ocore:core-block-instrs b))])
     (legacy-instr->core-instr i))
   (let ([t (ocore:core-block-term b)])
     (and t (legacy-instr->core-term t)))
   (legacy-src->core-srcloc (ocore:core-block-src b))))

(define (core-instr->legacy-instr i)
  (define op
    (cond
      [(cir:core-instr? i) (cir:core-instr-op i)]
      [(cir:core-term? i) (cir:core-term-op i)]
      [else (error 'core-instr->legacy-instr "not a core instruction: ~s" i)]))
  (define origin
    (cond
      [(cir:core-instr? i) (cir:core-instr-origin i)]
      [(cir:core-term? i) (cir:core-term-origin i)]
      [else #f]))
  (define operands
    (cond
      [(cir:core-instr? i) (cir:core-instr-operands i)]
      [(cir:core-term? i) (cir:core-term-operands i)]
      [else '()]))
  (define src (core-origin->legacy-src origin))
  (if (eq? op 'asm)
      (let* ([asm (findf (lambda (x)
                           (or (cir:inline-asm? x) (cir:final-inline-asm? x)))
                         (if (list? operands) operands (list operands)))]
             [fields
              (cond
                [(cir:inline-asm? asm)
                 (list
                  (list 'bind
                        (for/list ([b (in-list (cir:inline-asm-bindings asm))])
                          (list (cir:asm-bind-name b)
                                (cir:asm-bind-id b)
                                (cir:asm-bind-mode b))))
                  (list 'fixed
                        (for/list ([x (in-list (cir:inline-asm-fixed asm))])
                          (core-fixed->legacy-list x)))
                  (list 'effects (cir:inline-asm-effects asm))
                  (list 'reads (cir:inline-asm-reads asm))
                  (list 'writes (cir:inline-asm-writes asm))
                  (list 'instrs
                        (for/list ([ins (in-list (cir:inline-asm-instrs asm))])
                          (core-asm-instr-pair->legacy ins))))]
                [(cir:final-inline-asm? asm)
                 (list
                  (list 'effects (cir:final-inline-asm-effects asm))
                  (list 'instrs
                        (for/list ([ins (in-list (cir:final-inline-asm-instrs asm))])
                          (core-asm-instr-pair->legacy ins))))]
                [else '()])])
        (cons 'asm (cons src fields)))
      (cons op
            (cons src
                  (for/list ([arg (in-list operands)])
                    (cond
                      [(cir:operand? arg) (core-operand->legacy-operand arg)]
                      [(ct:core-type? arg) (core-type->legacy-lower-type arg)]
                      [(ci:label? arg) (core-label->legacy-label arg)]
                      [else arg]))))))

(define (core-block->legacy-block b)
  (ocore:make-core-block
   (core-label->legacy-label (cir:core-block-label b))
   (for/list ([i (in-list (cir:core-block-instrs b))])
     (core-instr->legacy-instr i))
   (let ([t (cir:core-block-term b)])
     (and t (core-instr->legacy-instr t)))
   (core-srcloc->legacy-src (cir:core-block-srcloc b))))

(define (legacy-init->core-init init)
  (cond
    [(not init) #f]
    [(and (pair? init) (eq? (car init) 'i) (= 2 (length init)))
     (cir:make-init-imm (cadr init))]
    [(and (pair? init) (eq? (car init) 'g) (= 2 (length init)))
     (cir:make-init-global-ref (legacy-label->core-label (cadr init)))]
    [(and (pair? init) (eq? (car init) 'c) (= 2 (length init)))
     (cir:make-init-code-ref (legacy-label->core-label (cadr init)))]
    [(and (pair? init) (eq? (car init) 'bytes) (= 2 (length init)))
     (cir:make-init-bytes
      (let ([b (cadr init)])
        (cond
          [(bytes? b) b]
          [(list? b) (list->bytes b)]
          [else (list->bytes '())])))]
    [else #f]))

(define (core-init->legacy-init init)
  (cond
    [(not init) #f]
    [(cir:init-imm? init) (list 'i (cir:init-imm-value init))]
    [(cir:init-global-ref? init)
     (list 'g (core-label->legacy-label (cir:init-global-ref-label init)))]
    [(cir:init-code-ref? init)
     (list 'c (core-label->legacy-label (cir:init-code-ref-label init)))]
    [(cir:init-bytes? init)
     (list 'bytes (bytes->list (cir:init-bytes-bytes init)))]
    [else #f]))

(define (legacy-core-fun->core-function lf fid slot-keys)
  (define vregs
    (for/list ([v (in-list (ocore:core-fun-vregs lf))])
      (cir:make-core-vreg
       (ocore:core-vreg-id v)
       (legacy-lower-type->core-type (ocore:core-vreg-type v))
       (ocore:core-vreg-kind v)
       (ocore:core-vreg-name v)
       (let ([k (ocore:core-vreg-key v)])
         (and k (legacy-plan-ref->core k fid))))))
  (define slots
    (for/list ([s (in-list (ocore:core-fun-slots lf))])
      (define id (ocore:core-slot-id s))
      (cir:make-core-slot
       id
       (legacy-lower-type->core-type (ocore:core-slot-type s))
       (ocore:core-slot-kind s)
       (ocore:core-slot-name s)
       (and slot-keys (hash-ref slot-keys id #f)))))
  (cir:make-core-function
   fid
   (legacy-label->core-label (ocore:core-fun-label lf))
   (ocore:core-fun-name lf)
   (for/list ([p (in-list (ocore:core-fun-params lf))])
     (cir:make-core-param (ocore:core-param-slot p)))
   (legacy-lower-type->core-type (ocore:core-fun-ret lf))
   vregs
   slots
   (legacy-label->core-label (ocore:core-fun-entry lf))
   (for/list ([b (in-list (ocore:core-fun-blocks lf))])
     (legacy-block->core-block b))
   (legacy-src->core-srcloc (ocore:core-fun-src lf))
   #f))

(define (core-function->legacy-core-fun cf)
  (ocore:make-core-fun
   (core-label->legacy-label (cir:core-function-label cf))
   (cir:core-function-name cf)
   (for/list ([p (in-list (cir:core-function-params cf))])
     (ocore:make-core-param (cir:core-param-slot-id p)))
   (core-type->legacy-lower-type (cir:core-function-ret-type cf))
   (for/list ([v (in-list (cir:core-function-vregs cf))])
     (ocore:make-core-vreg
      (cir:core-vreg-id v)
      (core-type->legacy-lower-type (cir:core-vreg-type v))
      (cir:core-vreg-kind v)
      (cir:core-vreg-name v)
      (let ([k (cir:core-vreg-key v)])
        (and k (core-plan-ref->legacy k)))))
   (for/list ([s (in-list (cir:core-function-slots cf))])
     (ocore:make-core-slot
      (cir:core-slot-id s)
      (core-type->legacy-lower-type (cir:core-slot-type s))
      (cir:core-slot-kind s)
      (cir:core-slot-name s)))
   (core-label->legacy-label (cir:core-function-entry-block cf))
   (for/list ([b (in-list (cir:core-function-blocks cf))])
     (core-block->legacy-block b))
   (core-srcloc->legacy-src (cir:core-function-srcloc cf))
   (cir:core-function-meta cf)))

(define (legacy-core-global->core-global lg gid)
  (cir:make-core-global
   gid
   (legacy-label->core-label (ocore:core-global-label lg))
   (legacy-lower-type->core-type (ocore:core-global-type lg))
   (legacy-init->core-init (ocore:core-global-init lg))
   #f))

(define (core-global->legacy-core-global cg)
  (ocore:make-core-global
   (core-label->legacy-label (cir:core-global-label cg))
   (core-type->legacy-lower-type (cir:core-global-type cg))
   (core-init->legacy-init (cir:core-global-init cg))))

(define (synthetic-label-symbol-id module-id legacy-label kind)
  (define chain (let loop ([x legacy-label])
                  (cond
                    [(ci:label? x) (ci:label->chain x)]
                    [(list? x) (append* (map (lambda (y)
                                               (if (list? y) y (list y)))
                                             x))]
                    [else (list x)])))
  (ci:make-symbol-id
   module-id kind 'runtime
   (string->symbol (format "~s" chain))))

(define (synthetic-label-function-id module-id legacy-label)
  (ci:make-function-id
   module-id
   (synthetic-label-symbol-id module-id legacy-label 'value)))

(define (synthetic-label-global-id module-id legacy-label)
  (ci:make-global-id
   module-id
   (synthetic-label-symbol-id module-id legacy-label 'value)))

(define (label->sid-map decls)
  (define h (make-hash))
  (for ([fd (in-list (old:rt-declarations-funs decls))])
    (hash-set! h (old:fun-decl-label fd)
               (legacy-key->symbol-id (old:fun-decl-key fd) 'value)))
  h)

(define (global-label->gid-map decls module-id)
  (define h (make-hash))
  (for ([gd (in-list (old:rt-declarations-globals decls))])
    (define sid (legacy-key->symbol-id (old:global-decl-key gd) 'value))
    (hash-set! h (old:global-decl-label gd)
               (ci:make-global-id module-id sid)))
  h)

(define (function-fid-for-label module-id label fun-label->sid)
  (cond
    [(and (symbol? label) (eq? label '#%image-init))
     (ci:make-function-id
      module-id
      (ci:make-symbol-id module-id 'value 'runtime '#%image-init))]
    [else
     (define sid (and fun-label->sid (hash-ref fun-label->sid label #f)))
     (if sid
         (ci:make-function-id module-id sid)
         (synthetic-label-function-id module-id label))]))

(define (global-gid-for-label module-id label global-label->gid)
  (define gid (and global-label->gid (hash-ref global-label->gid label #f)))
  (or gid (synthetic-label-global-id module-id label)))

(define (legacy-plan-slot-key-map plan fid)
  (define h (make-hash))
  (for ([s (in-list (old:storage-plan-slots plan))])
    (hash-set! h (old:plan-slot-id s)
               (legacy-plan-ref->core (old:plan-slot-key s) fid)))
  h)

(define (plan-module-for-label plan-module label)
  (findf (lambda (e) (equal? (car e) label))
         (old:storage-plan-module-entries plan-module)))

(define (legacy-core-module->core-parts
         legacy-module module-id decls
         #:entry-function [entry-function #f]
         #:storage-plan-module [plan-module #f])
  (define fun-label->sid (label->sid-map decls))
  (define global-label->gid (global-label->gid-map decls module-id))
  (define lfuns (ocore:core-module-funs legacy-module))
  (define lglobals (ocore:core-module-globals legacy-module))
  (define funs
    (for/list ([lf (in-list lfuns)])
      (define label (ocore:core-fun-label lf))
      (define fid (function-fid-for-label module-id label fun-label->sid))
      (define plan-entry (and plan-module (plan-module-for-label plan-module label)))
      (define slot-keys
        (and plan-entry
             (legacy-plan-slot-key-map (cadr plan-entry) fid)))
      (cons fid (legacy-core-fun->core-function lf fid slot-keys))))
  (define globals
    (for/list ([lg (in-list lglobals)])
      (define label (ocore:core-global-label lg))
      (define gid (global-gid-for-label module-id label global-label->gid))
      (cons gid (legacy-core-global->core-global lg gid))))
  (define image-init-label
    (for/first ([lf (in-list lfuns)]
                #:when (equal? (ocore:core-fun-label lf) '#%image-init))
      (legacy-label->core-label (ocore:core-fun-label lf))))
  (define entry-label
    (cond
      [entry-function
       (legacy-label->core-label (old:entry-function-label entry-function))]
      [else #f]))
  (define index
    (cir:make-core-module-index
     module-id
     (map car globals)
     (map car funs)
     entry-label
     image-init-label))
  (values index globals funs))

(define (core-parts->legacy-core-module module-id globals funs)
  (ocore:make-core-module
   (ci:module-id-path module-id)
   (map cdr globals)
   (map cdr funs)))
