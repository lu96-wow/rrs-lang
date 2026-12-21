#lang racket/base

;; Bridge between frozen compat scheme frontend s-exp data and the typed
;; records used by the rebuild scheme layer.
;;
;; Legacy tagged-list values live only inside translator calls and local
;; conversion helpers.  Store facet values are always built from
;; `rebuild/core/` records and `rebuild/scheme/records.rkt` records.

(provide (all-defined-out))

(require racket/list
         racket/string
         racket/match
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in bs: "../../frontend/bridge-syntax.rkt")
         (prefix-in c: "../../compat/rt/compiler/common/api.rkt")
         (prefix-in cd: "../../compat/rt/compiler/common/diagnostic.rkt")
         (prefix-in ce: "../../compat/rt/compiler/common/error.rkt")
         (prefix-in old: "../../compat/scheme/compiler/datum.rkt")
         (prefix-in ccl: "../../compat/scheme/compiler/closure.rkt")
         (prefix-in ocore: "../../compat/rt/compiler/core/api.rkt")
         (prefix-in ot: "../../compat/rt/compiler/core/types.rkt")
         (prefix-in cman: "../../compat/scheme/compiler/boundary/manifest.rkt")
         (prefix-in srec: "../state/records.rkt")
         "../records.rkt")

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
    [(and (pair? src) (memq (car src) '(srcloc src)) (= 4 (length src)))
     (bs:legacy-srcloc->srcloc
      (c:srcloc (cadr src) (caddr src) (cadddr src)))]
    [(c:srcloc? src) (bs:legacy-srcloc->srcloc src)]
    [(c:stx? src)
     (bs:legacy-srcloc->srcloc (c:stx-srcloc src))]
    [else #f]))

(define (core-srcloc->legacy-srcloc loc)
  (cond
    [(not loc) #f]
    [(ci:srcloc? loc)
     (list 'srcloc
           (ci:source-id->display (ci:srcloc-source-id loc))
           (ci:srcloc-start loc)
           (ci:srcloc-end loc))]
    [(ci:origin? loc) (core-srcloc->legacy-srcloc (ci:origin-srcloc loc))]
    [(and (pair? loc) (memq (car loc) '(srcloc src)) (= 4 (length loc)))
     loc]
    [else #f]))

(define (legacy-src->core-origin src)
  (define loc (legacy-src->core-srcloc src))
  (and loc (ci:source-origin loc)))

(define (core-origin->legacy-srcloc o)
  (cond
    [(not o) #f]
    [(ci:origin? o) (core-srcloc->legacy-srcloc (ci:origin-srcloc o))]
    [(ci:srcloc? o) (core-srcloc->legacy-srcloc o)]
    [else #f]))

(define core-srcloc->legacy-src core-srcloc->legacy-srcloc)
(define legacy-srcloc->core-srcloc legacy-src->core-srcloc)

;; ---------------------------------------------------------------------------
;; compat diagnostics -> core diagnostics

(define (legacy-diagnostic->core-diagnostic d [owner 'scheme-frontend])
  (define who (cd:diagnostic-who d))
  (define legacy-kind (cd:diagnostic-kind d))
  (define inferred (cd:infer-error-kind who))
  (define loc (legacy-src->core-srcloc (cd:diagnostic-srcloc d)))
  (define kind
    (cond
      [(symbol? legacy-kind) legacy-kind]
      [(symbol? inferred) inferred]
      [else 'internal]))
  (define code
    (cond
      [(symbol? who) who]
      [(symbol? inferred) inferred]
      [else 'internal]))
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

(define (legacy-diagnostics->core-diagnostics ds [owner 'scheme-frontend])
  (for/list ([d (in-list ds)])
    (legacy-diagnostic->core-diagnostic d owner)))

(define (legacy-exn->core-diagnostics e [owner 'scheme-frontend])
  (with-handlers
      ([exn:fail?
        (lambda (e2)
          (list (ci:make-diagnostic
                 'internal 'error owner #f #f 'internal
                 (format "scheme frontend exception: ~a"
                         (exn-message e2))
                 '() #f)))])
    (define ds
      (with-handlers ([exn:fail? (lambda (_e) #f)])
        (ce:exn->diagnostics e)))
    (if (and ds (list? ds) (pair? ds))
        (legacy-diagnostics->core-diagnostics ds owner)
        (list (ci:make-diagnostic
               'internal 'error owner #f #f 'internal
               (exn-message e)
               '() #f)))))

;; ---------------------------------------------------------------------------
;; label conversion

(define (legacy-label-chain x)
  (cond
    [(ci:label? x) (append* (map legacy-label-chain (ci:label-parts x)))]
    [(list? x) (append* (map legacy-label-chain x))]
    [else (list x)]))

(define (legacy-label->core-label x)
  (ci:make-label (legacy-label-chain x)))

(define (core-label->legacy-label l)
  (define chain (legacy-label-chain l))
  (cond
    [(null? chain) '()]
    [(null? (cdr chain)) (car chain)]
    [else chain]))

(define label-chain->key (lambda (chain) (format "~s" chain)))

;; ---------------------------------------------------------------------------
;; module / symbol / local identities

(define current-path->module-id (make-parameter #f))
(define current-default-module-lang (make-parameter 'scheme))
(define current-local-id-table (make-parameter #f))

(define (path->module-id* path)
  (define table (current-path->module-id))
  (cond
    [(and (hash? table) (hash-has-key? table path))
     (hash-ref table path)]
    [(and (hash? table)
          (hash-has-key? table (format "~s" path)))
     (hash-ref table (format "~s" path))]
    [else
     (ci:module-id path (current-default-module-lang))]))

(define (remember-local-key! key lid)
  (define t (current-local-id-table))
  (when (and (hash? t) lid)
    (hash-set! t key lid))
  lid)

(define (legacy-module-ref->symbol-id key [space 'value])
  (cond
    [(ci:symbol-id? key) key]
    [(ci:local-id? key) key]
    [(and (pair? key)
          (eq? (car key) 'scheme-module-ref)
          (= 3 (length key)))
     (define path (cadr key))
     (define name (caddr key))
     (ci:make-symbol-id (path->module-id* path) space 'runtime name)]
    [(and (pair? key)
          (eq? (car key) 'module-ref)
          (= 4 (length key)))
     (ci:make-symbol-id (path->module-id* (cadr key))
                        (or space 'value)
                        (caddr key)
                        (cadddr key))]
    [(c:hname? key)
     (define id (c:hname-id key))
     (cond
       [(c:module-id? id)
        (ci:make-symbol-id
         (ci:module-id (c:module-id-path id) (current-default-module-lang))
         (or space (c:hname-space key))
         (c:module-id-phase id)
         (c:module-id-defined-sym id))]
       [else
        (ci:make-symbol-id
         (ci:module-id '<local> (current-default-module-lang))
         (or space 'value)
         'runtime
         (if (symbol? id) id '<anonymous>))])]
    [(symbol? key)
     (ci:make-symbol-id
      (ci:module-id '<anonymous> (current-default-module-lang))
      space 'runtime key)]
    [(and (pair? key) (list? key) (pair? key))
     (define path (car key))
     (define last (car (reverse key)))
     (define defined-sym
       (if (symbol? last)
           last
           (string->symbol (format "~a" last))))
     (ci:make-symbol-id (path->module-id* path) space 'runtime defined-sym)]
    [else
     (ci:make-symbol-id
      (ci:module-id '<anonymous> (current-default-module-lang))
      space 'runtime
      (if (symbol? key) key '<anonymous>))]))

(define (symbol-id->legacy-key sid)
  (if (ci:symbol-id? sid)
      (list 'module-ref
            (ci:module-id-path (ci:symbol-id-module sid))
            (ci:symbol-id-phase sid)
            (ci:symbol-id-defined-sym sid))
      sid))

(define (symbol-id->scheme-key sid)
  (if (ci:symbol-id? sid)
      (list 'scheme-module-ref
            (ci:module-id-path (ci:symbol-id-module sid))
            (ci:symbol-id-defined-sym sid))
      sid))

(define (legacy-local-ref->local-id key fid)
  (cond
    [(ci:local-id? key)
     (remember-local-key! (local-id->legacy-key key) key)]
    [(and (pair? key) (eq? (car key) 'local-ref) (= 3 (length key)))
     (define name (cadr key))
     (define id (caddr key))
     (remember-local-key!
      key
      (ci:make-local-id fid (ci:make-local-key name id) name))]
    [(and (pair? key) (eq? (car key) 'key) (= 3 (length key)))
     (define name (cadr key))
     (define id (caddr key))
     (remember-local-key!
      (list 'local-ref name id)
      (ci:make-local-id fid (ci:make-local-key name id) name))]
    [(c:hname? key)
     (define k (c:hname-id key))
     (if (c:key? k)
         (let ([name (c:key-name k)]
               [id (c:key-id k)])
           (remember-local-key!
            (list 'local-ref name id)
            (ci:make-local-id fid (ci:make-local-key name id) name)))
         #f)]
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
    [(ci:symbol-id? key) key]
    [else (legacy-module-ref->symbol-id key space)]))

(define (core-ref->legacy-key ref)
  (cond
    [(ci:symbol-id? ref) (symbol-id->legacy-key ref)]
    [(ci:local-id? ref) (local-id->legacy-key ref)]
    [else ref]))

(define (legacy-plan-ref->core ref fid)
  (cond
    [(eq? ref 'sret) 'sret]
    [(ci:local-id? ref) ref]
    [(ci:symbol-id? ref) ref]
    [(and (pair? ref) (memq (car ref) '(local-ref module-ref scheme-module-ref)))
     (legacy-key->core-ref ref fid 'value)]
    [(and (pair? ref) (eq? (car ref) 'key))
     (legacy-key->core-ref (list 'local-ref (cadr ref) (caddr ref)) fid 'value)]
    [else ref]))

(define (core-plan-ref->legacy ref)
  (cond
    [(eq? ref 'sret) 'sret]
    [(or (ci:local-id? ref) (ci:symbol-id? ref))
     (core-ref->legacy-key ref)]
    [(and (pair? ref) (memq (car ref) '(local-ref module-ref scheme-module-ref)))
     ref]
    [else ref]))

;; ---------------------------------------------------------------------------
;; legacy lower types <-> core types

(define (legacy-lower-type? t) (ot:type? t))

(define (legacy-type->core-type t)
  (cond
    [(ct:core-type? t) t]
    [(ot:type? t)
     (cond
       [(symbol? t)
        (case t
          [(bool void never addr val) (ct:make-core-type t '())]
          [(char) (ct:make-core-type 'bnum (list 32 #f))]
          [(string bytes) (ct:make-core-type 'ptr (list (ct:make-core-type 'bnum (list 8 #f))))]
          [else (ct:make-core-type t '())])]
       [(pair? t)
        (case (car t)
          [(bnum)
           (ct:make-core-type
            'bnum
            (list (if (>= (length t) 2) (cadr t) 64)
                  (and (>= (length t) 3) (caddr t) #t)))]
          [(ptr)
           (ct:make-core-type
            'ptr
            (list (legacy-type->core-type
                   (if (>= (length t) 2) (cadr t) '(bnum 8 #f)))))]
          [(lambda-ptr)
           (if (>= (length t) 3)
               (ct:make-core-type
                'lambda-ptr
                (list (for/list ([p (in-list (cadr t))])
                        (legacy-type->core-type p))
                      (legacy-type->core-type (caddr t))))
               (ct:make-core-type
                'lambda-ptr
                (list '() (ct:make-core-type 'void '()))))]
          [(struct)
           (ct:make-core-type
            'struct
            (list (cadr t)
                  (and (>= (length t) 3) (caddr t))
                  (and (>= (length t) 4) (cadddr t))))]
          [(array)
           (ct:make-core-type
            'array
            (list (legacy-type->core-type (cadr t))
                  (if (>= (length t) 3) (caddr t) 0)))]
          [(vector)
           (ct:make-core-type
            'vector
            (list (legacy-type->core-type (cadr t))
                  (if (>= (length t) 3) (caddr t) 0)))]
          [else
           (error 'legacy-type->core-type "unknown legacy type ~s" t)])]
       [else (error 'legacy-type->core-type "unknown legacy type ~s" t)])]
    [else
     ;; Some legacy instruction operands use symbols such as 'raw? Keep a
     ;; typed opaque fallback would violate type positions; fail explicitly.
     (error 'legacy-type->core-type "not a legacy type: ~s" t)]))

(define (core-type->legacy-type t)
  (cond
    [(ot:type? t) t]
    [(ct:core-type? t)
     (define kind (ct:core-type-kind t))
     (define fields (ct:core-type-fields t))
     (define (field-ref i d)
       (if (< i (length fields)) (list-ref fields i) d))
     (case kind
       [(bnum)
        (list 'bnum (field-ref 0 64) (and (field-ref 1 #f) #t))]
       [(bool void never addr val) kind]
       [(char) '(bnum 32 #f)]
       [(string bytes) (list 'ptr '(bnum 8 #f))]
       [(ptr)
        (list 'ptr (core-type->legacy-type (field-ref 0 '(bnum 8 #f))))]
       [(lambda-ptr)
        (list 'lambda-ptr
              (for/list ([p (in-list (field-ref 0 '()))])
                (core-type->legacy-type p))
              (core-type->legacy-type (field-ref 1 'void)))]
       [(struct)
        (define tid (field-ref 0 'struct))
        (define size (field-ref 1 #f))
        (define align (field-ref 2 #f))
        (if size
            (list 'struct tid size align)
            (list 'struct tid))]
       [(array vector)
        (list 'array
              (core-type->legacy-type (field-ref 0 '(bnum 8 #f)))
              (field-ref 1 0))]
       [else
        (error 'core-type->legacy-type "unknown core-type kind ~a: ~s"
               kind t)])]
    [else (error 'core-type->legacy-type "not a core-type: ~s" t)]))

(define legacy-lower-type->core-type legacy-type->core-type)
(define core-type->legacy-lower-type core-type->legacy-type)

;; ---------------------------------------------------------------------------
;; typed opaque tree (for unusual legacy core operands)

(define (datum->opaque d)
  (cond
    [(pair? d)
     (scheme-opaque-pair (datum->opaque (car d))
                         (datum->opaque (cdr d)))]
    [(vector? d)
     (scheme-opaque-vector
      (for/list ([x (in-vector d)]) (datum->opaque x)))]
    [else (scheme-opaque-atom d)]))

(define (opaque->datum o)
  (cond
    [(scheme-opaque-atom? o) (scheme-opaque-atom-value o)]
    [(scheme-opaque-pair? o)
     (cons (opaque->datum (scheme-opaque-pair-car o))
           (opaque->datum (scheme-opaque-pair-cdr o)))]
    [(scheme-opaque-vector? o)
     (for/vector ([x (in-list (scheme-opaque-vector-elements o))])
       (opaque->datum x))]
    [else o]))

(define (opaque-node? x)
  (or (scheme-opaque-atom? x)
      (scheme-opaque-pair? x)
      (scheme-opaque-vector? x)))

;; ---------------------------------------------------------------------------
;; constant descriptors / literal values

(define (legacy-const-descriptor->typed d)
  (cond
    [(not (pair? d)) (error 'legacy-const-descriptor->typed "bad descriptor ~s" d)]
    [else
     (case (car d)
       [(null) (scheme-const-null)]
       [(boolean) (scheme-const-bool (cadr d))]
       [(integer) (scheme-const-int (cadr d))]
       [(char) (scheme-const-char (cadr d))]
       [(symbol) (scheme-const-symbol (cadr d))]
       [(string) (scheme-const-string (cadr d))]
       [(bytes)
        (scheme-const-bytes
         (list->bytes
          (for/list ([x (in-list (cdr d))])
            (if (and (exact-integer? x) (<= 0 x 255))
                x
                0))))]
       [(vector)
        (scheme-const-vector
         (for/list ([x (in-list (cdr d))])
           (legacy-const-descriptor->typed x)))]
       [(pair)
        (scheme-const-pair (legacy-const-descriptor->typed (cadr d))
                           (legacy-const-descriptor->typed (caddr d)))]
       [else
        (error 'legacy-const-descriptor->typed
               "unknown constant descriptor ~s" d)])]))

(define (typed-const-descriptor->legacy d)
  (cond
    [(scheme-const-null? d) '(null)]
    [(scheme-const-bool? d) (list 'boolean (scheme-const-bool-value d))]
    [(scheme-const-int? d) (list 'integer (scheme-const-int-value d))]
    [(scheme-const-char? d) (list 'char (scheme-const-char-codepoint d))]
    [(scheme-const-symbol? d) (list 'symbol (scheme-const-symbol-utf8-name d))]
    [(scheme-const-string? d) (list 'string (scheme-const-string-value d))]
    [(scheme-const-bytes? d)
     (cons 'bytes (bytes->list (scheme-const-bytes-value d)))]
    [(scheme-const-vector? d)
     (cons 'vector
           (for/list ([x (in-list (scheme-const-vector-elements d))])
             (typed-const-descriptor->legacy x)))]
    [(scheme-const-pair? d)
     (list 'pair
           (typed-const-descriptor->legacy (scheme-const-pair-car d))
           (typed-const-descriptor->legacy (scheme-const-pair-cdr d)))]
    [else (error 'typed-const-descriptor->legacy
                 "not a typed constant descriptor: ~s" d)]))

(define (legacy-lit-datum->typed d)
  (cond
    [(and (pair? d) (eq? (car d) 'char) (= 2 (length d)))
     (if (char? (cadr d))
         (cadr d)
         (if (exact-integer? (cadr d))
             (integer->char (cadr d))
             d))]
    [else d]))

(define (typed-lit-datum->legacy d)
  (cond
    [(char? d) (list 'char d)]
    [(and (pair? d) (eq? (car d) 'char) (= 2 (length d))) d]
    [else d]))

;; ---------------------------------------------------------------------------
;; raw scheme AST <-> typed AST

(struct ast-build (function-id next nodes) #:mutable)

(define (make-ast-build fid) (ast-build fid 0 (make-hash)))

(define (legacy-scheme-formal->typed fid formal)
  (define key (old:scheme-formal-key formal))
  (define lid (or (legacy-local-ref->local-id key fid)
                  (ci:make-local-id fid
                                    (ci:make-local-key
                                     (old:scheme-formal-name formal) 0)
                                    (old:scheme-formal-name formal))))
  (scheme-formal lid (old:scheme-formal-name formal)))

(define (typed-scheme-formal->legacy formal)
  (old:make-scheme-formal (local-id->legacy-key (scheme-formal-local-id formal))
                          (scheme-formal-name formal)))

(define (legacy-expr-src e)
  (and (pair? e) (>= (length e) 2) (list-ref e 1)))

(define (legacy-expr->typed-node! b e)
  (define tag (car e))
  (define loc (legacy-src->core-srcloc (legacy-expr-src e)))
  (define origin (and loc (ci:source-origin loc)))
  (define fid (ast-build-function-id b))
  (define idx (ast-build-next b))
  (set-ast-build-next! b (add1 idx))
  (define aid (ci:make-ast-id fid idx))
  (define (sub x) (legacy-expr->typed-node! b x))
  (define (subs xs) (for/list ([x (in-list xs)]) (sub x)))
  (define payload
    (cond
      [(old:s-lit? e)
       (s-lit (legacy-lit-datum->typed (old:s-lit-datum e)))]
      [(old:s-const? e)
       (s-const (old:s-const-id e)
                (legacy-const-descriptor->typed (old:s-const-datum e)))]
      [(old:s-local? e)
       (s-local (or (legacy-local-ref->local-id (old:s-local-key e) fid)
                    (ci:make-local-id fid (ci:make-local-key 'anonymous 0)
                                      'anonymous)))]
      [(old:s-global? e)
       (s-global (legacy-label->core-label (old:s-global-label e)))]
      [(old:s-fun-ref? e)
       (s-fun-ref (legacy-label->core-label (old:s-fun-ref-label e)))]
      [(old:s-prim-ref? e)
       (s-prim-ref (old:s-prim-ref-name e)
                   (legacy-label->core-label (old:s-prim-ref-label e)))]
      [(old:s-if? e)
       (s-if (sub (old:s-if-test e))
             (sub (old:s-if-then e))
             (sub (old:s-if-else e)))]
      [(old:s-begin? e)
       (s-begin (subs (old:s-begin-exprs e)))]
      [(old:s-app? e)
       (s-app (sub (old:s-app-rator e))
              (subs (old:s-app-args e)))]
      [(old:s-lambda? e)
       (define rf (old:s-lambda-rest-formal e))
       (s-lambda (for/list ([fm (in-list (old:s-lambda-formals e))])
                   (legacy-scheme-formal->typed fid fm))
                 (and rf (legacy-scheme-formal->typed fid rf))
                 (sub (old:s-lambda-body e)))]
      [(old:s-case-lambda? e)
       (s-case-lambda (subs (old:s-case-lambda-clauses e)))]
      [(old:s-set-local? e)
       (s-set-local (or (legacy-local-ref->local-id (old:s-set-local-key e) fid)
                        (ci:make-local-id fid (ci:make-local-key 'anonymous 0)
                                          'anonymous))
                    (sub (old:s-set-local-rhs e)))]
      [(old:s-set-global? e)
       (s-set-global (legacy-label->core-label (old:s-set-global-label e))
                     (sub (old:s-set-global-rhs e)))]
      [(old:s-call? e)
       (s-call (legacy-label->core-label (old:s-call-label e))
               (subs (old:s-call-args e)))]
      [(old:s-prim? e)
       (s-prim (old:s-prim-name e)
               (for/list ([a (in-list (old:s-prim-args e))])
                 (scheme-prim-arg (sub a))))]
      [(old:s-boundary? e)
       (s-boundary (scheme-boundary-ref
                    (legacy-label->core-label (old:s-boundary-entry e)))
                   (subs (old:s-boundary-args e)))]
      [(old:s-record-new? e)
       (s-record-new (old:s-record-new-type-code e)
                     (subs (old:s-record-new-fields e)))]
      [(old:s-record-pred? e)
       (s-record-pred (old:s-record-pred-type-code e)
                      (sub (old:s-record-pred-arg e)))]
      [(old:s-record-ref? e)
       (s-record-ref (old:s-record-ref-type-code e)
                     (old:s-record-ref-index e)
                     (sub (old:s-record-ref-arg e)))]
      [else
       (error 'legacy-expr->typed-node!
              "unknown legacy scheme AST node: ~s" e)]))
  (hash-set! (ast-build-nodes b) idx
             (scheme-ast-node aid tag loc origin payload))
  aid)

(define (ast-build-finish b)
  (for/list ([i (in-range (ast-build-next b))])
    (hash-ref (ast-build-nodes b) i)))

(define (legacy-scheme-fun->typed-function-ast fid legacy-fun)
  ;; fid : function-id
  (define b (make-ast-build fid))
  (define formals
    (for/list ([fm (in-list (old:scheme-fun-formals legacy-fun))])
      (legacy-scheme-formal->typed fid fm)))
  (define body-id (legacy-expr->typed-node! b (old:scheme-fun-body legacy-fun)))
  (define loc (legacy-src->core-srcloc (old:scheme-fun-src legacy-fun)))
  (scheme-function-ast
   fid
   (legacy-label->core-label (old:scheme-fun-label legacy-fun))
   (old:scheme-fun-name legacy-fun)
   formals
   #f
   body-id
   (ast-build-finish b)
   '()
   loc
   (and loc (ci:source-origin loc))))

(define (legacy-scheme-global->typed-global-ast gid init-fid legacy-global)
  (define b (make-ast-build init-fid))
  (define init-id (legacy-expr->typed-node! b (old:scheme-global-init legacy-global)))
  (define loc (legacy-src->core-srcloc (old:scheme-global-src legacy-global)))
  (scheme-global-ast
   gid
   init-fid
   (legacy-label->core-label (old:scheme-global-label legacy-global))
   (old:scheme-global-name legacy-global)
   init-id
   (ast-build-finish b)
   '()
   loc
   (and loc (ci:source-origin loc))))

(define (typed-ast-nodes->legacy-expr nodes root-id)
  (define cache (make-hash))
  (for ([n (in-list nodes)])
    (define aid (scheme-ast-node-ast-id n))
    (hash-set! cache (ci:ast-id-index aid) n))
  (define (lookup aid)
    (hash-ref cache (ci:ast-id-index aid)
              (lambda ()
                (error 'typed-ast-nodes->legacy-expr
                       "unknown ast-id ~s" (ci:entity-id->datum aid)))))
  (define (expr aid)
    (define n (lookup aid))
    (define src (core-srcloc->legacy-srcloc (scheme-ast-node-srcloc n)))
    (define p (scheme-ast-node-payload n))
    (define (e x) (expr x))
    (define (es xs) (for/list ([x (in-list xs)]) (e x)))
    (cond
      [(s-lit? p) (old:make-s-lit src (typed-lit-datum->legacy (s-lit-value p)))]
      [(s-const? p)
       (old:make-s-const src (s-const-id p)
                         (typed-const-descriptor->legacy (s-const-datum p)))]
      [(s-local? p) (old:make-s-local src (local-id->legacy-key (s-local-local-id p)))]
      [(s-global? p) (old:make-s-global src (core-label->legacy-label (s-global-label p)))]
      [(s-fun-ref? p)
       (old:make-s-fun-ref src (core-label->legacy-label (s-fun-ref-label p)))]
      [(s-prim-ref? p)
       (old:make-s-prim-ref src (s-prim-ref-name p)
                            (core-label->legacy-label (s-prim-ref-label p)))]
      [(s-if? p)
       (old:make-s-if src (e (s-if-test p)) (e (s-if-then p)) (e (s-if-else p)))]
      [(s-begin? p) (old:make-s-begin src (es (s-begin-exprs p)))]
      [(s-app? p)
       (old:make-s-app src (e (s-app-rator p)) (es (s-app-args p)))]
      [(s-lambda? p)
       (define rf (s-lambda-rest-formal p))
       (old:make-s-lambda
        src
        (map typed-scheme-formal->legacy (s-lambda-formals p))
        (and rf (typed-scheme-formal->legacy rf))
        (e (s-lambda-body p)))]
      [(s-case-lambda? p)
       (old:make-s-case-lambda src (es (s-case-lambda-clauses p)))]
      [(s-set-local? p)
       (old:make-s-set-local src
                             (local-id->legacy-key (s-set-local-local-id p))
                             (e (s-set-local-rhs p)))]
      [(s-set-global? p)
       (old:make-s-set-global src
                              (core-label->legacy-label (s-set-global-label p))
                              (e (s-set-global-rhs p)))]
      [(s-call? p)
       (old:make-s-call src
                        (core-label->legacy-label (s-call-label p))
                        (es (s-call-args p)))]
      [(s-prim? p)
       (old:make-s-prim
        src (s-prim-name p)
        (for/list ([a (in-list (s-prim-args p))])
          (e (scheme-prim-arg-ast-id a))))]
      [(s-boundary? p)
       (old:make-s-boundary
        src
        (core-label->legacy-label (scheme-boundary-ref-label (s-boundary-entry p)))
        (es (s-boundary-args p)))]
      [(s-record-new? p)
       (old:make-s-record-new src (s-record-new-type-code p)
                              (es (s-record-new-fields p)))]
      [(s-record-pred? p)
       (old:make-s-record-pred src (s-record-pred-type-code p)
                               (e (s-record-pred-arg p)))]
      [(s-record-ref? p)
       (old:make-s-record-ref src (s-record-ref-type-code p)
                              (s-record-ref-index p)
                              (e (s-record-ref-arg p)))]
      [else
       (error 'typed-ast-nodes->legacy-expr
              "unknown typed AST payload: ~s" p)]))
  (expr root-id))

(define (scheme-function-ast->legacy-expr ast)
  (typed-ast-nodes->legacy-expr (scheme-function-ast-nodes ast)
                                (scheme-function-ast-body ast)))

(define (scheme-global-ast->legacy-expr ast)
  (typed-ast-nodes->legacy-expr (scheme-global-ast-nodes ast)
                                (scheme-global-ast-init ast)))

(define (scheme-function-ast->legacy-scheme-fun ast)
  (old:make-scheme-fun
   (core-label->legacy-label (scheme-function-ast-label ast))
   (scheme-function-ast-name ast)
   (map typed-scheme-formal->legacy (scheme-function-ast-formals ast))
   (scheme-function-ast->legacy-expr ast)
   (core-srcloc->legacy-srcloc (scheme-function-ast-srcloc ast))))

(define (scheme-global-ast->legacy-scheme-global ast)
  (old:make-scheme-global
   (core-label->legacy-label (scheme-global-ast-label ast))
   (scheme-global-ast-name ast)
   (scheme-global-ast->legacy-expr ast)
   (core-srcloc->legacy-srcloc (scheme-global-ast-srcloc ast))))

;; ---------------------------------------------------------------------------
;; scheme declarations <-> typed declarations

(define (symbols->record-fields names)
  (for/list ([n (in-list names)] [i (in-naturals)])
    (scheme-record-field i n)))

(define (record-fields->symbols fields)
  (map scheme-record-field-name fields))

(define (legacy-scheme-fun-decl->typed module-id d [loc #f] [origin #f])
  (define key (old:scheme-fun-decl-key d))
  (define sid (legacy-module-ref->symbol-id key 'value))
  (scheme-fun-decl sid
                   (legacy-label->core-label (old:scheme-fun-decl-label d))
                   (old:scheme-fun-decl-name d)
                   (old:scheme-fun-decl-arity d)
                   (or loc (and origin (ci:origin-srcloc origin)))
                   (or origin (and loc (ci:source-origin loc)))))

(define (typed-scheme-fun-decl->legacy d)
  (old:make-scheme-fun-decl
   (symbol-id->scheme-key (scheme-fun-decl-symbol-id d))
   (scheme-fun-decl-name d)
   (core-label->legacy-label (scheme-fun-decl-label d))
   (scheme-fun-decl-arity d)))

(define (legacy-scheme-global-decl->typed module-id d [loc #f] [origin #f])
  (define key (old:scheme-global-decl-key d))
  (define sid (legacy-module-ref->symbol-id key 'value))
  (scheme-global-decl sid
                      (legacy-label->core-label (old:scheme-global-decl-label d))
                      (old:scheme-global-decl-name d)
                      (or loc (and origin (ci:origin-srcloc origin)))
                      (or origin (and loc (ci:source-origin loc)))))

(define (typed-scheme-global-decl->legacy d)
  (old:make-scheme-global-decl
   (symbol-id->scheme-key (scheme-global-decl-symbol-id d))
   (scheme-global-decl-name d)
   (core-label->legacy-label (scheme-global-decl-label d))))

(define (legacy-scheme-record-decl->typed module-id d [loc #f] [origin #f])
  (define key (old:scheme-record-decl-key d))
  (define name (old:scheme-record-decl-name d))
  (define sid (legacy-module-ref->symbol-id key 'type))
  (define tid (ci:make-type-id 'scheme-record sid name))
  (scheme-record-decl
   tid
   sid
   name
   (old:scheme-record-decl-type-code d)
   (symbols->record-fields (old:scheme-record-decl-fields d))
   (or loc (and origin (ci:origin-srcloc origin)))
   (or origin (and loc (ci:source-origin loc)))))

(define (typed-scheme-record-decl->legacy d)
  (old:make-scheme-record-decl
   (symbol-id->scheme-key (scheme-record-decl-symbol-id d))
   (scheme-record-decl-name d)
   (scheme-record-decl-type-code d)
   (record-fields->symbols (scheme-record-decl-fields d))))

(define (legacy-scheme-export-decl->core-export e [loc #f] [origin #f])
  (define name (old:scheme-export-decl-name e))
  (define space (old:scheme-export-decl-space e))
  (define sid (legacy-module-ref->symbol-id (old:scheme-export-decl-key e) space))
  (cm:make-export-decl name space sid
                       (or origin (and loc (ci:source-origin loc)))))

(define (core-export-decl->legacy-scheme-export e)
  (old:make-scheme-export-decl
   (cm:export-decl-name e)
   (cm:export-decl-space e)
   (symbol-id->scheme-key (cm:export-decl-symbol-id e))))

(define (legacy-import-label->typed kind label)
  (cond
    [(eq? kind 'type)
     (if (and (list? label) (= 3 (length label))
              (eq? (car label) 'record-type))
         (scheme-record-type-label
          (cadr label)
          (symbols->record-fields (caddr label)))
         (if (ci:label? label)
             label
             (scheme-record-type-label #f '())))]
    [(or (eq? label #f) (eq? label '())) #f]
    [(ci:label? label) label]
    [else (legacy-label->core-label label)]))

(define (typed-import-label->legacy label)
  (cond
    [(scheme-record-type-label? label)
     (list 'record-type
           (scheme-record-type-label-type-code label)
           (record-fields->symbols (scheme-record-type-label-fields label)))]
    [(ci:label? label) (core-label->legacy-label label)]
    [else label]))

(define (legacy-scheme-import-decl->typed im [loc #f] [origin #f])
  (define local-name (old:scheme-import-decl-local im))
  (define space (old:scheme-import-decl-space im))
  (define key (old:scheme-import-decl-key im))
  (define kind (old:scheme-import-decl-kind im))
  (define label (old:scheme-import-decl-label im))
  (define source-path (old:scheme-import-decl-source-path im))
  (define export-name (old:scheme-import-decl-export-name im))
  (define sid (legacy-module-ref->symbol-id key space))
  (define source-module
    (cond
      [(not source-path) #f]
      [(ci:module-id? source-path) source-path]
      [else
       ;; A boundary import's source path is the provider module path.
       (path->module-id* source-path)]))
  (scheme-import-decl
   local-name
   space
   sid
   kind
   (legacy-import-label->typed kind label)
   source-module
   export-name
   (or loc (and origin (ci:origin-srcloc origin)))
   (or origin (and loc (ci:source-origin loc)))))

(define (typed-scheme-import-decl->legacy im)
  (define kind (scheme-import-decl-kind im))
  (define sid (scheme-import-decl-symbol-id im))
  (define label (scheme-import-decl-label im))
  (define key
    (if (and (eq? kind 'boundary) (ci:label? label))
        (core-label->legacy-label label)
        (if sid (symbol-id->scheme-key sid)
            (if (ci:label? label) (core-label->legacy-label label) label))))
  (define source-path
    (let ([sm (scheme-import-decl-source-module im)])
      (and sm (ci:module-id-path sm))))
  (old:make-scheme-import-decl
   (scheme-import-decl-local-name im)
   (scheme-import-decl-space im)
   key
   kind
   (typed-import-label->legacy label)
   source-path
   (scheme-import-decl-export-name im)))

(define (legacy-scheme-entry->typed entry)
  (cond
    [(not entry) #f]
    [(scheme-entry? entry) entry]
    [(old:s-entry? entry)
     (define key (old:s-entry-key entry))
     (define sid (legacy-module-ref->symbol-id key 'value))
     (define mid (ci:symbol-id-module sid))
     (scheme-entry mid
                   (ci:make-function-id mid sid)
                   (legacy-label->core-label (old:s-entry-label entry)))]
    [else #f]))

(define (typed-scheme-entry->legacy entry)
  (cond
    [(not entry) #f]
    [(old:s-entry? entry) entry]
    [(scheme-entry? entry)
     (define fid (scheme-entry-entry-function entry))
     (define key
       (if fid
           (symbol-id->scheme-key (ci:function-id-symbol fid))
           #f))
     (and key
          (old:make-s-entry key
                             (core-label->legacy-label
                              (scheme-entry-label entry))))]
    [else #f]))

;; ---------------------------------------------------------------------------
;; closure analysis typed conversion

(define (legacy-local-key->local-id key fallback-fid)
  (or (legacy-local-ref->local-id key fallback-fid)
      (ci:make-local-id fallback-fid
                        (ci:make-local-key 'anonymous 0)
                        'anonymous)))

(define (legacy-closure-context->typed ctx
                                       #:fallback-function-id [fallback-fid #f]
                                       #:local-id-table [table #f]
                                       #:candidate-keys [candidate-keys '()])
  (define (key->lid key)
    (cond
      [(and (hash? table) (hash-has-key? table key)) (hash-ref table key)]
      [(and (hash? table)
            (pair? key)
            (eq? (car key) 'local-ref)
            (hash-has-key? table (list 'local-key (cadr key) (caddr key))))
       (hash-ref table (list 'local-key (cadr key) (caddr key)))]
      [else (legacy-local-key->local-id key fallback-fid)]))
  ;; closure.rkt keeps its context accessors private; enumerate candidate local
  ;; keys from the parsed AST table and query the exported predicates.
  (define keys
    (remove-duplicates
     (append candidate-keys
             (if (hash? table) (hash-keys table) '()))
     equal?))
  (define (key-is-local? k)
    (and (pair? k) (eq? (car k) 'local-ref)))
  (define boxed
    (for/list ([k (in-list (filter key-is-local? keys))]
               #:when (ccl:closure-boxed? ctx k))
      (key->lid k)))
  (define mutated
    (for/list ([k (in-list (filter key-is-local? keys))]
               #:when (ccl:closure-mutated? ctx k))
      (key->lid k)))
  ;; Deterministic order: compat entries are already source order.
  (define lambdas
    (for/list ([entry (in-list (ccl:closure-entries ctx))])
      (define info (ccl:lambda-entry-info entry))
      (scheme-lambda-info
       #f
       (legacy-label->core-label (ccl:lambda-info-label info))
       (for/list ([k (in-list (ccl:lambda-info-free-keys info))])
         (key->lid k)))))
  (define case-lambdas
    (for/list ([entry (in-list (ccl:closure-case-entries ctx))])
      (define info (ccl:case-lambda-entry-info entry))
      (scheme-case-lambda-info
       (legacy-label->core-label (ccl:case-lambda-info-label info))
       (for/list ([k (in-list (ccl:case-lambda-info-free-keys info))])
         (key->lid k))
       (for/list ([cl (in-list (ccl:case-lambda-info-clauses info))])
         (scheme-case-clause-info
          (ccl:case-clause-info-index cl)
          (legacy-label->core-label (ccl:case-clause-info-label cl))
          (ccl:case-clause-info-arity cl)
          (ccl:case-clause-info-rest? cl)
          #f)))))
  (scheme-closure-info boxed mutated lambdas case-lambdas))

;; ---------------------------------------------------------------------------
;; scheme metadata

(define (legacy-meta-flag->typed flag)
  (cond
    [(and (pair? flag) (eq? (car flag) 'arity)
          (>= (length flag) 3)
          (symbol? (cadr flag))
          (exact-integer? (caddr flag)))
     (scheme-meta-arity (eq? (cadr flag) 'rest) (caddr flag))]
    [(and (pair? flag) (eq? (car flag) 'case-lambda)
          (>= (length flag) 5))
     (scheme-meta-case-lambda
      (legacy-label->core-label (cadr flag))
      (caddr flag)
      (cadddr flag)
      (not (zero? (car (cddddr flag)))))]
    [else (scheme-meta-other (datum->opaque flag))]))

(define (typed-meta-flag->legacy flag)
  (cond
    [(scheme-meta-arity? flag)
     (list 'arity
           (if (scheme-meta-arity-rest? flag) 'rest 'fixed)
           (scheme-meta-arity-required flag))]
    [(scheme-meta-case-lambda? flag)
     (list 'case-lambda
           (core-label->legacy-label (scheme-meta-case-lambda-owner flag))
           (scheme-meta-case-lambda-index flag)
           (scheme-meta-case-lambda-min-arity flag)
           (if (scheme-meta-case-lambda-rest? flag) 1 0))]
    [(scheme-meta-other? flag)
     (opaque->datum (scheme-meta-other-opaque flag))]
    [else flag]))

(define (legacy-scheme-meta->typed m)
  (cond
    [(not m) #f]
    [(scheme-function-meta? m) m]
    [(and (pair? m) (eq? (car m) 'scheme))
     (define (field key default)
       (define p (assq key (cdr m)))
       (if p (cadr p) default))
     (define flags (field 'flags '()))
     (scheme-function-meta
      (field 'n-param 0)
      (field 'n-env 0)
      (for/list ([f (in-list flags)]) (legacy-meta-flag->typed f)))]
    [else (scheme-meta-other (datum->opaque m))]))

(define (typed-scheme-meta->legacy m)
  (cond
    [(not m) #f]
    [(c:tagged-list? m 'scheme) m]
    [(scheme-function-meta? m)
     (list 'scheme
           (list 'n-param (scheme-function-meta-n-param m))
           (list 'n-env (scheme-function-meta-n-env m))
           (list 'flags
                 (for/list ([f (in-list (scheme-function-meta-flags m))])
                   (typed-meta-flag->legacy f))))]
    [(scheme-meta-other? m) (opaque->datum (scheme-meta-other-opaque m))]
    [else m]))

(define scheme-meta->typed legacy-scheme-meta->typed)
(define scheme-meta->legacy typed-scheme-meta->legacy)

;; ---------------------------------------------------------------------------
;; core IR operand / instruction conversion

(define (legacy-operand? x)
  (and (pair? x)
       (pair? (cdr x))
       (memq (car x) '(v s g c i p))))

(define (legacy-operand->core-operand x)
  (case (car x)
    [(v) (cir:make-vreg-operand (cadr x))]
    [(s) (cir:make-slot-operand (cadr x))]
    [(g) (cir:make-global-operand (legacy-label->core-label (cadr x)))]
    [(c) (cir:make-code-operand (legacy-label->core-label (cadr x)))]
    [(i) (cir:make-imm-operand (cadr x))]
    [(p) (cir:make-preg-operand (cadr x))]
    [else (error 'legacy-operand->core-operand "bad operand ~s" x)]))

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
    [else (error 'core-operand->legacy-operand "not a core operand: ~s" op)]))

(define (conv-operand-arg x)
  (cond
    [(not x) #f]
    [(cir:operand? x) x]
    [(legacy-operand? x) (legacy-operand->core-operand x)]
    [else (datum->opaque x)]))

(define (conv-opcode-arg x)
  (cond
    [(scheme-opcode? x) x]
    [(symbol? x) (scheme-opcode x)]
    [else (datum->opaque x)]))

(define (conv-type-arg x)
  (cond
    [(ct:core-type? x) x]
    [(legacy-lower-type? x) (legacy-type->core-type x)]
    [else (datum->opaque x)]))

(define (conv-label-arg x)
  (if (ci:label? x) x (legacy-label->core-label x)))

(define (legacy-boundary-sig->typed sig)
  (scheme-boundary-call-sig
   (for/list ([s (in-list (if (list? sig) sig '()))])
     (cond
       [(and (pair? s) (= 2 (length s)))
        (scheme-boundary-shape (car s) (cadr s))]
       [(pair? s)
        (scheme-boundary-shape (car s) #f)]
       [else (scheme-boundary-shape s #f)]))))

(define (typed-boundary-sig->legacy sig)
  (for/list ([s (in-list (scheme-boundary-call-sig-shapes sig))])
    (if (scheme-boundary-shape-width s)
        (list (scheme-boundary-shape-kind s)
              (scheme-boundary-shape-width s))
        (list (scheme-boundary-shape-kind s)))))

(define (legacy-boundary-flags->typed flags)
  (scheme-boundary-call-flags
   (cond
     [(and (pair? flags) (symbol? (car flags))) (car flags)]
     [(and (pair? flags) (= 1 (length flags))) (car flags)]
     [else (datum->opaque flags)])))

(define (typed-boundary-flags->legacy flags)
  (define k (scheme-boundary-call-flags-kind flags))
  (cond
    [(symbol? k) (list k)]
    [(opaque-node? k) (opaque->datum k)]
    [else (list k)]))

(define (legacy-instr-args->core-operands op args)
  (define n (length args))
  (define (ref i) (list-ref args i))
  (define (conv-list xs) (for/list ([x (in-list xs)]) (conv-operand-arg x)))
  (define (prefix-operands n*)
    (conv-list (for/list ([i (in-range n*)]) (ref i))))
  (case op
    [(const)
     (conv-list args)]
    [(binop cmp)
     (if (pair? args)
         (cons (conv-opcode-arg (car args)) (conv-list (cdr args)))
         '())]
    [(load store)
     (if (pair? args)
         (cons (conv-type-arg (car args)) (conv-list (cdr args)))
         '())]
    [(global-get global-set alloc tailcall trap resume-point resume-jump)
     (conv-list args)]
    [(state-get)
     (if (>= n 1)
         (cons (conv-opcode-arg (ref 0)) (conv-list (cdr args)))
         '())]
    [(safepoint jump)
     (for/list ([a (in-list args)]) (conv-label-arg a))]
    [(brz brnz)
     (if (= n 3)
         (list (conv-operand-arg (ref 0))
               (conv-label-arg (ref 1))
               (conv-label-arg (ref 2)))
         (map conv-operand-arg args))]
    [(app app-list tailcall-app tailcall-app-list)
     (if (>= n 1)
         (append (conv-list (drop-right args 1))
                 (list (conv-label-arg (last args))))
         '())]
    [(call)
     (if (>= n 2)
         (let* ([dst (ref 0)]
                [code (ref 1)]
                [rest (if (>= n 3) (cddr args) '())]
                [middle (if (pair? rest) (drop-right rest 1) '())]
                [ret (and (pair? rest) (last rest))])
           (append (list (conv-operand-arg dst)
                         (conv-operand-arg code))
                   (conv-list middle)
                   (if ret (list (conv-label-arg ret)) '())))
         (conv-list args))]
    [(boundary-call)
     (if (>= n 7)
         (let* ([dst (ref 0)]
                [target (ref 1)]
                [sig (ref 2)]
                [flags (ref 3)]
                [state-param (ref 4)]
                [state (ref 5)]
                [middle (for/list ([i (in-range 6 (sub1 n))]) (ref i))]
                [ret (ref (sub1 n))])
           (append
            (list (conv-operand-arg dst)
                  (conv-operand-arg target)
                  (legacy-boundary-sig->typed sig)
                  (legacy-boundary-flags->typed flags)
                  (conv-operand-arg state-param)
                  (conv-operand-arg state))
            (conv-list middle)
            (list (conv-label-arg ret))))
         ;; Malformed boundary call: preserve shape via typed opaque operands.
         (map datum->opaque args))]
    [(asm)
     ;; Legacy asm operands are profiled field lists; preserve them as a typed
     ;; opaque tree so reverse conversion reconstructs the exact legacy shape.
     (map datum->opaque args)]
    [else
     (map (lambda (a)
            (cond
              [(cir:operand? a) a]
              [(legacy-operand? a) (legacy-operand->core-operand a)]
              [(legacy-lower-type? a) (legacy-type->core-type a)]
              [else (datum->opaque a)]))
          args)]))

(define (legacy-instr->core-instr i)
  (define op (ocore:core-instr-op i))
  (define origin (legacy-src->core-origin (ocore:core-instr-src i)))
  (define args (ocore:core-instr-args i))
  (cir:make-core-instr op origin (legacy-instr-args->core-operands op args)))

(define (legacy-instr->core-term i)
  (define ci (legacy-instr->core-instr i))
  (cir:make-core-term (cir:core-instr-op ci)
                      (cir:core-instr-origin ci)
                      (cir:core-instr-operands ci)))

(define (new-arg->legacy-arg arg)
  (cond
    [(cir:operand? arg) (core-operand->legacy-operand arg)]
    [(ct:core-type? arg) (core-type->legacy-type arg)]
    [(ci:label? arg) (core-label->legacy-label arg)]
    [(scheme-opcode? arg) (scheme-opcode-name arg)]
    [(scheme-boundary-call-sig? arg) (typed-boundary-sig->legacy arg)]
    [(scheme-boundary-call-flags? arg) (typed-boundary-flags->legacy arg)]
    [(opaque-node? arg) (opaque->datum arg)]
    [(scheme-boundary-ref? arg)
     (core-label->legacy-label (scheme-boundary-ref-label arg))]
    [(scheme-prim-arg? arg) (scheme-prim-arg-ast-id arg)]
    [else arg]))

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
  (define src (core-origin->legacy-srcloc origin))
  (cons op (cons src (map new-arg->legacy-arg operands))))

(define (legacy-core-block->core-block b)
  (cir:make-core-block
   (legacy-label->core-label (ocore:core-block-label b))
   (for/list ([i (in-list (ocore:core-block-instrs b))])
     (legacy-instr->core-instr i))
   (let ([t (ocore:core-block-term b)])
     (and t (legacy-instr->core-term t)))
   (legacy-src->core-srcloc (ocore:core-block-src b))))

(define (core-block->legacy-block b)
  (ocore:make-core-block
   (core-label->legacy-label (cir:core-block-label b))
   (for/list ([i (in-list (cir:core-block-instrs b))])
     (core-instr->legacy-instr i))
   (let ([t (cir:core-block-term b)])
     (and t (core-instr->legacy-instr t)))
   (core-srcloc->legacy-srcloc (cir:core-block-srcloc b))))

(define (legacy-core-vreg->core-vreg v fid)
  (define key (ocore:core-vreg-key v))
  (cir:make-core-vreg
   (ocore:core-vreg-id v)
   (legacy-type->core-type (ocore:core-vreg-type v))
   (ocore:core-vreg-kind v)
   (ocore:core-vreg-name v)
   (and key (legacy-plan-ref->core key fid))))

(define (core-vreg->legacy-vreg v)
  (ocore:make-core-vreg
   (cir:core-vreg-id v)
   (core-type->legacy-type (cir:core-vreg-type v))
   (cir:core-vreg-kind v)
   (cir:core-vreg-name v)
   (let ([k (cir:core-vreg-key v)])
     (and k (core-plan-ref->legacy k)))))

(define (legacy-core-slot->core-slot s)
  (cir:make-core-slot
   (ocore:core-slot-id s)
   (legacy-type->core-type (ocore:core-slot-type s))
   (ocore:core-slot-kind s)
   (ocore:core-slot-name s)
   #f))

(define (core-slot->legacy-slot s)
  (ocore:make-core-slot
   (cir:core-slot-id s)
   (core-type->legacy-type (cir:core-slot-type s))
   (cir:core-slot-kind s)
   (cir:core-slot-name s)))

(define (legacy-core-fun->core-function lf fid)
  (cir:make-core-function
   fid
   (legacy-label->core-label (ocore:core-fun-label lf))
   (ocore:core-fun-name lf)
   (for/list ([p (in-list (ocore:core-fun-params lf))])
     (cir:make-core-param (ocore:core-param-slot p)))
   (legacy-type->core-type (ocore:core-fun-ret lf))
   (for/list ([v (in-list (ocore:core-fun-vregs lf))])
     (legacy-core-vreg->core-vreg v fid))
   (for/list ([s (in-list (ocore:core-fun-slots lf))])
     (legacy-core-slot->core-slot s))
   (legacy-label->core-label (ocore:core-fun-entry lf))
   (for/list ([b (in-list (ocore:core-fun-blocks lf))])
     (legacy-core-block->core-block b))
   (legacy-src->core-srcloc (ocore:core-fun-src lf))
   (legacy-scheme-meta->typed (ocore:core-fun-meta lf))))

(define (core-function->legacy-core-fun cf)
  (ocore:make-core-fun
   (core-label->legacy-label (cir:core-function-label cf))
   (cir:core-function-name cf)
   (for/list ([p (in-list (cir:core-function-params cf))])
     (ocore:make-core-param (cir:core-param-slot-id p)))
   (core-type->legacy-type (cir:core-function-ret-type cf))
   (for/list ([v (in-list (cir:core-function-vregs cf))])
     (core-vreg->legacy-vreg v))
   (for/list ([s (in-list (cir:core-function-slots cf))])
     (core-slot->legacy-slot s))
   (core-label->legacy-label (cir:core-function-entry-block cf))
   (for/list ([b (in-list (cir:core-function-blocks cf))])
     (core-block->legacy-block b))
   (core-srcloc->legacy-srcloc (cir:core-function-srcloc cf))
   (typed-scheme-meta->legacy (cir:core-function-meta cf))))

(define (bytes-value->bytes x)
  (cond
    [(bytes? x) x]
    [(list? x) (list->bytes x)]
    [else (list->bytes '())]))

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
     (cir:make-init-bytes (bytes-value->bytes (cadr init)))]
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

(define (legacy-core-global->core-global lg gid)
  (cir:make-core-global
   gid
   (legacy-label->core-label (ocore:core-global-label lg))
   (legacy-type->core-type (ocore:core-global-type lg))
   (legacy-init->core-init (ocore:core-global-init lg))
   #f))

(define (core-global->legacy-core-global cg)
  (ocore:make-core-global
   (core-label->legacy-label (cir:core-global-label cg))
   (core-type->legacy-type (cir:core-global-type cg))
   (core-init->legacy-init (cir:core-global-init cg))))

(define (synthetic-label-symbol-id module-id legacy-label kind)
  (define chain (legacy-label-chain legacy-label))
  (ci:make-symbol-id
   module-id
   kind
   'runtime
   (string->symbol (format "~s" chain))))

(define (synthetic-label-function-id module-id legacy-label)
  (ci:make-function-id
   module-id
   (synthetic-label-symbol-id module-id legacy-label 'value)))

(define (synthetic-label-global-id module-id legacy-label)
  (ci:make-global-id
   module-id
   (synthetic-label-symbol-id module-id legacy-label 'value)))

(define (lexical-label-key label)
  (label-chain->key (legacy-label-chain label)))

(define (legacy-core-module->core-parts
         legacy-module module-id
         #:function-id-for-label [fid-for-label #f]
         #:global-id-for-label [gid-for-label #f]
         #:entry-label [entry-label #f]
         #:image-init-label [image-init-label #f])
  (define lfuns (ocore:core-module-funs legacy-module))
  (define lglobals (ocore:core-module-globals legacy-module))
  (define funs
    (for/list ([lf (in-list lfuns)])
      (define label (ocore:core-fun-label lf))
      (define fid
        (or (and fid-for-label (fid-for-label label))
            (synthetic-label-function-id module-id label)))
      (cons fid (legacy-core-fun->core-function lf fid))))
  (define globals
    (for/list ([lg (in-list lglobals)])
      (define label (ocore:core-global-label lg))
      (define gid
        (or (and gid-for-label (gid-for-label label))
            (synthetic-label-global-id module-id label)))
      (cons gid (legacy-core-global->core-global lg gid))))
  (define entry-label*
    (cond
      [(not entry-label) #f]
      [(ci:label? entry-label) entry-label]
      [else (legacy-label->core-label entry-label)]))
  (define image-init-label*
    (cond
      [(not image-init-label) #f]
      [(ci:label? image-init-label) image-init-label]
      [else (legacy-label->core-label image-init-label)]))
  (define index
    (cir:make-core-module-index
     module-id
     (map car globals)
     (map car funs)
     entry-label*
     image-init-label*))
  (values index globals funs))

(define (core-parts->legacy-core-module path globals funs)
  (ocore:make-core-module
   path
   (for/list ([p (in-list globals)])
     (core-global->legacy-core-global (cdr p)))
   (for/list ([p (in-list funs)])
     (core-function->legacy-core-fun (cdr p)))))

;; ---------------------------------------------------------------------------
;; S4 handoff: reconstruct legacy combined scheme core module from store

(define (program-key-of pci fallback)
  (define pid (cm:program-core-index-program-id pci))
  (cond
    [(ci:program-id? pid) (ci:program-id-key pid)]
    [(ci:program-id? fallback) (ci:program-id-key fallback)]
    [else (if pid pid fallback)]))

(define (store->legacy-scheme-core-module store program-id)
  (define pci (ci:store-get store program-id 'program/core-index))
  (unless pci
    (error 'store->legacy-scheme-core-module
           "missing program/core-index facet for ~s"
           (if (ci:entity-id? program-id)
               (ci:entity-id->datum program-id)
               program-id)))
  (define gids (cm:program-core-index-global-ids pci))
  (define fids (cm:program-core-index-function-ids pci))
  (define legacy-globals
    (for/list ([gid (in-list gids)])
      (define g (ci:store-get store gid 'global/core))
      (unless g
        (error 'store->legacy-scheme-core-module
               "missing global/core facet for ~s"
               (ci:entity-id->datum gid)))
      (core-global->legacy-core-global g)))
  (define legacy-funs
    (for/list ([fid (in-list fids)])
      (define f (ci:store-get store fid 'function/core))
      (unless f
        (error 'store->legacy-scheme-core-module
               "missing function/core facet for ~s"
               (ci:entity-id->datum fid)))
      (core-function->legacy-core-fun f)))
  (define path (program-key-of pci program-id))
  (ocore:make-core-module path legacy-globals legacy-funs))

(define (store->legacy-scheme-module-core store module-id)
  (define mci (ci:store-get store module-id 'module/core))
  (unless mci
    (error 'store->legacy-scheme-module-core
           "missing module/core facet for ~s"
           (ci:entity-id->datum module-id)))
  (define gids
    (cond
      [(cir:core-module-index? mci) (cir:core-module-index-global-ids mci)]
      [(cm:module-core-index? mci) (cm:module-core-index-global-ids mci)]
      [else '()]))
  (define fids
    (cond
      [(cir:core-module-index? mci) (cir:core-module-index-function-ids mci)]
      [(cm:module-core-index? mci) (cm:module-core-index-function-ids mci)]
      [else '()]))
  (ocore:make-core-module
   (ci:module-id-path module-id)
   (for/list ([gid (in-list gids)])
     (core-global->legacy-core-global (ci:store-get store gid 'global/core)))
   (for/list ([fid (in-list fids)])
     (core-function->legacy-core-fun (ci:store-get store fid 'function/core)))))

;; ---------------------------------------------------------------------------
;; rt-providers conversion (legacy or S3 typed manifest)

(define (typed-or-legacy-boundary-entry->legacy e)
  (cond
    [(cman:boundary-entry? e) e]
    [(srec:scheme-boundary-entry? e)
     (cman:make-boundary-entry
      (srec:scheme-boundary-entry-symbol e)
      (srec:scheme-boundary-entry-args e)
      (srec:scheme-boundary-entry-ret e)
      (srec:scheme-boundary-entry-state-param e)
      (srec:scheme-boundary-entry-flags e))]
    [(srec:scheme-runtime-helper-entry? e)
     (cman:make-boundary-entry
      (srec:scheme-runtime-helper-entry-symbol e)
      (srec:scheme-runtime-helper-entry-args e)
      (srec:scheme-runtime-helper-entry-ret e)
      (srec:scheme-runtime-helper-entry-state-param e)
      (srec:scheme-runtime-helper-entry-flags e))]
    [else e]))

(define (rt-provider->legacy provider)
  (cond
    [(cman:scheme-boundary-manifest? provider)
     provider]
    [(srec:scheme-boundary-manifest? provider)
     (cman:make-scheme-boundary-manifest
      (for/list ([e (in-list (srec:scheme-boundary-manifest-entries provider))])
        (typed-or-legacy-boundary-entry->legacy e)))]
    [(cman:boundary-entry? provider)
     (cman:make-scheme-boundary-manifest (list provider))]
    [(or (srec:scheme-boundary-entry? provider)
         (srec:scheme-runtime-helper-entry? provider))
     (cman:make-scheme-boundary-manifest
      (list (typed-or-legacy-boundary-entry->legacy provider)))]
    [(list? provider)
     (cman:make-scheme-boundary-manifest
      (for/list ([e (in-list provider)])
        (typed-or-legacy-boundary-entry->legacy e)))]
    [else provider]))

(define (normalize-rt-providers->legacy rt-providers)
  (cond
    [(hash? rt-providers)
     (for/hash ([(k v) (in-hash rt-providers)])
       (values k (rt-provider->legacy v)))]
    [else rt-providers]))
