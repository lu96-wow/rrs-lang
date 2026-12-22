#lang racket/base

;; rt declaration pass: module interface, binding identity, struct/signature
;; declarations, exports/imports and entry.  It consumes macro-module syntax and
;; produces a declared program whose function/global bodies are still syntax;
;; parse.rkt then lowers bodies to raw AST and check.rkt to typed AST.

(provide (struct-out binding-decl-function)
         (struct-out binding-decl-global)
         (struct-out decl-global)
         (struct-out decl-function)
         (struct-out declared-module)
         (struct-out declared-program)
         (struct-out rt-binding)
         parse-type
         declare-rt-module
         declare-rt-program)

(require racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/topo.rkt"
         "../../macro/model.rkt"
         "raw-ast.rkt"
         "types.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; raw module/definition records

(struct raw-function-def (name formals ret body-stx source-stx) #:transparent)
(struct raw-global-def (name type init-stx source-stx) #:transparent)
(struct raw-module-info
  (path source-stx require-specs provide-specs functions globals decls def-order)
  #:transparent)

;; Module-level declared items carry their resolved module-scoped binding id
;; together with the source spelling used only for diagnostics/export lookup.
(struct decl-function (id source-name params ret body-stx source-stx) #:transparent)
(struct decl-global (id source-name type init-stx source-stx) #:transparent)
(struct declared-module (path init-name functions globals visible sigs)
  #:transparent)
(struct declared-program (entry modules) #:transparent)

;; A resolved runtime binding: `id` is the unique module-scoped symbol emitted
;; into AST/MIR/image labels; `decl` is the source-level declaration metadata
;; used by the type checker.
;; Declaration metadata is a variant struct, never a tagged list like
;; `(function params ret)`; printable views are only produced at dump time.
(struct binding-decl-function (params ret) #:transparent)
(struct binding-decl-global (type) #:transparent)

(struct rt-binding (id decl origin source-path) #:transparent)

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (normalize-module-path d)
  (cond
    [(module-path? d) d]
    [(or (symbol? d) (list? d)) (datum->module-path d)]
    [else (raise-argument-error 'normalize-module-path "module path" d)]))

(define (parse-type who ty-stx form)
  (cond
    [(identifier? ty-stx)
     (define d (stx-e ty-stx))
     (cond
       [(memq d rt-primitive-type-names) d]
       [else
        (parse-error who (format "unsupported rt type: ~s" d) ty-stx)])]
    [(syntax-pair? ty-stx)
     (define els (stx-elems who ty-stx))
     (define head (and (pair? els) (identifier? (car els)) (stx-e (car els))))
     (case head
       [(ptr)
        (unless (= (length els) 2)
          (parse-error who "ptr type must be (ptr type)" ty-stx))
        (ptr-type (parse-type who (cadr els) form))]
       [(array)
        (unless (= (length els) 3)
          (parse-error who "array type must be (array type n)" ty-stx))
        (define count (stx-e (caddr els)))
        (unless (and (exact-integer? count) (> count 0))
          (parse-error who "array length must be a positive integer" ty-stx))
        (array-type (parse-type who (cadr els) form) count)]
       [(vector)
        (unless (= (length els) 3)
          (parse-error who "vector type must be (vector type n)" ty-stx))
        (define count (stx-e (caddr els)))
        (unless (and (exact-integer? count) (> count 0))
          (parse-error who "vector length must be a positive integer" ty-stx))
        (vector-type (parse-type who (cadr els) form) count)]
       [(lambda-ptr)
        (unless (>= (length els) 3)
          (parse-error who "lambda-ptr type must be (lambda-ptr (type ...) ret)"
                       ty-stx))
        (define param-els (stx-elems who (cadr els)))
        (lambda-ptr-type
         (for/vector ([p (in-list param-els)])
           (parse-type who p form))
         (parse-type who (caddr els) form))]
       [(struct)
        (unless (= (length els) 2)
          (parse-error who "struct type must be (struct name)" ty-stx))
        (define id-stx (cadr els))
        (unless (identifier? id-stx)
          (parse-error who "struct type name must be a symbol" ty-stx))
        (struct-type (stx-e id-stx))]
       [else
        (parse-error who (format "unsupported rt type form: ~s"
                                 (stx->datum ty-stx))
                     ty-stx)])]
    [else
     (parse-error who (format "expected type, got ~s" (stx->datum ty-stx))
                  ty-stx)]))

(define (parse-param who id stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (car els) stx))
  (define name-id (cadr els))
  (unless (identifier? name-id)
    (parse-error who "parameter name must be a symbol" stx))
  (define name (stx-e name-id))
  (raw-param ty id name))

;; ---------------------------------------------------------------------------
;; scoped names / helper maps

(define (path-prefix path)
  (define datum (module-path->datum path))
  (string-join
   (for/list ([p (in-list datum)])
     (if (symbol? p) (symbol->string p) (format "~a" p)))
   "_"))

(define (scoped-id path name)
  (string->symbol (format "~a__~a" (path-prefix path) name)))

(define (module-init-name path)
  (define datum (module-path->datum path))
  (define parts
    (for/list ([p (in-list datum)])
      (if (symbol? p) (symbol->string p) (format "~a" p))))
  (string->symbol (string-append "rt_module_init_" (string-join parts "_"))))

(define default-path (datum->module-path '#%rt-default-syntax))

(define (default-path? p)
  (and (module-path? p) (module-path=? p default-path)))

(define (runtime-require-items specs)
  (filter (lambda (item) (phase=? (require-item-phase item) phase-runtime))
          (append*
           (for/list ([spec (in-list specs)])
             (require-spec-items spec phase-runtime)))))

(define (spec-paths spec)
  (require-spec-paths spec))

(define (spec-default-only? spec)
  (define ps (spec-paths spec))
  (and (pair? ps) (andmap default-path? ps)))

(define (binding-wrap-import path b)
  (rt-binding (rt-binding-id b) (rt-binding-decl b) 'imported path))


;; ---------------------------------------------------------------------------
;; definitions and modules

(define (parse-define who stx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 3)
               (identifier? (car els))
               (eq? (stx-e (car els)) 'define))
    (parse-error who "expected (define ...)" stx))
  (define head (cadr els))
  (define head-els (if (syntax-pair? head) (stx-elems who head) #f))
  (cond
    ;; value global: (define (type name) init)
    [(and head-els
          (= (length head-els) 2)
          (= (length els) 3)
          (identifier? (cadr head-els)))
     (define ty (parse-type who (car head-els) head))
     (define name-id (cadr head-els))
     (unless (identifier? name-id)
       (parse-error who "global name must be a symbol" head))
     (raw-global-def (stx-e name-id) ty (caddr els) stx)]
    ;; function: (define (name (type arg) ...) ret body ...)
    [(and head-els
          (pair? head-els)
          (identifier? (car head-els))
          (>= (length els) 4))
     (define name (stx-e (car head-els)))
     (define formals (for/list ([p (in-list (cdr head-els))] [i (in-naturals)]) (parse-param who i p)))
     (define seen-formals (make-hash))
     (for ([p (in-list formals)])
       (when (hash-has-key? seen-formals (raw-param-name p))
         (parse-error who (format "duplicate rt parameter: ~a" (raw-param-name p))
                      stx))
       (hash-set! seen-formals (raw-param-name p) #t))
     (define ret (parse-type who (caddr els) (caddr els)))
     (define body-stx (cdddr els))
     (unless (pair? body-stx)
       (parse-error who "function body must be non-empty" stx))
     (raw-function-def name (list->vector formals) ret body-stx stx)]
    [else
     (parse-error who "expected (define (name formals) ret body ...) or (define (type name) init)"
                  stx)]))

;; ---------------------------------------------------------------------------
;; module protocol resolution (value bindings)

(define (export-lookup exports name)
  (hash-ref exports name #f))

(define (lookup-exports who exports-by-key path)
  (define exports (hash-ref exports-by-key (module-path-key path) #f))
  (unless exports
    (parse-error who
                 (format "module ~a requires unknown rt module ~a"
                         who (module-path->datum path))
                 #f))
  exports)

(define (project-require-spec who spec exports-by-key)
  (cond
    [(req-path? spec)
     (define path (req-path-path spec))
     (define exports (lookup-exports who exports-by-key path))
     (for/list ([(name binding) (in-hash exports)])
       (cons name (binding-wrap-import path binding)))]
    [(req-rename? spec)
     (define path (req-rename-path spec))
     (define exports (lookup-exports who exports-by-key path))
     (for/list ([pr (in-list (req-rename-pairs spec))])
       (define old (car pr))
       (define new (cadr pr))
       (define old-name (name-spec-name old))
       (define binding (export-lookup exports old-name))
       (unless binding
         (parse-error who
                      (format "module ~a has no export ~a"
                              (module-path->datum path) old-name)
                      #f))
       (cons new (binding-wrap-import path binding)))]
    [(req-prefix? spec)
     (define prefix (req-prefix-prefix spec))
     (for/list ([p (in-list (project-require-spec who (req-prefix-inner spec)
                                                   exports-by-key))])
       (define name (string->symbol (format "~a~a" prefix (car p))))
       (cons name (cdr p)))]
    [(req-only? spec)
     (define path (req-only-path spec))
     (define exports (lookup-exports who exports-by-key path))
     (for/list ([n (in-list (req-only-names spec))])
       (define name (name-spec-name n))
       (define binding (export-lookup exports name))
       (unless binding
         (parse-error who
                      (format "module ~a has no export ~a"
                              (module-path->datum path) name)
                      #f))
       (cons name (binding-wrap-import path binding)))]
    [(req-except? spec)
     (define path (req-except-path spec))
     (define exports (lookup-exports who exports-by-key path))
     (define drop
       (for/list ([n (in-list (req-except-names spec))])
         (name-spec-name n)))
     (for/list ([(name binding) (in-hash exports)]
                #:unless (memq name drop))
       (cons name (binding-wrap-import path binding)))]
    [(req-for-phase? spec)
     (if (phase=? (req-for-phase-phase spec) phase-runtime)
         (append*
          (for/list ([inner (in-list (req-for-phase-specs spec))])
            (project-require-spec who inner exports-by-key)))
         '())]
    [else (raise-argument-error 'project-require-spec "require-spec?" spec)]))

(define (select-provide-spec who spec phase visible own-order import-order imported)
  (define (lookup-local name form)
    (define b (hash-ref visible name #f))
    (unless b
      (parse-error who (format "module provides undefined binding ~a" name) form))
    b)
  (cond
    [(provide-name? spec)
     (define space (provide-name-space spec))
     (define name (provide-name-id spec))
     (cond
       [(eq? space 'macro) '()]
       [else (list (cons name (lookup-local name spec)))])]
    [(provide-all-defined? spec)
     (for/list ([name (in-list own-order)])
       (cons name (hash-ref visible name)))]
    [(provide-all-from? spec)
     (define wanted (provide-all-from-paths spec))
     (define (wanted-source? p)
       (or (null? wanted)
           (for/or ([x (in-list wanted)]) (module-path=? x p))))
     (for/list ([name (in-list import-order)]
                #:when (let ([b (hash-ref visible name)])
                         (and (eq? (rt-binding-origin b) 'imported)
                              (wanted-source? (rt-binding-source-path b)))))
       (cons name (hash-ref visible name)))]
    [(provide-struct-out? spec)
     (parse-error who "struct-out is not supported by rt v0" spec)]
    [(provide-rename? spec)
     (append*
      (for/list ([pr (in-list (provide-rename-pairs spec))])
        (define selected (select-provide-spec who (car pr) phase visible
                                              own-order import-order imported))
        (define new-name (cadr pr))
        (unless (= (length selected) 1)
          (parse-error who
                       (format "rename-out expects exactly one binding, got ~a"
                               (length selected))
                       spec))
        (list (cons new-name (cdar selected)))))]
    [(provide-prefix? spec)
     (define prefix (provide-prefix-prefix spec))
     (append*
      (for/list ([sub (in-list (provide-prefix-specs spec))])
        (for/list ([p (in-list (select-provide-spec who sub phase visible
                                                     own-order import-order imported))])
          (cons (string->symbol (format "~a~a" prefix (car p))) (cdr p)))))]
    [(provide-except? spec)
     (define selected (select-provide-spec who (provide-except-inner spec) phase
                                           visible own-order import-order imported))
     (define drop
       (for/list ([n (in-list (provide-except-names spec))])
         (name-spec-name n)))
     (for/list ([p (in-list selected)] #:unless (memq (car p) drop)) p)]
    [(provide-for-phase? spec)
     (if (phase=? (provide-for-phase-phase spec) phase-runtime)
         (append*
          (for/list ([sub (in-list (provide-for-phase-specs spec))])
            (select-provide-spec who sub phase visible own-order import-order imported)))
         '())]
    [else (raise-argument-error 'select-provide-spec "provide-spec?" spec)]))

(define (materialize-provides who provide-specs visible own-order import-order
                              imported)
  (define out (make-hash))
  (for ([spec (in-list provide-specs)])
    (for ([p (in-list (select-provide-spec who spec phase-runtime visible
                                           own-order import-order imported))])
      (define name (car p))
      (define b (cdr p))
      (define old (hash-ref out name #f))
      (when (and old (not (eq? (rt-binding-id old) (rt-binding-id b))))
        (parse-error who (format "conflicting rt exports for ~a" name) spec))
      (hash-set! out name b)))
  out)

(define (parse-module-raw module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (rt-error who (format "expected macro-module, got ~s" module) #f))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define path (normalize-module-path (macro-module-path module)))
  (define forms (vector->list (macro-module-syntax module)))
  (define requires-rev '())
  (define provides-rev '())
  (define functions-rev '())
  (define globals-rev '())
  (define def-order-rev '())
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (cond
      [(eq? h 'require)
       (for ([s (in-list (parse-require-form f))])
         (set! requires-rev (cons s requires-rev)))]
      [(eq? h 'provide)
       (for ([s (in-list (parse-provide-form f))])
         (set! provides-rev (cons s provides-rev)))]
      [(eq? h 'define)
       (define d (parse-define who f))
       (cond
         [(raw-function-def? d)
          (set! functions-rev (cons d functions-rev))
          (set! def-order-rev (cons (raw-function-def-name d) def-order-rev))]
         [else
          (set! globals-rev (cons d globals-rev))
          (set! def-order-rev (cons (raw-global-def-name d) def-order-rev))])]
      [(memq h '(layout-bind bind-rt-entry))
       (parse-error who (format "unsupported rt protocol form: ~a" h) f)]
      [else
       (parse-error who (format "unsupported rt module form: ~a" h) f)]))
  (define functions (reverse functions-rev))
  (define globals (reverse globals-rev))
  (define decls (make-hash))
  (for ([d (in-list functions)])
    (define name (raw-function-def-name d))
    (when (hash-has-key? decls name)
      (parse-error who (format "duplicate rt definition: ~a" name)
                   (raw-function-def-source-stx d)))
    (hash-set! decls name
               (binding-decl-function
                (for/vector ([p (in-vector (raw-function-def-formals d))])
                  (raw-param-type p))
                (raw-function-def-ret d))))
  (for ([d (in-list globals)])
    (define name (raw-global-def-name d))
    (when (hash-has-key? decls name)
      (parse-error who (format "duplicate rt definition: ~a" name)
                   (raw-global-def-source-stx d)))
    (hash-set! decls name (binding-decl-global (raw-global-def-type d))))
  (raw-module-info path
                   (macro-module-source-form module)
                   (remove-duplicates (reverse requires-rev))
                   (reverse provides-rev)
                   (list->vector functions)
                   (list->vector globals)
                   decls
                   (reverse def-order-rev)))

;; ---------------------------------------------------------------------------
;; module graph ordering and declared-program assembly

(define (declared-raw-program raw-infos entry-key)
  (define who 'rt-parse)
  (define by-key (make-hash))
  (for ([info (in-list raw-infos)])
    (define key (raw-module-info-path info))
    (when (hash-has-key? by-key key)
      (parse-error who (format "duplicate rt module: ~a" key)
                   (raw-module-info-source-stx info)))
    (hash-set! by-key key info))
  ;; Runtime dependencies only; macro-phase requires are resolved by the macro
  ;; frontend and do not contribute rt value imports here.
  (define deps-by-key (make-hash))
  (for ([info (in-list raw-infos)])
    (define key (raw-module-info-path info))
    (define deps
      (for/list ([item (in-list (runtime-require-items
                                 (raw-module-info-require-specs info)))]
                 #:when (not (spec-default-only? (require-item-spec item)))
                 [dep (in-list (spec-paths (require-item-spec item)))]
                 #:unless (default-path? dep))
        (define dk (module-path-key dep))
        (cond
          [(hash-has-key? by-key dk)
           (unless (equal? dk key) dk)]
          [else
           (parse-error who
                        (format "module ~a requires unknown rt module ~a"
                                (module-path->datum key)
                                (module-path->datum dep))
                        (raw-module-info-source-stx info))])))
    (hash-set! deps-by-key key (remove-duplicates deps)))
  (define ordered-keys
    (topological-order
     (map raw-module-info-path raw-infos)
     (append*
      (for/list ([info (in-list raw-infos)])
        (define key (raw-module-info-path info))
        (for/list ([dep (in-list (hash-ref deps-by-key key))])
          (cons key dep))))
     #:error-name 'rt-parse
     #:error-kind 'module
     #:cycle-label "rt module require"))
  (define exports-by-key (make-hash))
  (define declared-by-key (make-hash))
  (for ([key (in-list ordered-keys)])
    (define info (hash-ref by-key key))
    (define path (raw-module-info-path info))
    (define own-order (raw-module-info-def-order info))
    ;; 1. Own definitions get unique module-scoped binding identities.
    (define own-bindings (make-hash))
    (for ([name (in-list own-order)])
      (define decl (hash-ref (raw-module-info-decls info) name))
      (hash-set! own-bindings name
                 (rt-binding (scoped-id path name) decl 'defined path)))
    ;; 2. Start the visible environment with own defs, then project runtime
    ;;    require specs from already-processed providers.
    (define visible (hash-copy own-bindings))
    (define import-order-rev '())
    (define imported '())
    (for ([item (in-list (runtime-require-items
                           (raw-module-info-require-specs info)))])
      (define spec (require-item-spec item))
      (unless (spec-default-only? spec)
        (for ([p (in-list (project-require-spec who spec exports-by-key))])
          (define local-name (car p))
          (define binding (cdr p))
          (define old (hash-ref visible local-name #f))
          (cond
            [(and old (eq? (rt-binding-id old) (rt-binding-id binding))) (void)]
            [old
             (parse-error who
                          (format "binding ~a conflicts in module ~a"
                                  local-name (module-path->datum path))
                          (raw-module-info-source-stx info))]
            [else
             (hash-set! visible local-name binding)
             (set! import-order-rev (cons local-name import-order-rev))
             (set! imported (cons (cons local-name binding) imported))]))))
    (define import-order (reverse import-order-rev))
    ;; 3. Resolve this module's provide specs against its visible environment.
    (define exports
      (materialize-provides who (raw-module-info-provide-specs info)
                            visible own-order import-order imported))
    (hash-set! exports-by-key key exports)
    ;; 4. Build source-name -> declaration tables for parsing/checking.
    (define sigs (make-hash))
    (for ([(name b) (in-hash visible)])
      (define decl (rt-binding-decl b))
      (cond
        [(binding-decl-function? decl)
         (hash-set! sigs name
                    (rt-signature (binding-decl-function-params decl)
                                  (binding-decl-function-ret decl)))]
        [else (void)]))
    ;; 5. Attach resolved module-scoped ids to declared globals/functions.
    (define decl-globals
      (for/vector ([d (in-vector (raw-module-info-globals info))])
        (define source-name (raw-global-def-name d))
        (define b (hash-ref visible source-name))
        (decl-global (rt-binding-id b) source-name
                     (raw-global-def-type d)
                     (raw-global-def-init-stx d)
                     (raw-global-def-source-stx d))))
    (define decl-functions
      (for/vector ([d (in-vector (raw-module-info-functions info))])
        (define source-name (raw-function-def-name d))
        (define b (hash-ref visible source-name))
        (decl-function (rt-binding-id b) source-name
                       (raw-function-def-formals d)
                       (raw-function-def-ret d)
                       (raw-function-def-body-stx d)
                       (raw-function-def-source-stx d))))
    (hash-set! declared-by-key key
               (declared-module path
                                (module-init-name path)
                                decl-functions
                                decl-globals
                                visible
                                sigs)))
  (define entry-declared
    (or (hash-ref declared-by-key entry-key #f)
        (parse-error who
                     (format "entry rt module not found: ~a" entry-key)
                     #f)))
  (define entry-fns (declared-module-functions entry-declared))
  (when (zero? (vector-length entry-fns))
    (parse-error who "entry rt module must define at least one function" #f))
  (declared-program (decl-function-id (vector-ref entry-fns 0))
                    (for/vector ([key (in-list ordered-keys)])
                      (hash-ref declared-by-key key))))

(define (declare-rt-module module)
  (run-rt-pass
   (lambda ()
     (define info (parse-module-raw module))
     (declared-raw-program (list info) (raw-module-info-path info)))))

(define (declare-rt-program modules entry-path)
  (run-rt-pass
   (lambda ()
     (define who 'rt-parse)
     (define rt-mods
       (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
     (define user-modules
       (filter (lambda (m)
                 (not (module-path=? (macro-module-path m) default-path)))
               rt-mods))
     (unless (pair? user-modules)
       (rt-error who "no rt module to compile" #f))
     (define raw-infos (map parse-module-raw user-modules))
     (define entry-key
       (cond
         [entry-path
          (define ep (normalize-module-path entry-path))
          (unless (for/or ([info (in-list raw-infos)])
                    (equal? (raw-module-info-path info) ep))
            (rt-error who (format "entry module not found: ~s" entry-path) #f))
          ep]
         [else (raw-module-info-path (car (reverse raw-infos)))]))
     (declared-raw-program raw-infos entry-key))))
