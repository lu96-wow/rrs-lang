#lang racket/base

;; rt static type checker over the struct AST.

(provide check-rt-program check-rt-function check-rt-function-sigs)

(require racket/list
         racket/match
         racket/vector
         "../../common/error.rkt"
         "ast.rkt")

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

(define (check-rt-expr e env ret sigs globals)
  (match e
    [(rt-int n) 'int-literal]
    [(rt-bool b) 'bool]
    [(rt-void) 'void]
    [(rt-var name ty)
     (define bound (hash-ref env name #f))
     (unless (eq? bound ty)
       (rt-type-error (format "variable ~a has type ~a, expected ~a" name bound ty) e))
     ty]
    [(rt-global-ref name ty)
     (define bound (hash-ref globals name #f))
     (unless bound
       (rt-type-error (format "unbound rt global: ~a" name) e))
     (unless (eq? bound ty)
       (rt-type-error (format "global ~a has type ~a, expected ~a" name bound ty) e))
     ty]
    [(rt-prim op args)
     (define arg-types
       (for/list ([a (in-vector args)]) (check-rt-expr a env ret sigs globals)))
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
       (define actual (check-rt-expr a env ret sigs globals))
       (unless (rt-type-compatible? actual expected)
         (rt-type-error (format "argument to ~a has type ~a, expected ~a"
                                name actual expected) e)))
     (unless (eq? call-ret (cdr sig))
       (rt-type-error (format "call result metadata for ~a is inconsistent" name) e))
     (cdr sig)]
    [(rt-if test then alt)
     (rt-require-bool 'if (check-rt-expr test env ret sigs globals) test)
     (rt-unify-branch (check-rt-expr then env ret sigs globals)
                      (check-rt-expr alt env ret sigs globals) e)]
    [(rt-begin exprs)
     (define types
       (for/list ([x (in-vector exprs)]) (check-rt-expr x env ret sigs globals)))
     (if (null? types) 'void (last types))]
    [(rt-let bindings body)
     (define env* (hash-copy env))
     (for ([b (in-vector bindings)])
       (define ty (rt-let-binding-type b))
       (define init (rt-let-binding-init b))
       (define actual (check-rt-expr init env* ret sigs globals))
       (unless (rt-type-compatible? actual ty)
         (rt-type-error (format "let binding ~a has type ~a, initializer is ~a"
                                (rt-let-binding-name b) ty actual) b))
       (hash-set! env* (rt-let-binding-name b) ty))
     (define types
       (for/list ([x (in-vector body)]) (check-rt-expr x env* ret sigs globals)))
     (if (null? types) 'void (last types))]
    [(rt-set! name rhs ty)
     (define actual (check-rt-expr rhs env ret sigs globals))
     (unless (rt-type-compatible? actual ty)
       (rt-type-error (format "set! of ~a expects ~a, got ~a" name ty actual) e))
     'void]
    [(rt-global-set! name rhs ty)
     (define bound (hash-ref globals name #f))
     (unless bound
       (rt-type-error (format "set! of unbound global: ~a" name) e))
     (unless (eq? bound ty)
       (rt-type-error (format "global ~a has type ~a, expected ~a" name bound ty) e))
     (define actual (check-rt-expr rhs env ret sigs globals))
     (unless (rt-type-compatible? actual ty)
       (rt-type-error (format "set! of global ~a expects ~a, got ~a"
                              name ty actual) e))
     'void]
    [(rt-return #f)
     (unless (eq? ret 'void)
       (rt-type-error (format "(return) requires void return type, got ~a" ret) e))
     'never]
    [(rt-return value)
     (define actual (check-rt-expr value env ret sigs globals))
     (unless (rt-type-compatible? actual ret)
       (rt-type-error (format "return has type ~a, expected ~a" actual ret) e))
     'never]
    [_
     (rt-type-error (format "unsupported rt AST expression: ~s" e) e)]))

(define (check-rt-function f sigs [globals (hash)])
  (define name (rt-function-name f))
  (define ret (rt-function-ret f))
  (define env (make-hash))
  (for ([p (in-vector (rt-function-params f))])
    (hash-set! env (rt-param-name p) (rt-param-type p)))
  (define body (rt-function-body f))
  (define types
    (for/list ([e (in-vector body)]) (check-rt-expr e env ret sigs globals)))
  (define last-type (and (pair? types) (last types)))
  (unless (or (eq? last-type 'never)
              (rt-type-compatible? last-type ret))
    (rt-type-error (format "function ~a body has type ~a, expected ~a"
                           name last-type ret)
                   f))
  (void))

(define (check-rt-function-sigs functions)
  (for/hash ([f (in-vector functions)])
    (values (rt-function-name f)
            (cons (map rt-param-type
                       (vector->list (rt-function-params f)))
                  (rt-function-ret f)))))

(define (check-rt-program program)
  (define functions (rt-program-functions program))
  (define global-defs (rt-program-globals program))
  (define globals (make-hash))
  (for ([g (in-vector global-defs)])
    (define name (rt-global-name g))
    (when (hash-has-key? globals name)
      (rt-type-error (format "duplicate rt global: ~a" name) g))
    (hash-set! globals name (rt-global-type g)))
  (define sigs (check-rt-function-sigs functions))
  ;; Globals may forward-reference each other (module letrec env), so check
  ;; initializers with the complete global type table.
  (define empty-env (make-hash))
  (for ([g (in-vector global-defs)])
    (define ty (rt-global-type g))
    (define init (rt-global-init g))
    (define actual (check-rt-expr init empty-env ty sigs globals))
    (unless (rt-type-compatible? actual ty)
      (rt-type-error (format "global ~a has type ~a, initializer is ~a"
                             (rt-global-name g) ty actual) g)))
  (for ([f (in-vector functions)])
    (check-rt-function f sigs globals))
  program)
