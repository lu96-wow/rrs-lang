#lang racket/base

;; rt declaration pass.
;;
;; Input: one expanded macro-module (language-facing syntax) plus optional
;; imported value/type bindings.  Output: printable `rt-declarations` data.
;;
;; Rules:
;;   * module-level names are letrec: all function/type/global names are
;;     installed before bodies are parsed;
;;   * value and type spaces are separate;
;;   * duplicate definitions are errors unless wrapped in `replace`;
;;   * function labels are deterministic `(path name)` chains;
;;   * struct/layout-struct are nominal types with explicit layout data.
;;
;; Form classification lives in `declare/forms.rkt`, type/struct parsing in
;; `declare/types.rkt`, and provide/entry resolution in `declare/provides.rkt`.

(provide
 declare-rt-module
 module-entry-function
 parse-type-syntax
 normalize-rt-module-forms
 effective-module-forms
 form-function-header
 form-variable-decl
 form-const-decl)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "types.rkt"
         "names.rkt"
         "errors.rkt"
         "declare/forms.rkt"
         "declare/types.rkt"
         "declare/provides.rkt")

;; ---------------------------------------------------------------------------
;; hname / binding helpers

(define (install-binding! world scopes space name payload hname replace? src form)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (rt-fail 'rt-declare
                              (format "duplicate ~a binding: ~a"
                                      space name)
                              (stx->datum form) src))])
    (add-binding! world scopes space name
                  (make-binding 'variable payload hname)
                  phase-runtime replace?)))

(define (new-module-hname space path name id base-scope defined-table)
  (define base-stx (stx name base-scope #f (hash)))
  (define defined-sym (choose-defined-sym id base-stx defined-table))
  (make-module-hname space path phase-runtime defined-sym name))

(define (fun-label path name)
  (append (if (symbol? path) (list path) path) (list name)))

;; ---------------------------------------------------------------------------
;; declaration entry

(define (key-datum->hname space key spelling)
  (cond
    [(hname? key) key]
    [(and (tagged-list? key 'module-ref) (= 4 (length key)))
     (hname space
            (make-module-id (cadr key) (caddr key) (cadddr key))
            spelling)]
    [else (hname space key spelling)]))

(define (declare-rt-module macro-module
                           #:imports [imports '()]
                           #:scope-world [scope-world (make-scope-world)])
  (with-rt-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define module-scope (macro-module-scope macro-module))
     (define raw-forms (macro-module-syntax macro-module))
     (define forms (effective-module-forms raw-forms))
     (define src-of (lambda (f) (syntax-src f)))

     (define bundle? (rt-imports? imports))
     (define import-bindings
       (if bundle? (rt-imports-bindings imports) imports))
     (define import-funs (if bundle? (rt-imports-funs imports) '()))
     (define import-globals (if bundle? (rt-imports-globals imports) '()))
     (define import-consts (if bundle? (rt-imports-consts imports) '()))
     (define import-types (if bundle? (rt-imports-types imports) '()))
     (define import-structs (if bundle? (rt-imports-structs imports) '()))
     (define import-boundaries (if bundle? (rt-imports-boundaries imports) '()))

     ;; 0) install imported bindings: each entry is
     ;; (local-name space key payload), or a legacy (name space hname payload).
     (for ([imp (in-list import-bindings)])
       (define name (car imp))
       (define space (cadr imp))
       (define key-or-hname (caddr imp))
       (define payload (cadddr imp))
       (define hn (key-datum->hname space key-or-hname name))
       (install-binding! scope-world module-scope space name payload hn #f #f 'import))

     ;; 1) collect headers in source order
     (define fun-headers-rev '())
     (define var-decls-rev '())
     (define const-forms-rev '())
     (define type-forms-rev '())
     (define provide-forms-rev '())
     (define boundary-forms-rev '())
     (for ([f (in-list forms)])
       (cond
         [(boundary-export-form? f)
          (set! boundary-forms-rev (cons f boundary-forms-rev))]
         [(protocol-form? f)
          (when (eq? (syntax-head-symbol f) 'provide)
            (set! provide-forms-rev (cons f provide-forms-rev)))]
         [(type-form? f)
          (set! type-forms-rev (cons f type-forms-rev))]
         [(form-function-header f)
          => (lambda (h) (set! fun-headers-rev (cons (cons h f) fun-headers-rev)))]
         [(form-variable-decl f)
          => (lambda (v) (set! var-decls-rev (cons (cons v f) var-decls-rev)))]
         [(form-const-decl f)
          => (lambda (c) (set! const-forms-rev (cons (cons c f) const-forms-rev)))]
         [(eq? (syntax-head-symbol f) 'define-const)
          (rt-fail 'rt-declare
                   "define-const expects (define-const ((type) name) init)"
                   (stx->datum f) (src-of f))]
         [else
          (rt-fail 'rt-declare
                   (format "unsupported module-level form: ~a"
                           (stx->datum f))
                   (stx->datum f) (src-of f))]))
     (define fun-headers (reverse fun-headers-rev))
     (define var-decls (reverse var-decls-rev))
     (define const-forms (reverse const-forms-rev))
     (define type-forms (reverse type-forms-rev))
     (define provide-forms (reverse provide-forms-rev))

     ;; 2) assign function identities/labels and install value bindings
     (define value-defined-table (make-hash))
     (define fun-by-key (make-hash))
     ;; Imported functions only need (key label) while parsing local type forms
     ;; and lambda-ptr targets; resolve-provides filters records by length.
     (for ([fd (in-list import-funs)])
       (hash-set! fun-by-key (fun-decl-key fd)
                  (list (fun-decl-key fd) (fun-decl-label fd) fd)))
     (define fun-headers*
       (for/list ([pair (in-list fun-headers)])
         (define h (car pair))
         (define form (cdr pair))
         (match-define (list 'header name-id formals ret body) h)
         (define name (stx-e name-id))
         (when (reserved-user-name? name-id)
           (rt-fail 'rt-declare
                    (format "reserved #% identifier cannot be bound: ~a" name)
                    (stx->datum form) (src-of form)))
         (define hn (new-module-hname 'value path name name-id module-scope
                                      value-defined-table))
         (define key (hname->datum hn))
         (define label (fun-label path name))
         (install-binding! scope-world (stx-scopes name-id) 'value name
                           (make-rt-binding 'procedure key #f)
                           hn #f (src-of form) form)
         (define rec (list key label name name-id formals ret body form))
         (hash-set! fun-by-key key rec)
         rec))

     ;; 2.5) parse source-level boundary exports against local functions
     (define boundary-param-kinds '(fixnum boolean raw addr))
     (define boundary-ret-kinds '(fixnum boolean raw addr void))
     (define boundary-flag-kinds '(leaf may-gc?))
     (define fun-rec-by-name (make-hash))
     (for ([rec (in-list fun-headers*)])
       (hash-set! fun-rec-by-name (caddr rec) rec))
     (define boundary-specs
       (for/list ([f (in-list (reverse boundary-forms-rev))])
         (define es (syntax-list-elements f))
         (define src (src-of f))
         (unless (and es (memq (length es) '(4 5)) (identifier? (cadr es)))
           (rt-fail 'rt-declare
                    "boundary-export expects (boundary-export name (param ...) ret [flags])"
                    (stx->datum f) src))
         (define name (stx-e (cadr es)))
         (define params-el (syntax-list-elements (caddr es)))
         (unless (list? params-el)
           (rt-fail 'rt-declare "boundary-export parameters must be a list"
                    (stx->datum f) src))
         (define params (map stx-e params-el))
         (unless (andmap symbol? params)
           (rt-fail 'rt-declare "boundary-export parameter kinds must be symbols"
                    (stx->datum f) src))
         (for ([p (in-list params)])
           (unless (memq p boundary-param-kinds)
             (rt-fail 'rt-declare
                      (format "unknown boundary parameter kind: ~a" p)
                      (stx->datum f) src)))
         (define ret-id (cadddr es))
         (unless (identifier? ret-id)
           (rt-fail 'rt-declare "boundary-export result kind must be a symbol"
                    (stx->datum f) src))
         (define ret (stx-e ret-id))
         (unless (memq ret boundary-ret-kinds)
           (rt-fail 'rt-declare
                    (format "unknown boundary result kind: ~a" ret)
                    (stx->datum f) src))
         (define flags
           (if (= (length es) 5)
               (let ([fel (syntax-list-elements (list-ref es 4))])
                 (unless (list? fel)
                   (rt-fail 'rt-declare
                            "boundary-export flags must be a list"
                            (stx->datum f) src))
                 (map stx-e fel))
               '()))
         (unless (andmap symbol? flags)
           (rt-fail 'rt-declare "boundary-export flags must be symbols"
                    (stx->datum f) src))
         (for ([fl (in-list flags)])
           (unless (memq fl boundary-flag-kinds)
             (rt-fail 'rt-declare
                      (format "unknown boundary flag: ~a" fl)
                      (stx->datum f) src)))
         (when (and (memq 'leaf flags) (memq 'may-gc? flags))
           (rt-fail 'rt-declare
                    "boundary-export cannot be both leaf and may-gc?"
                    (stx->datum f) src))
         (define rec (hash-ref fun-rec-by-name name #f))
         (unless rec
           (rt-fail 'rt-declare
                    (format "boundary-export target is not a local function: ~a"
                            name)
                    (stx->datum f) src))
         (define formals (list-ref rec 4))
         (unless (= (length formals) (length params))
           (rt-fail 'rt-declare
                    (format "boundary-export ~a declares ~a params but function ~a has ~a formals"
                            name (length params) name (length formals))
                    (stx->datum f) src))
         (list name (car rec) (cadr rec) params ret flags)))
     (define boundary-spec-by-key
       (for/hash ([spec (in-list boundary-specs)])
         (values (cadr spec) spec)))

     ;; 3) assign type names and install type placeholders
     (define type-defined-table (make-hash))
     (define type-env (make-hash))       ; key -> type
     (for ([td (in-list import-types)])
       (when (type-decl? td)
         (hash-set! type-env (type-decl-key td) (type-decl-type td))))
     (define structs (append import-structs '()))
     (define type-entries
       (for/list ([f (in-list type-forms)])
         (define name-id (cadr (syntax-list-elements f)))
         (unless (identifier? name-id)
           (rt-fail 'rt-declare "type name must be an identifier"
                    (stx->datum f) (src-of f)))
         (define name (stx-e name-id))
         (when (reserved-user-name? name-id)
           (rt-fail 'rt-declare
                    (format "reserved #% identifier cannot be bound: ~a" name)
                    (stx->datum f) (src-of f)))
         (define hn (new-module-hname 'type path name name-id module-scope
                                      type-defined-table))
         (define key (hname->datum hn))
         (install-binding! scope-world (stx-scopes name-id) 'type name
                           (make-rt-binding 'type-ref key #f)
                           hn #f (src-of f) f)
         (list name-id name key hn f)))

     ;; Preinstall all local struct type names as identity placeholders so
     ;; lambda-ptr signatures can mention types while struct layouts are still
     ;; being resolved.  Actual layout dependency ordering uses parsed-type-keys.
     (for ([entry (in-list type-entries)])
       (define key (list-ref entry 2))
       (hash-set! type-env key (list 'struct key)))
     (define parsed-type-keys (make-hash))
     (for ([td (in-list import-types)])
       (when (type-decl? td)
         (hash-set! parsed-type-keys (type-decl-key td) #t)))

     ;; 4) parse type forms in dependency order
     (define (lookup-type-key id)
       (define b (resolve scope-world id phase-runtime 'type (lambda (_p _s _n) #f)))
       (cond
         [(eq? b 'ambiguous)
          (rt-fail 'rt-declare "ambiguous type name" (stx->datum id) (src-of id))]
         [(binding? b)
          (define p (binding-payload b))
          (cond
            [(rt-type-ref-binding? p) (rt-binding-key p)]
            [(rt-type-binding? p) (rt-binding-key p)]
            [else (hname->datum (binding-hname b))])]
         [else #f]))

     (define fun-sig-cache (make-hash))
     (define fun-sig-busy (make-hash))

     (define (parse-type-expr-syntax t)
       (parse-type-syntax t lookup-type-key type-env fun-by-key scope-world
                          fun-signature-of))

     (define (rec-fun-decl rec)
       (cond
         [(and (list? rec) (>= (length rec) 9)
               (fun-decl? (list-ref rec 8)))
          (list-ref rec 8)]
         [(and (list? rec) (= (length rec) 3)
               (fun-decl? (list-ref rec 2)))
          (list-ref rec 2)]
         [else #f]))

     (define (fun-signature-of key)
       (or (hash-ref fun-sig-cache key #f)
           (let ([rec (hash-ref fun-by-key key #f)])
             (cond
               [(not rec) #f]
               [(rec-fun-decl rec)
                => (lambda (fd)
                     (define sig
                       (list (fun-decl-param-types fd) (fun-decl-ret fd)))
                     (hash-set! fun-sig-cache key sig)
                     sig)]
               [(hash-has-key? fun-sig-busy key)
                (rt-fail 'rt-declare
                         "recursive lambda-ptr signature"
                         key #f)]
               [else
                ;; Local header before step 5:
                ;; (key label name name-id formals ret body form)
                (define formals (list-ref rec 4))
                (define ret (list-ref rec 5))
                (hash-set! fun-sig-busy key #t)
                (dynamic-wind
                  void
                  (lambda ()
                    (define ptypes
                      (for/list ([fm (in-list (syntax-list-elements formals))])
                        (match (syntax-list-elements fm)
                          [(list t v) (parse-type-expr-syntax t)]
                          [_ (rt-fail 'rt-declare "bad formal"
                                      (stx->datum fm) (syntax-src fm))])))
                    (define rtype (parse-type-expr-syntax ret))
                    (define sig (list ptypes rtype))
                    (hash-set! fun-sig-cache key sig)
                    sig)
                  (lambda () (hash-remove! fun-sig-busy key)))]))))

     (define (type-dep-ready? dep)
       (or (builtin-type-name? (stx-e dep))
           (and (lookup-type-key dep)
                (hash-has-key? parsed-type-keys (lookup-type-key dep)))))

     (define pending type-entries)
     (let loop ([pending pending])
       (unless (null? pending)
         (define-values (ready rest)
           (partition
            (lambda (entry)
              (define f (list-ref entry 4))
              (for/and ([d (in-list (type-form-deps f))])
                (type-dep-ready? d)))
            pending))
         (when (null? ready)
           (rt-fail 'rt-declare
                    (format "unresolved or recursive type declarations: ~a"
                            (map cadr pending))
                    (map (lambda (e) (stx->datum (list-ref e 4))) pending)))
         (for ([entry (in-list ready)])
           (define name-id (list-ref entry 0))
           (define name (list-ref entry 1))
           (define key (list-ref entry 2))
           (define f (list-ref entry 4))
           (define-values (t sd)
             (parse-struct-form f name key lookup-type-key type-env
                                fun-by-key structs scope-world fun-signature-of))
           (hash-set! type-env key t)
           (hash-set! parsed-type-keys key #t)
           (set! structs (append structs (list sd))))
         (loop rest)))

     (define types
       (for/list ([entry (in-list type-entries)])
         (define key (list-ref entry 2))
         (make-type-decl key (list-ref entry 1) (hash-ref type-env key))))

     ;; 5) function signatures
     (define fun-decls
       (for/list ([rec (in-list fun-headers*)])
         (match-define (list key label name name-id formals ret body form) rec)
         (define formal-types
           (for/list ([fm (in-list formals)])
             (match (syntax-list-elements fm)
               [(list t v)
                (unless (identifier? v)
                  (rt-fail 'rt-declare "formal name must be an identifier"
                           (stx->datum fm) (src-of fm)))
                (parse-type-expr-syntax t)]
               [_ (rt-fail 'rt-declare "bad formal" (stx->datum fm) (src-of fm))])))
         (define ret-t (parse-type-expr-syntax ret))
         (define spec (hash-ref boundary-spec-by-key key #f))
         (define formal-types*
           (if spec
               ;; Boundary-exported functions omit the hidden ABI
               ;; boundary-state formal in source; declare always adds it so
               ;; frame layout and call arity match the boundary ABI.
               (append formal-types (list (make-bnum 64 #f)))
               formal-types))
         (define fd (make-fun-decl key label ret-t formal-types*))
         (hash-set! fun-by-key key (list key label name name-id formals ret body form fd))
         (hash-set! fun-sig-cache key (list formal-types* ret-t))
         fd))

     (define local-boundary-decls
       (for/list ([spec (in-list boundary-specs)])
         (match-define (list name key label params ret flags) spec)
         (make-boundary-decl key name label params ret flags)))

     ;; 5.5) compile-time constants
     (define local-const-decls
       (for/list ([pair (in-list const-forms)])
         (define c (car pair))
         (define form (cdr pair))
         (match-define (list 'const name-id type-syn init-syn) c)
         (define name (stx-e name-id))
         (when (reserved-user-name? name-id)
           (rt-fail 'rt-declare
                    (format "reserved #% identifier cannot be bound: ~a" name)
                    (stx->datum form) (src-of form)))
         (define t (parse-type-expr-syntax type-syn))
         (unless (or (type-bnum? t) (type-bool? t) (type-char? t))
           (rt-fail 'rt-declare
                    (format "constant type must be an immediate scalar (integer/bool/char): ~a"
                            (type->string t))
                    (stx->datum form) (src-of form)))
         (define hn (new-module-hname 'value path name name-id module-scope
                                      value-defined-table))
         (define key (hname->datum hn))
         (install-binding! scope-world (stx-scopes name-id) 'value name
                           (make-rt-binding 'const key t)
                           hn #f (src-of form) form)
         (make-const-decl key name t)))

     ;; 6) module variables (globals)
     (define global-decls
       (for/list ([pair (in-list var-decls)])
         (define v (car pair))
         (define form (cdr pair))
         (match-define (list 'var name-id type-syn init-syn) v)
         (define name (stx-e name-id))
         (when (reserved-user-name? name-id)
           (rt-fail 'rt-declare
                    (format "reserved #% identifier cannot be bound: ~a" name)
                    (stx->datum form) (src-of form)))
         (define t (parse-type-expr-syntax type-syn))
         (define hn (new-module-hname 'value path name name-id module-scope
                                      value-defined-table))
         (define key (hname->datum hn))
         (install-binding! scope-world (stx-scopes name-id) 'value name
                           (make-rt-binding 'value key t)
                           hn #f (src-of form) form)
         (make-global-decl key (fun-label path name) t)))

     ;; 7) provide projection (local definitions + imported re-exports)
     (define exports
       (resolve-provides provide-forms fun-by-key global-decls type-entries
                         import-bindings local-const-decls))

     ;; 8) assemble declarations: local definitions first, then imported
     ;; declarations needed by parse/check/lower.  Exports remain local.
     (define import-decls
       (for/list ([imp (in-list import-bindings)])
         (define key (caddr imp))
         (make-import-decl (car imp) (cadr imp)
                           (if (hname? key) (hname->datum key) key))))
     (define all-funs (append fun-decls import-funs))
     (define all-globals (append global-decls import-globals))
     (define all-consts (append local-const-decls import-consts))
     (define all-types (append types import-types))

     (define all-boundaries (append local-boundary-decls import-boundaries))
     (values
      (make-rt-declarations path all-funs all-globals
                            structs all-types exports import-decls
                            all-boundaries all-consts)
      '()))))
