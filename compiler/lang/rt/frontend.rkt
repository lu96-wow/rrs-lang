#lang racket/base

;; rt language frontend (first vertical slice).
;;
;; Accepts macro-expanded macro-modules for language `rt` and parses a small,
;; strictly typed subset into printable s-exp AST:
;;
;;   (rt-program
;;     (entry <function-name>)
;;     (functions (<rt-function> ...)))
;;
;;   (rt-function (name <symbol>)
;;                (params ((<type> <symbol>) ...))
;;                (ret <type>)
;;                (body <rt-expr> ...))
;;
;; Subset covers: scalar parameters/results, integer literals, bool literals,
;; direct calls, + - * / rem, comparisons, boolean/bitwise ops, if, begin,
;; sequential let with typed bindings, set!, return.
;;
;; Unsupported forms fail with an explicit syntax error; the full backa-style
;; rt surface will be added incrementally behind the same AST contract.

(provide
 parse-rt-program
 parse-rt-module
 rt-program? rt-program-entry rt-program-functions
 rt-function? rt-function-name rt-function-params rt-function-ret
 rt-function-body
 rt-expr?
 rt-type-scalar?)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt")

;; ---------------------------------------------------------------------------
;; AST accessors

(define (rt-program? x) (tagged-list? x 'rt-program))
(define (rt-program-entry p) (tagged-field p 'entry))
(define (rt-program-functions p) (tagged-field p 'functions))

(define (rt-function? x) (tagged-list? x 'rt-function))
(define (rt-function-name f) (tagged-field f 'name))
(define (rt-function-params f) (tagged-field f 'params))
(define (rt-function-ret f) (tagged-field f 'ret))
(define (rt-function-body f) (tagged-field f 'body))

(define (rt-expr? x)
  (and (pair? x) (memq (car x) '(int bool var void prim call if begin let set! return)) #t))

(define (rt-type-scalar? t)
  (memq t '(s64 b64 bool void))) ; bool/void used in AST only

;; ---------------------------------------------------------------------------
;; errors / helpers

(define (parse-error who msg form)
  (raise-syntax-error who msg form))

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (stx-datum x) (stx->datum x))

(define (parse-type who d form)
  (unless (symbol? d)
    (parse-error who (format "expected type symbol, got ~s" d) form))
  (case d
    [(s64 b64 bool void) d]
    [else (parse-error who (format "unsupported rt type in v0 subset: ~s" d) form)]))

(define (parse-param who stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (stx-datum (car els)) stx))
  (define name (stx-datum (cadr els)))
  (unless (symbol? name)
    (parse-error who "parameter name must be a symbol" stx))
  (list ty name))

(define (parse-formals who stx-elems)
  (for/list ([p (in-list stx-elems)])
    (parse-param who p)))

(define (parse-ret-type who stx)
  (parse-type who (stx-datum stx) stx))

;; ---------------------------------------------------------------------------
;; primitive signatures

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
;; expression parser
;;
;; ctx = (cons local-env function-sigs)
;;   local-env      : hash symbol -> type
;;   function-sigs  : hash symbol -> (list param-types . ret-type)

(define (parse-expr who stx ctx)
  (define d (stx-datum stx))
  (define (expr x) (parse-expr who x ctx))
  (cond
    [(exact-integer? d)
     (list 'int d)]
    [(boolean? d)
     (list 'bool d)]
    [(symbol? d)
     (unless (hash-has-key? (car ctx) d)
       (parse-error who (format "unbound rt variable: ~a" d) stx))
     (list 'var d (hash-ref (car ctx) d))]
    [(and (pair? d) (symbol? (car d)))
     (define els (stx-elems who stx))
     (define head (car d))
     (case head
       [(return)
        (define args (cdr els))
        (cond
          [(null? args) (list 'return #f)]
          [(= (length args) 1) (list 'return (expr (car args)))]
          [else (parse-error who "malformed return" stx)])]
       [(begin)
        (define args (cdr els))
        (cond
          [(null? args) (list 'void)]
          [(null? (cdr args)) (expr (car args))]
          [else (list 'begin (for/list ([e (in-list args)]) (expr e)))])]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (list 'if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(let)
        (parse-let who stx ctx)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place (stx-datum (cadr els)))
        (unless (symbol? place)
          (parse-error who "v0 set! only supports variable place" (cadr els)))
        (unless (hash-has-key? (car ctx) place)
          (parse-error who (format "set! of unbound variable: ~a" place) (cadr els)))
        (list 'set! place (expr (caddr els)) (hash-ref (car ctx) place))]
       [else
        (cond
          [(primitive-arity head)
           => (lambda (arity)
                (define args (cdr els))
                (unless (= (length args) arity)
                  (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
                (list 'prim head (for/list ([e (in-list args)]) (expr e))))]
          [(hash-has-key? (cdr ctx) head)
           (define sig (hash-ref (cdr ctx) head))
           (define args (cdr els))
           (unless (= (length args) (length (car sig)))
             (parse-error who (format "function ~a expects ~a args" head (length (car sig))) stx))
           (list 'call head (for/list ([e (in-list args)]) (expr e)) (cdr sig))]
          [else
           (parse-error who (format "unbound rt function: ~a" head) stx)])])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" d) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 2))
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (hash-copy (car ctx)))
  (define parsed-bindings-rev '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (stx-datum (car lhs-els)) b))
    (define name-s (stx-datum (cadr lhs-els)))
    (unless (symbol? name-s)
      (parse-error who "let binding name must be a symbol" b))
    (define init (parse-expr who (cadr b-els) (cons env (cdr ctx))))
    (hash-set! env name-s ty)
    (set! parsed-bindings-rev
          (cons (list name-s ty init) parsed-bindings-rev)))
  (define parsed-bindings (reverse parsed-bindings-rev))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (cons env (cdr ctx)))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (list 'let parsed-bindings body-exprs))

;; ---------------------------------------------------------------------------
;; type checking (v0 subset)
;;
;; The parser records explicit types on bindings, variables and calls.  This
;; pass enforces the static type contract before lowering: literal types are
;; checked against declared slots, calls against signatures, and returns
;; against the enclosing function result type.

(define (rt-type-error msg expr)
  (raise-syntax-error 'rt-check msg expr))

(define (rt-int-type? t)
  (memq t '(s64 b64)))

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
     (if (rt-int-type? b)
         b
         (rt-type-error (format "integer expected, got ~a" b) expr))]
    [(eq? b 'int-literal)
     (if (rt-int-type? a)
         a
         (rt-type-error (format "integer expected, got ~a" a) expr))]
    [(eq? a b) a]
    [else
     (rt-type-error (format "integer types do not match: ~a and ~a" a b) expr)]))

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
    [(list 'int n) 'int-literal]
    [(list 'bool b) 'bool]
    [(list 'void) 'void]
    [(list 'var name ty)
     (define bound (hash-ref env name #f))
     (unless (eq? bound ty)
       (rt-type-error (format "variable ~a has type ~a, expected ~a" name bound ty) e))
     ty]
    [(list 'prim op args)
     (define arg-types
       (for/list ([a (in-list args)]) (check-rt-expr a env ret sigs)))
     (define (expect n)
       (unless (= (length arg-types) n)
         (rt-type-error (format "primitive ~a expects ~a arguments" op n) e)))
     (cond
       [(memq op '(neg bnot))
        (expect 1)
        (rt-require-int op (car arg-types) e)
        (car arg-types)]
       [(eq? op 'lnot)
        (expect 1)
        (rt-require-bool op (car arg-types) e)
        'bool]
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
       [else
        (rt-type-error (format "unsupported primitive in typecheck: ~a" op) e)])]
    [(list 'call name args call-ret)
     (define sig (hash-ref sigs name #f))
     (unless sig
       (rt-type-error (format "call to unknown function: ~a" name) e))
     (define params (car sig))
     (unless (= (length params) (length args))
       (rt-type-error (format "function ~a expects ~a arguments, got ~a"
                              name (length params) (length args)) e))
     (for ([a (in-list args)] [expected (in-list params)])
       (define actual (check-rt-expr a env ret sigs))
       (unless (rt-type-compatible? actual expected)
         (rt-type-error (format "argument to ~a has type ~a, expected ~a"
                                name actual expected) e)))
     (unless (eq? call-ret (cdr sig))
       (rt-type-error (format "call result metadata for ~a is inconsistent" name) e))
     (cdr sig)]
    [(list 'if test then else)
     (define test-type (check-rt-expr test env ret sigs))
     (rt-require-bool 'if test-type test)
     (define then-type (check-rt-expr then env ret sigs))
     (define else-type (check-rt-expr else env ret sigs))
     (rt-unify-branch then-type else-type e)]
    [(list 'begin exprs)
     (define types
       (for/list ([x (in-list exprs)]) (check-rt-expr x env ret sigs)))
     (if (null? types) 'void (last types))]
    [(list 'let bindings body-exprs)
     (define env* (hash-copy env))
     (for ([b (in-list bindings)])
       (define name (car b))
       (define ty (cadr b))
       (define init (caddr b))
       (define actual (check-rt-expr init env* ret sigs))
       (unless (rt-type-compatible? actual ty)
         (rt-type-error (format "let binding ~a has type ~a, initializer is ~a"
                                name ty actual) b))
       (hash-set! env* name ty))
     (define types
       (for/list ([x (in-list body-exprs)]) (check-rt-expr x env* ret sigs)))
     (if (null? types) 'void (last types))]
    [(list 'set! name rhs ty)
     (define actual (check-rt-expr rhs env ret sigs))
     (unless (rt-type-compatible? actual ty)
       (rt-type-error (format "set! of ~a expects ~a, got ~a" name ty actual) e))
     'void]
    [(list 'return)
     (unless (eq? ret 'void)
       (rt-type-error (format "(return) requires void return type, got ~a" ret) e))
     'never]
    [(list 'return value)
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
  (for ([p (in-list (rt-function-params f))])
    (hash-set! env (cadr p) (car p)))
  (define body (rt-function-body f))
  (define types
    (for/list ([e (in-list body)]) (check-rt-expr e env ret sigs)))
  (define last-type (and (pair? types) (last types)))
  (unless (or (eq? last-type 'never)
              (rt-type-compatible? last-type ret))
    (rt-type-error (format "function ~a body has type ~a, expected ~a"
                           name last-type ret)
                   f))
  (void))

;; ---------------------------------------------------------------------------
;; module parser

(define protocol-heads '(require provide replace layout-bind bind-rt-entry))

(struct raw-function-def (name formals ret body-stx source-stx) #:transparent)

(define (parse-define who stx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 4) (eq? (stx-datum (car els)) 'define))
    (parse-error who "expected (define (name (type arg) ...) ret body ...)" stx))
  (define head (cadr els))
  (define head-els (stx-elems who head))
  (unless (and (pair? head-els) (symbol? (stx-datum (car head-els))))
    (parse-error who "function define head must be (name formals ...)" head))
  (define name (stx-datum (car head-els)))
  (define formals (parse-formals who (cdr head-els)))
  (define ret (parse-ret-type who (caddr els)))
  (define body-stx (cdddr els))
  (unless (pair? body-stx)
    (parse-error who "function body must be non-empty" stx))
  (raw-function-def name formals ret body-stx stx))

(define (parse-rt-module module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define forms (macro-module-syntax module))
  (define (protocol-head? f)
    (define h (syntax-head-symbol f))
    (and (memq h protocol-heads) #t))
  ;; `layout-bind` and `bind-rt-entry` are reserved protocol forms but are not
  ;; implemented by this v0 slice.  Do not silently ignore them.
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (when (memq h '(layout-bind bind-rt-entry))
      (parse-error who (format "unsupported rt protocol form: ~a" h) f)))
  (define defs
    (for/list ([f (in-list forms)]
               #:unless (protocol-head? f))
      (parse-define who f)))
  ;; first pass: signatures for all module functions
  (define sigs (make-hash))
  (for ([d (in-list defs)])
    (define name (raw-function-def-name d))
    (define params (raw-function-def-formals d))
    (define ret (raw-function-def-ret d))
    (when (hash-has-key? sigs name)
      (parse-error who (format "duplicate rt function: ~a" name)
                   (raw-function-def-source-stx d)))
    (hash-set! sigs name (cons (map car params) ret)))
  ;; second pass: parse bodies with module function table and initial params env
  (define functions
    (for/list ([d (in-list defs)])
      (define name (raw-function-def-name d))
      (define params (raw-function-def-formals d))
      (define ret (raw-function-def-ret d))
      (define body-stx (raw-function-def-body-stx d))
      (define env (make-hash))
      (for ([p (in-list params)])
        (hash-set! env (cadr p) (car p)))
      (define body
        (for/list ([e (in-list body-stx)])
          (parse-expr who e (cons env sigs))))
      (list 'rt-function
            (list 'name name)
            (list 'params params)
            (list 'ret ret)
            (list 'body body))))
  (when (null? functions)
    (parse-error who "rt module must define at least one function" (macro-module-source-form module)))
  (for ([f (in-list functions)]) (check-rt-function f sigs))
  (define entry (rt-function-name (car functions)))
  (list 'rt-program
        (list 'entry entry)
        (list 'functions functions)))

(define (parse-rt-program modules entry-path)
  ;; modules: list of macro-modules (provider-first order from macro-program)
  (define rt-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
  (define user-rt
    (filter (lambda (m)
              (not (module-path=? (macro-module-path m) '#%rt-default-syntax)))
            rt-mods))
  (define entry-mod
    (cond
      [entry-path
       (or (for/first ([m (in-list rt-mods)]
                       #:when (module-path=? (macro-module-path m) entry-path))
             m)
           (error 'rt-parse "entry module not found: ~s" entry-path))]
      [(pair? user-rt) (car (reverse user-rt))]
      [else (error 'rt-parse "no rt module to compile")]))
  (parse-rt-module entry-mod))
