#lang racket/base

;; rt parser: macro-module syntax -> typed struct AST (type checking is a
;; separate pass in check.rkt).  Supports module-level global definitions
;; `(define (type name) init)`, simple require/provide, and provider-first
;; multi-module merging.

(provide parse-rt-module/raw parse-rt-program/raw
         primitive-arity primitive-arities)

(require racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/topo.rkt"
         "../../macro/model.rkt"
         "ast.rkt")

;; ---------------------------------------------------------------------------
;; raw module/definition records

(struct raw-function-def (name formals ret body-stx source-stx) #:transparent)
(struct raw-global-def (name type init-stx source-stx) #:transparent)
(struct raw-module-info
  (path module source-stx requires provides functions globals decls)
  #:transparent)

(define (parse-error who msg form)
  (raise-syntax-error who msg form))

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (normalize-path-datum d)
  (cond
    [(module-path? d) (normalize-path-datum (module-path->datum d))]
    [(list? d) d]
    [else (list d)]))

(define (parse-type who id form)
  (unless (identifier? id)
    (parse-error who (format "expected type symbol, got ~s" (stx->datum id)) form))
  (define d (stx-e id))
  (case d
    [(s64 b64 bool void) d]
    [else (parse-error who (format "unsupported rt type: ~s" d) form)]))

(define (parse-param who stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (car els) stx))
  (define name-id (cadr els))
  (unless (identifier? name-id)
    (parse-error who "parameter name must be a symbol" stx))
  (define name (stx-e name-id))
  (rt-param ty name))

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2) (/ . 2) (rem . 2) (neg . 1)
    (= . 2) (!= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)
    (land . 2) (lor . 2) (lnot . 1)
    (band . 2) (bor . 2) (bxor . 2) (bnot . 1)
    (shl . 2) (shr . 2) (sar . 2)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

;; ---------------------------------------------------------------------------
;; expressions

;; ctx = (list local-env function-sigs global-types)
(define (ctx-locals ctx) (car ctx))
(define (ctx-sigs ctx) (cadr ctx))
(define (ctx-globals ctx) (caddr ctx))

(define (parse-expr who stx ctx)
  (define (expr x) (parse-expr who x ctx))
  (cond
    [(exact-integer? (stx-e stx)) (rt-int (stx-e stx))]
    [(boolean? (stx-e stx)) (rt-bool (stx-e stx))]
    [(identifier? stx)
     (define name (stx-e stx))
     (define local-ty (hash-ref (ctx-locals ctx) name #f))
     (cond
       [local-ty (rt-var name local-ty)]
       [else
        (define global-ty (hash-ref (ctx-globals ctx) name #f))
        (if global-ty
            (rt-global-ref name global-ty)
            (parse-error who (format "unbound rt variable: ~a" name) stx))])]
    [(and (syntax-pair? stx) (identifier? (syntax-car stx)))
     (define els (stx-elems who stx))
     (define head (stx-e (car els)))
     (case head
       [(return)
        (define args (cdr els))
        (cond
          [(null? args) (rt-return #f)]
          [(= (length args) 1) (rt-return (expr (car args)))]
          [else (parse-error who "malformed return" stx)])]
       [(begin)
        (define args (cdr els))
        (cond
          [(null? args) (rt-void)]
          [(null? (cdr args)) (expr (car args))]
          [else
           (rt-begin
            (list->vector (for/list ([e (in-list args)]) (expr e))))])]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (rt-if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(let) (parse-let who stx ctx)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place-id (cadr els))
        (unless (identifier? place-id)
          (parse-error who "set! only supports variable place" place-id))
        (define place (stx-e place-id))
        (define local-ty (hash-ref (ctx-locals ctx) place #f))
        (cond
          [local-ty (rt-set! place (expr (caddr els)) local-ty)]
          [else
           (define global-ty (hash-ref (ctx-globals ctx) place #f))
           (if global-ty
               (rt-global-set! place (expr (caddr els)) global-ty)
               (parse-error who (format "set! of unbound variable: ~a" place)
                            place-id))])]
       [else
        (cond
          [(primitive-arity head)
           => (lambda (arity)
                (define args (cdr els))
                (unless (= (length args) arity)
                  (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
                (rt-prim head
                         (list->vector
                          (for/list ([e (in-list args)]) (expr e)))))]
          [(hash-has-key? (ctx-sigs ctx) head)
           (define sig (hash-ref (ctx-sigs ctx) head))
           (define args (cdr els))
           (unless (= (length args) (length (car sig)))
             (parse-error who
                          (format "function ~a expects ~a args"
                                  head (length (car sig))) stx))
           (rt-call head
                    (list->vector (for/list ([e (in-list args)]) (expr e)))
                    (cdr sig))]
          [else
           (parse-error who (format "unbound rt function: ~a" head) stx)])])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" (stx->datum stx)) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (>= (length els) 2)
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (hash-copy (ctx-locals ctx)))
  (define parsed-rev '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (car lhs-els) b))
    (define name-id (cadr lhs-els))
    (unless (identifier? name-id)
      (parse-error who "let binding name must be a symbol" b))
    (define name-s (stx-e name-id))
    (define init (parse-expr who (cadr b-els)
                             (list env (ctx-sigs ctx) (ctx-globals ctx))))
    (hash-set! env name-s ty)
    (set! parsed-rev (cons (rt-let-binding name-s ty init) parsed-rev)))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (list env (ctx-sigs ctx) (ctx-globals ctx)))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (rt-let (list->vector (reverse parsed-rev))
          (list->vector body-exprs)))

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
          (identifier? (car head-els))
          (memq (stx-e (car head-els)) '(s64 b64 bool void)))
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
     (define formals (for/list ([p (in-list (cdr head-els))]) (parse-param who p)))
     (define ret (parse-type who (caddr els) (caddr els)))
     (define body-stx (cdddr els))
     (unless (pair? body-stx)
       (parse-error who "function body must be non-empty" stx))
     (raw-function-def name (list->vector formals) ret body-stx stx)]
    [else
     (parse-error who "expected (define (name formals) ret body ...) or (define (type name) init)"
                  stx)]))

(define (parse-require-form who form)
  (define els (stx-elems who form))
  (append*
   (for/list ([spec (in-list (cdr els))])
     (define d (stx->datum spec))
     (cond
       [(symbol? d) (list (list d))]
       [(and (pair? d) (andmap symbol? d)) (list d)]
       [else
        ;; Ignore complex phase/multi specs in the v0 rt subset.
        '()]))))

(define (parse-provide-form who form)
  (define els (stx-elems who form))
  (for/list ([spec (in-list (cdr els))])
    (define d (stx->datum spec))
    (cond
      [(symbol? d) d]
      [(and (pair? d) (= (length d) 3) (eq? (car d) 'rename)
            (symbol? (caddr d)))
       (caddr d)]
      [else
       (parse-error who (format "unsupported rt provide spec: ~s" d) spec)])))

(define (parse-module-raw module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define path-datum
    (normalize-path-datum (module-path->datum (macro-module-path module))))
  (define forms (vector->list (macro-module-syntax module)))
  (define requires-rev '())
  (define provides-rev '())
  (define functions-rev '())
  (define globals-rev '())
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (cond
      [(eq? h 'require)
       (set! requires-rev
             (append (parse-require-form who f) requires-rev))]
      [(eq? h 'provide)
       (set! provides-rev
             (append (parse-provide-form who f) provides-rev))]
      [(eq? h 'define)
       (define d (parse-define who f))
       (cond
         [(raw-function-def? d)
          (set! functions-rev (cons d functions-rev))]
         [else
          (set! globals-rev (cons d globals-rev))])]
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
               (cons 'function
                     (cons (map rt-param-type (vector->list (raw-function-def-formals d)))
                           (raw-function-def-ret d)))))
  (for ([d (in-list globals)])
    (define name (raw-global-def-name d))
    (when (hash-has-key? decls name)
      (parse-error who (format "duplicate rt definition: ~a" name)
                   (raw-global-def-source-stx d)))
    (hash-set! decls name (cons 'global (raw-global-def-type d))))
  (raw-module-info path-datum module (macro-module-source-form module)
                   (remove-duplicates (reverse requires-rev))
                   (remove-duplicates (reverse provides-rev))
                   (list->vector functions)
                   (list->vector globals)
                   decls))

;; ---------------------------------------------------------------------------
;; module graph ordering and program assembly

(define (module-init-name path-datum)
  (define parts
    (for/list ([p (in-list path-datum)])
      (if (symbol? p) (symbol->string p) (format "~a" p))))
  (string->symbol (string-append "rt_module_init_" (string-join parts "_"))))

(define (parse-raw-program raw-infos entry-key)
  (define who 'rt-parse)
  (define default-key (list '#%rt-default-syntax))
  (define by-key (make-hash))
  (for ([info (in-list raw-infos)])
    (define key (raw-module-info-path info))
    (when (hash-has-key? by-key key)
      (parse-error who (format "duplicate rt module: ~a" key)
                   (raw-module-info-source-stx info)))
    (hash-set! by-key key info))
  ;; Resolve requires to user rt modules, ignoring the injected default syntax.
  (define deps-by-key (make-hash))
  (for ([info (in-list raw-infos)])
    (define key (raw-module-info-path info))
    (define deps
      (for/list ([r (in-list (raw-module-info-requires info))]
                 #:unless (equal? r default-key))
        (cond
          [(hash-has-key? by-key r)
           (unless (equal? r key)
             r)]
          [else
           (parse-error who
                        (format "module ~a requires unknown rt module ~a"
                                key r)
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
  (define parsed-by-key (make-hash))
  (for ([key (in-list ordered-keys)])
    (define info (hash-ref by-key key))
    (define visible (make-hash))
    (for ([(name decl) (in-hash (raw-module-info-decls info))])
      (hash-set! visible name decl))
    (for ([dep-key (in-list (hash-ref deps-by-key key))])
      (define dep (hash-ref by-key dep-key))
      (for ([export (in-list (raw-module-info-provides dep))])
        (define decl (hash-ref (raw-module-info-decls dep) export #f))
        (unless decl
          (parse-error who
                       (format "module ~a provides undefined binding ~a"
                               dep-key export)
                       (raw-module-info-source-stx dep)))
        (define old (hash-ref visible export #f))
        (when (and old (not (equal? old decl)))
          (parse-error who
                       (format "binding ~a conflicts in module ~a" export key)
                       (raw-module-info-source-stx info)))
        (hash-set! visible export decl)))
    (define sigs (make-hash))
    (define globals-env (make-hash))
    (for ([(name decl) (in-hash visible)])
      (case (car decl)
        [(function) (hash-set! sigs name (cdr decl))]
        [(global) (hash-set! globals-env name (cdr decl))]))
    (define empty-locals (make-hash))
    (define parsed-globals
      (for/list ([d (in-vector (raw-module-info-globals info))])
        (define name (raw-global-def-name d))
        (define ty (raw-global-def-type d))
        (define init (parse-expr who (raw-global-def-init-stx d)
                                 (list empty-locals sigs globals-env)))
        (rt-global name ty init)))
    (define parsed-functions
      (for/list ([d (in-vector (raw-module-info-functions info))])
        (define name (raw-function-def-name d))
        (define params (raw-function-def-formals d))
        (define ret (raw-function-def-ret d))
        (define locals (make-hash))
        (for ([p (in-vector params)])
          (hash-set! locals (rt-param-name p) (rt-param-type p)))
        (define body
          (for/list ([e (in-list (raw-function-def-body-stx d))])
            (parse-expr who e (list locals sigs globals-env))))
        (rt-function name params ret (list->vector body))))
    (hash-set! parsed-by-key key
               (cons (list->vector parsed-functions)
                     (list->vector parsed-globals))))
  ;; Merge modules in provider-first order.
  (define modules
    (for/vector ([key (in-list ordered-keys)])
      (define parsed (hash-ref parsed-by-key key))
      (rt-module key (module-init-name key) (cdr parsed))))
  (define functions
    (list->vector
     (append* (for/list ([key (in-list ordered-keys)])
                (vector->list (car (hash-ref parsed-by-key key)))))))
  (define globals
    (list->vector
     (append* (for/list ([key (in-list ordered-keys)])
                (vector->list (cdr (hash-ref parsed-by-key key)))))))
  (define entry-parsed
    (or (hash-ref parsed-by-key entry-key #f)
        (parse-error who
                     (format "entry rt module not found: ~a" entry-key)
                     #f)))
  (define entry-fns (car entry-parsed))
  (when (zero? (vector-length entry-fns))
    (parse-error who "entry rt module must define at least one function" #f))
  (rt-program (rt-function-name (vector-ref entry-fns 0))
              functions globals modules))

(define (parse-rt-module/raw module)
  (define info (parse-module-raw module))
  (parse-raw-program (list info) (raw-module-info-path info)))

(define (parse-rt-program/raw modules entry-path)
  (define who 'rt-parse)
  (define rt-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
  (define default-path (datum->module-path '#%rt-default-syntax))
  (define user-modules
    (filter (lambda (m)
              (not (module-path=? (macro-module-path m) default-path)))
            rt-mods))
  (unless (pair? user-modules)
    (error who "no rt module to compile"))
  (define raw-infos (map parse-module-raw user-modules))
  (define entry-key
    (cond
      [entry-path
       (define ep (normalize-path-datum
                   (if (module-path? entry-path)
                       (module-path->datum entry-path)
                       (module-path->datum (datum->module-path entry-path)))))
       (unless (for/or ([info (in-list raw-infos)])
                 (equal? (raw-module-info-path info) ep))
         (error who "entry module not found: ~s" entry-path))
       ep]
      [else (raw-module-info-path (car (reverse raw-infos))) ]))
  (parse-raw-program raw-infos entry-key))
