#lang racket/base

;; rt language frontend: macro-module -> typed struct AST.
;;
;; The AST uses struct variants (not lists); every node has a printable datum
;; view for diagnostics/dumps.  Static type checking happens before lowering.

(provide
 (struct-out rt-program)
 (struct-out rt-function)
 (struct-out rt-param)
 (struct-out rt-int)
 (struct-out rt-bool)
 (struct-out rt-void)
 (struct-out rt-var)
 (struct-out rt-prim)
 (struct-out rt-call)
 (struct-out rt-if)
 (struct-out rt-begin)
 (struct-out rt-let)
 (struct-out rt-let-binding)
 (struct-out rt-set!)
 (struct-out rt-return)
 parse-rt-program parse-rt-module
 rt-program->datum rt-function->datum rt-expr->datum)

(require racket/list
         racket/match
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt")

;; ---------------------------------------------------------------------------
;; AST structs

(struct rt-program (entry functions)
  #:property prop:printable
  (lambda (self) (rt-program->datum self)))
(struct rt-function (name params ret body)
  #:property prop:printable
  (lambda (self) (rt-function->datum self)))
(struct rt-param (type name)
  #:property prop:printable
  (lambda (self) (list 'rt-param (rt-param-type self) (rt-param-name self))))

(struct rt-int (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-bool (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-void ()
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-var (name type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-prim (op args)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-call (callee args ret)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-if (test then alt)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-begin (exprs)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-let (bindings body)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-let-binding (name type init)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-set! (name rhs type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-return (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))

;; ---------------------------------------------------------------------------
;; parsing helpers

(define protocol-heads '(require provide replace layout-bind bind-rt-entry))

(struct raw-function-def (name formals ret body-stx source-stx) #:transparent)

(define (parse-error who msg form)
  (raise-syntax-error who msg form))

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (parse-type who d form)
  (unless (symbol? d)
    (parse-error who (format "expected type symbol, got ~s" d) form))
  (case d
    [(s64 b64 bool void) d]
    [else (parse-error who (format "unsupported rt type: ~s" d) form)]))

(define (parse-param who stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (stx->datum (car els)) stx))
  (define name (stx->datum (cadr els)))
  (unless (symbol? name)
    (parse-error who "parameter name must be a symbol" stx))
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

;; ctx = (cons local-env function-sigs)
(define (parse-expr who stx ctx)
  (define d (stx->datum stx))
  (define (expr x) (parse-expr who x ctx))
  (cond
    [(exact-integer? d) (rt-int d)]
    [(boolean? d) (rt-bool d)]
    [(symbol? d)
     (define ty (hash-ref (car ctx) d #f))
     (unless ty
       (parse-error who (format "unbound rt variable: ~a" d) stx))
     (rt-var d ty)]
    [(and (pair? d) (symbol? (car d)))
     (define els (stx-elems who stx))
     (define head (car d))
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
        (define place (stx->datum (cadr els)))
        (unless (symbol? place)
          (parse-error who "set! only supports variable place" (cadr els)))
        (define ty (hash-ref (car ctx) place #f))
        (unless ty
          (parse-error who (format "set! of unbound variable: ~a" place) (cadr els)))
        (rt-set! place (expr (caddr els)) ty)]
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
          [(hash-has-key? (cdr ctx) head)
           (define sig (hash-ref (cdr ctx) head))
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
     (parse-error who (format "unsupported rt expression: ~s" d) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (>= (length els) 2)
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (hash-copy (car ctx)))
  (define parsed-rev '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (stx->datum (car lhs-els)) b))
    (define name-s (stx->datum (cadr lhs-els)))
    (unless (symbol? name-s)
      (parse-error who "let binding name must be a symbol" b))
    (define init (parse-expr who (cadr b-els) (cons env (cdr ctx))))
    (hash-set! env name-s ty)
    (set! parsed-rev (cons (rt-let-binding name-s ty init) parsed-rev)))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (cons env (cdr ctx)))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (rt-let (list->vector (reverse parsed-rev))
          (list->vector body-exprs)))

;; ---------------------------------------------------------------------------
;; type checking

(define (rt-type-error msg expr)
  (raise-syntax-error 'rt-check msg expr))

(define (rt-int-type? t) (memq t '(s64 b64)))

(define (rt-type-compatible? actual expected)
  (or (eq? actual expected)
      (and (eq? actual 'int-literal) (rt-int-type? expected))))

(define (rt-require-int who t expr)
  (unless (or (rt-int-type? t) (eq? t 'int-literal))
    (rt-type-error (format "~a expects an integer, got ~a" who t) expr)))
(define (rt-require-bool who t expr)
  (unless (eq? t 'bool)
    (rt-type-error (format "~a expects bool, got ~a" who t) expr)))

(define (rt-unify-int a b expr)
  (cond
    [(and (eq? a 'int-literal) (eq? b 'int-literal)) 'int-literal]
    [(eq? a 'int-literal)
     (if (rt-int-type? b) b (rt-type-error (format "integer expected, got ~a" b) expr))]
    [(eq? b 'int-literal)
     (if (rt-int-type? a) a (rt-type-error (format "integer expected, got ~a" a) expr))]
    [(eq? a b) a]
    [else (rt-type-error (format "integer types do not match: ~a and ~a" a b) expr)]))

(define (rt-unify-branch a b expr)
  (cond
    [(eq? a b) a]
    [(eq? a 'never) b]
    [(eq? b 'never) a]
    [(and (eq? a 'int-literal) (rt-int-type? b)) b]
    [(and (eq? b 'int-literal) (rt-int-type? a)) a]
    [else
     (rt-type-error (format "if branches have incompatible types: ~a and ~a" a b)
                    expr)]))

(define (check-rt-expr e env ret sigs)
  (match e
    [(rt-int n) 'int-literal]
    [(rt-bool b) 'bool]
    [(rt-void) 'void]
    [(rt-var name ty)
     (define bound (hash-ref env name #f))
     (unless (eq? bound ty)
       (rt-type-error (format "variable ~a has type ~a, expected ~a" name bound ty) e))
     ty]
    [(rt-prim op args)
     (define arg-types
       (for/list ([a (in-vector args)]) (check-rt-expr a env ret sigs)))
     (define (expect n)
       (unless (= (length arg-types) n)
         (rt-type-error (format "primitive ~a expects ~a arguments" op n) e)))
     (cond
       [(memq op '(neg bnot))
        (expect 1) (rt-require-int op (car arg-types) e) (car arg-types)]
       [(eq? op 'lnot)
        (expect 1) (rt-require-bool op (car arg-types) e) 'bool]
       [(memq op '(+ - * / rem band bor bxor))
        (expect 2)
        (rt-require-int op (car arg-types) e)
        (rt-require-int op (cadr arg-types) e)
        (rt-unify-int (car arg-types) (cadr arg-types) e)]
       [(memq op '(land lor))
        (expect 2)
        (rt-require-bool op (car arg-types) e)
        (rt-require-bool op (cadr arg-types) e)
        'bool]
       [(memq op '(shl shr sar))
        (expect 2)
        (rt-require-int op (car arg-types) e)
        (rt-require-int op (cadr arg-types) e)
        (if (eq? (car arg-types) 'int-literal) 'int-literal (car arg-types))]
       [(memq op '(= != < <= > >=))
        (expect 2)
        (rt-require-int op (car arg-types) e)
        (rt-require-int op (cadr arg-types) e)
        (rt-unify-int (car arg-types) (cadr arg-types) e)
        'bool]
       [else (rt-type-error (format "unsupported primitive in typecheck: ~a" op) e)])]
    [(rt-call name args call-ret)
     (define sig (hash-ref sigs name #f))
     (unless sig (rt-type-error (format "call to unknown function: ~a" name) e))
     (define params (car sig))
     (unless (= (length params) (vector-length args))
       (rt-type-error (format "function ~a expects ~a arguments, got ~a"
                              name (length params) (vector-length args)) e))
     (for ([a (in-vector args)] [expected (in-list params)])
       (define actual (check-rt-expr a env ret sigs))
       (unless (rt-type-compatible? actual expected)
         (rt-type-error (format "argument to ~a has type ~a, expected ~a"
                                name actual expected) e)))
     (unless (eq? call-ret (cdr sig))
       (rt-type-error (format "call result metadata for ~a is inconsistent" name) e))
     (cdr sig)]
    [(rt-if test then alt)
     (rt-require-bool 'if (check-rt-expr test env ret sigs) test)
     (rt-unify-branch (check-rt-expr then env ret sigs)
                      (check-rt-expr alt env ret sigs) e)]
    [(rt-begin exprs)
     (define types
       (for/list ([x (in-vector exprs)]) (check-rt-expr x env ret sigs)))
     (if (null? types) 'void (last types))]
    [(rt-let bindings body)
     (define env* (hash-copy env))
     (for ([b (in-vector bindings)])
       (define ty (rt-let-binding-type b))
       (define init (rt-let-binding-init b))
       (define actual (check-rt-expr init env* ret sigs))
       (unless (rt-type-compatible? actual ty)
         (rt-type-error (format "let binding ~a has type ~a, initializer is ~a"
                                (rt-let-binding-name b) ty actual) b))
       (hash-set! env* (rt-let-binding-name b) ty))
     (define types
       (for/list ([x (in-vector body)]) (check-rt-expr x env* ret sigs)))
     (if (null? types) 'void (last types))]
    [(rt-set! name rhs ty)
     (define actual (check-rt-expr rhs env ret sigs))
     (unless (rt-type-compatible? actual ty)
       (rt-type-error (format "set! of ~a expects ~a, got ~a" name ty actual) e))
     'void]
    [(rt-return #f)
     (unless (eq? ret 'void)
       (rt-type-error (format "(return) requires void return type, got ~a" ret) e))
     'never]
    [(rt-return value)
     (define actual (check-rt-expr value env ret sigs))
     (unless (rt-type-compatible? actual ret)
       (rt-type-error (format "return has type ~a, expected ~a" actual ret) e))
     'never]
    [_
     (rt-type-error (format "unsupported rt AST expression: ~s" e) e)]))

(define (check-rt-function f sigs)
  (define name (rt-function-name f))
  (define ret (rt-function-ret f))
  (define env (make-hash))
  (for ([p (in-vector (rt-function-params f))])
    (hash-set! env (rt-param-name p) (rt-param-type p)))
  (define body (rt-function-body f))
  (define types
    (for/list ([e (in-vector body)]) (check-rt-expr e env ret sigs)))
  (define last-type (and (pair? types) (last types)))
  (unless (or (eq? last-type 'never)
              (rt-type-compatible? last-type ret))
    (rt-type-error (format "function ~a body has type ~a, expected ~a"
                           name last-type ret)
                   f))
  (void))

;; ---------------------------------------------------------------------------
;; module parser

(define (parse-define who stx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 4) (eq? (stx->datum (car els)) 'define))
    (parse-error who "expected (define (name (type arg) ...) ret body ...)" stx))
  (define head (cadr els))
  (define head-els (stx-elems who head))
  (unless (and (pair? head-els) (symbol? (stx->datum (car head-els))))
    (parse-error who "function define head must be (name formals ...)" head))
  (define name (stx->datum (car head-els)))
  (define formals (for/list ([p (in-list (cdr head-els))]) (parse-param who p)))
  (define ret (parse-type who (stx->datum (caddr els)) (caddr els)))
  (define body-stx (cdddr els))
  (unless (pair? body-stx)
    (parse-error who "function body must be non-empty" stx))
  (raw-function-def name (list->vector formals) ret body-stx stx))

(define (parse-rt-module module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define forms (vector->list (macro-module-syntax module)))
  (define (protocol-head? f)
    (define h (syntax-head-symbol f))
    (and (memq h protocol-heads) #t))
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (when (memq h '(layout-bind bind-rt-entry))
      (parse-error who (format "unsupported rt protocol form: ~a" h) f)))
  (define defs
    (for/list ([f (in-list forms)] #:unless (protocol-head? f))
      (parse-define who f)))
  (define sigs (make-hash))
  (for ([d (in-list defs)])
    (define name (raw-function-def-name d))
    (when (hash-has-key? sigs name)
      (parse-error who (format "duplicate rt function: ~a" name)
                   (raw-function-def-source-stx d)))
    (hash-set! sigs name
               (cons (map rt-param-type (vector->list (raw-function-def-formals d)))
                     (raw-function-def-ret d))))
  (define functions
    (for/list ([d (in-list defs)])
      (define name (raw-function-def-name d))
      (define params (raw-function-def-formals d))
      (define ret (raw-function-def-ret d))
      (define env (make-hash))
      (for ([p (in-vector params)])
        (hash-set! env (rt-param-name p) (rt-param-type p)))
      (define body
        (for/list ([e (in-list (raw-function-def-body-stx d))])
          (parse-expr who e (cons env sigs))))
      (rt-function name params ret (list->vector body))))
  (when (null? functions)
    (parse-error who "rt module must define at least one function"
                 (macro-module-source-form module)))
  (for ([f (in-list functions)]) (check-rt-function f sigs))
  (rt-program (rt-function-name (car functions)) (list->vector functions)))

(define (parse-rt-program modules entry-path)
  (define rt-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
  (define default-path (datum->module-path '#%rt-default-syntax))
  (define user-rt
    (filter (lambda (m)
              (not (module-path=? (macro-module-path m) default-path)))
            rt-mods))
  (define entry-mod
    (cond
      [entry-path
       (define ep (datum->module-path entry-path))
       (or (for/first ([m (in-list rt-mods)]
                       #:when (module-path=? (macro-module-path m) ep))
             m)
           (error 'rt-parse "entry module not found: ~s"
                  (module-path->datum ep)))]
      [(pair? user-rt) (car (reverse user-rt))]
      [else (error 'rt-parse "no rt module to compile")]))
  (parse-rt-module entry-mod))

;; ---------------------------------------------------------------------------
;; printable datum views

(define (expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (rt-expr->datum e)))

(define (rt-expr->datum e)
  (cond
    [(rt-int? e) (list 'int (rt-int-value e))]
    [(rt-bool? e) (list 'bool (rt-bool-value e))]
    [(rt-void? e) (list 'void)]
    [(rt-var? e) (list 'var (rt-var-name e) (rt-var-type e))]
    [(rt-prim? e) (list 'prim (rt-prim-op e) (expr-list-datum (rt-prim-args e)))]
    [(rt-call? e) (list 'call (rt-call-callee e)
                        (expr-list-datum (rt-call-args e))
                        (rt-call-ret e))]
    [(rt-if? e) (list 'if (rt-expr->datum (rt-if-test e))
                      (rt-expr->datum (rt-if-then e))
                      (rt-expr->datum (rt-if-alt e)))]
    [(rt-begin? e) (list 'begin (expr-list-datum (rt-begin-exprs e)))]
    [(rt-let? e)
     (list 'let
           (for/list ([b (in-vector (rt-let-bindings e))])
             (list (rt-let-binding-name b)
                   (rt-let-binding-type b)
                   (rt-expr->datum (rt-let-binding-init b))))
           (expr-list-datum (rt-let-body e)))]
    [(rt-let-binding? e)
     (list 'binding (rt-let-binding-name e) (rt-let-binding-type e)
           (rt-expr->datum (rt-let-binding-init e)))]
    [(rt-set!? e) (list 'set! (rt-set!-name e)
                        (rt-expr->datum (rt-set!-rhs e))
                        (rt-set!-type e))]
    [(rt-return? e)
     (list 'return (and (rt-return-value e) (rt-expr->datum (rt-return-value e))))]
    [else (printable->datum e)]))

(define (rt-function->datum f)
  (list 'rt-function
        (list 'name (rt-function-name f))
        (list 'params (for/list ([p (in-vector (rt-function-params f))])
                        (list (rt-param-type p) (rt-param-name p))))
        (list 'ret (rt-function-ret f))
        (list 'body (expr-list-datum (rt-function-body f)))))

(define (rt-program->datum p)
  (list 'rt-program
        (list 'entry (rt-program-entry p))
        (list 'functions
              (for/list ([f (in-vector (rt-program-functions p))])
                (rt-function->datum f)))))
