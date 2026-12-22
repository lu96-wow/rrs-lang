#lang racket/base

;; rt static type checker: raw AST -> immutable typed AST.
;;
;; Rules:
;;   - Concrete types never convert implicitly (s64 vs b64, bool vs int, ...).
;;   - Integer literals introduce fresh integer type variables; constraints from
;;     operations and use sites unify them with a concrete integer type, and any
;;     still-unresolved variable defaults to s64.  This is literal typing, not
;;     implicit conversion.
;;   - The input raw AST is never mutated; the result is a fresh typed AST whose
;;     `rt-prim` nodes all carry a resolved operation type.

(provide check-rt-program check-rt-function check-rt-function-sigs
         rt-type-compatible?)

(require racket/list
         racket/match
         racket/vector
         "ast.rkt"
         "raw-ast.rkt"
         "types.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; expression checking: raw AST -> typed AST

(define (check-rt-expr e env ret sigs globals st [expected #f])
  ;; `expected` is intentionally not enforced here; callers impose context with
  ;; a caller-specific diagnostic, while integer variables propagate constraints.
  (match e
    [(raw-int _)
     (define t (fresh-ivar! st))
     (values (rt-int (raw-int-value e) t) t)]
    [(raw-bool _)
     (values (rt-bool (raw-bool-value e)) 'bool)]
    [(raw-char code)
     (values (rt-char code) 'char)]
    [(raw-string bs)
     (values (rt-string bs) 'string)]
    [(raw-bytes bs)
     (values (rt-bytes bs) 'bytes)]
    [(raw-vector exprs)
     (define n (vector-length exprs))
     (when (zero? n)
       (type-error "vector literal must have at least one element" e))
     (define typed (make-vector n #f))
     (define types (make-vector n #f))
     (for ([i (in-range n)])
       (define-values (te t)
         (check-rt-expr (vector-ref exprs i) env ret sigs globals st))
       (vector-set! typed i te)
       (vector-set! types i t))
     (define elem-type
       (let loop ([i 1] [acc (vector-ref types 0)])
         (if (>= i n)
             acc
             (let ([a (deref st acc)] [t (deref st (vector-ref types i))])
               (cond
                 [(and (rt-int-ish? a) (rt-int-ish? t))
                  (loop (add1 i) (unify-int! st a t 'vector e))]
                 [(and (not (ivar? a)) (not (ivar? t)) (rt-type=? a t))
                  (loop (add1 i) a)]
                 [else
                  (type-error
                   (format "vector literal elements have incompatible types: ~a and ~a"
                           (rt-type-display a) (rt-type-display t))
                   e)])))))
     (define ty (vector-type elem-type n))
     (values (rt-vector typed ty) ty)]
    [(raw-void)
     (values (rt-void) 'void)]
    [(raw-var id name ty)
     (define bound (hash-ref env id #f))
     (unless bound
       (type-error (format "unbound rt variable: ~a (id ~a)" name id) e))
     (unless (rt-type=? bound ty)
       (type-error (format "variable ~a has type ~a, expected ~a"
                           name (rt-type-display bound) (rt-type-display ty))
                   e))
     (values (rt-var id name ty) ty)]
    [(raw-global-ref name ty)
     (define bound (hash-ref globals name #f))
     (unless bound
       (type-error (format "unbound rt global: ~a" name) e))
     (unless (rt-type=? bound ty)
       (type-error (format "global ~a has type ~a, expected ~a"
                           name (rt-type-display bound) (rt-type-display ty))
                   e))
     (values (rt-global-ref name ty) ty)]
    [(raw-prim op args)
     (define argc (vector-length args))
     (define (expect n)
       (unless (= argc n)
         (type-error (format "primitive ~a expects ~a arguments" op n) e)))
     (define (check-arg i)
       (check-rt-expr (vector-ref args i) env ret sigs globals st))
     (define (bool-arg i)
       (define-values (te t) (check-arg i))
       (ensure-compat! st t 'bool op e)
       te)
     (cond
       [(memq op '(neg bnot))
        (expect 1)
        (define-values (a0 ta0) (check-arg 0))
        (define t (unify-int! st ta0 ta0 op e))
        (values (rt-prim op (deref st t) (vector a0)) t)]
       [(eq? op 'lnot)
        (expect 1)
        (define a0 (bool-arg 0))
        (values (rt-prim op 'bool (vector a0)) 'bool)]
       [(memq op '(land lor))
        (expect 2)
        (define a0 (bool-arg 0))
        (define a1 (bool-arg 1))
        (values (rt-prim op 'bool (vector a0 a1)) 'bool)]
       [(memq op '(+ - * / rem band bor bxor shl shr sar))
        (expect 2)
        (define-values (a0 ta0) (check-arg 0))
        (define-values (a1 tb0) (check-arg 1))
        (define op-type (unify-int! st ta0 tb0 op e))
        (values (rt-prim op (deref st op-type) (vector a0 a1)) op-type)]
       [(memq op '(< <= > >=))
        (expect 2)
        (define-values (a0 ta0) (check-arg 0))
        (define-values (a1 tb0) (check-arg 1))
        (define op-type (unify-int! st ta0 tb0 op e))
        (values (rt-prim op (deref st op-type) (vector a0 a1)) 'bool)]
       [(memq op '(= !=))
        (expect 2)
        (define-values (a0 ta0) (check-arg 0))
        (define-values (a1 tb0) (check-arg 1))
        (define va (deref st ta0))
        (define vb (deref st tb0))
        (define op-type
          (cond
            [(and (rt-int-ish? va) (rt-int-ish? vb))
             (unify-int! st va vb op e)]
            [(and (not (ivar? va)) (not (ivar? vb))
                  (rt-equality-type? va) (rt-type=? va vb))
             va]
            [else
             (type-error
              (format "~a operands have mismatched types: ~a and ~a"
                      op (rt-type-display va) (rt-type-display vb))
              e)]))
        (values (rt-prim op (deref st op-type) (vector a0 a1)) 'bool)]
       [else
        (type-error (format "unsupported primitive in typecheck: ~a" op) e)])]
    [(raw-call name args call-ret)
     (define sig (hash-ref sigs name #f))
     (unless sig (type-error (format "call to unknown function: ~a" name) e))
     (define params (rt-signature-param-types sig))
     (define ret (rt-signature-ret sig))
     (unless (= (vector-length params) (vector-length args))
       (type-error (format "function ~a expects ~a arguments, got ~a"
                           name (vector-length params) (vector-length args)) e))
     (define typed-args
       (for/vector ([a (in-vector args)] [param (in-vector params)])
         (define-values (ta actual)
           (check-rt-expr a env ret sigs globals st))
         (ensure-compat! st actual param (format "argument to ~a" name) e)
         ta))
     (unless (rt-type=? call-ret ret)
       (type-error (format "call result metadata for ~a is inconsistent" name) e))
     (values (rt-call name typed-args ret) ret)]
    [(raw-if test then alt)
     (define-values (ttest ttype)
       (check-rt-expr test env ret sigs globals st))
     (ensure-compat! st ttype 'bool 'if test)
     (define-values (t-then then-type)
       (check-rt-expr then env ret sigs globals st))
     (define-values (t-alt alt-type)
       (check-rt-expr alt env ret sigs globals st))
     (define joined (join-branch-types! st then-type alt-type e))
     (values (rt-if ttest t-then t-alt) joined)]
    [(raw-when test body)
     (define-values (ttest ttype)
       (check-rt-expr test env ret sigs globals st))
     (ensure-compat! st ttype 'bool 'when test)
     (define-values (typed-body _last)
       (check-sequence body env ret sigs globals st))
     (values (rt-when ttest typed-body) 'void)]
    [(raw-while test body)
     (define-values (ttest ttype)
       (check-rt-expr test env ret sigs globals st))
     (ensure-compat! st ttype 'bool 'while test)
     (define-values (typed-body _last)
       (check-sequence body env ret sigs globals st))
     (values (rt-while ttest typed-body) 'void)]
    [(raw-begin exprs)
     (define n (vector-length exprs))
     (cond
       [(zero? n) (values (rt-void) 'void)]
       [else
        (define-values (typed last-type)
          (check-sequence exprs env ret sigs globals st))
        (values (rt-begin typed) last-type)])]
    [(raw-let bindings body)
     (define-values (env* typed-bindings-rev)
       (for/fold ([env* (make-immutable-hash (hash->list env))]
                  [acc '()])
                 ([b (in-vector bindings)])
         (define ty (raw-let-binding-type b))
         (define-values (tinit actual)
           (check-rt-expr (raw-let-binding-init b) env* ret sigs globals st))
         (ensure-compat! st actual ty
                         (format "let binding ~a" (raw-let-binding-name b)) b)
         (define env-next (hash-set env* (raw-let-binding-id b) ty))
         (values env-next
                 (cons (rt-let-binding (raw-let-binding-id b)
                                       (raw-let-binding-name b)
                                       ty tinit)
                       acc))))
     (define typed-bindings (list->vector (reverse typed-bindings-rev)))
     (define n (vector-length body))
     (cond
       [(zero? n) (values (rt-void) 'void)]
       [else
        (define-values (typed-body last-type)
          (check-sequence body env* ret sigs globals st))
        (values (rt-let typed-bindings typed-body) last-type)])]
    [(raw-set! id name rhs ty)
     (define bound (hash-ref env id #f))
     (unless bound
       (type-error (format "set! of unbound variable: ~a (id ~a)" name id) e))
     (unless (rt-type=? bound ty)
       (type-error (format "set! of ~a has type ~a, metadata says ~a"
                           name (rt-type-display bound) (rt-type-display ty))
                   e))
     (define-values (trhs actual)
       (check-rt-expr rhs env ret sigs globals st))
     (ensure-compat! st actual ty (format "set! of ~a" name) e)
     (values (rt-set! id name trhs ty) 'void)]
    [(raw-global-set! name rhs ty)
     (define bound (hash-ref globals name #f))
     (unless bound
       (type-error (format "set! of unbound global: ~a" name) e))
     (unless (rt-type=? bound ty)
       (type-error (format "global ~a has type ~a, expected ~a"
                           name (rt-type-display bound) (rt-type-display ty))
                   e))
     (define-values (trhs actual)
       (check-rt-expr rhs env ret sigs globals st))
     (ensure-compat! st actual ty (format "set! of global ~a" name) e)
     (values (rt-global-set! name trhs ty) 'void)]
    [(raw-return #f)
     (unless (eq? ret 'void)
       (type-error (format "(return) requires void return type, got ~a"
                           (rt-type-display ret))
                   e))
     (values (rt-return #f) 'never)]
    [(raw-return value)
     (define-values (tv actual)
       (check-rt-expr value env ret sigs globals st))
     (ensure-compat! st actual ret 'return e)
     (values (rt-return tv) 'never)]
    [_
     (type-error (format "unsupported rt AST expression: ~s" e) e)]))

;; Check expressions in order: all but the last are discarded, the last type is
;; returned.  Returns typed vector + last type.
(define (check-sequence exprs env ret sigs globals st)
  (define n (vector-length exprs))
  (define typed (make-vector n #f))
  (define last-type 'void)
  (for ([i (in-range n)])
    (define-values (te t)
      (check-rt-expr (vector-ref exprs i) env ret sigs globals st))
    (vector-set! typed i te)
    (set! last-type t))
  (values typed last-type))

;; ---------------------------------------------------------------------------
;; finalize: substitute resolved/defaulted integer types throughout typed AST

(define (resolve-typed-expr st e)
  (cond
    [(rt-int? e)
     (define ty (finalize-type st (rt-int-type e)))
     (unless (rt-int-type? ty)
       (type-error (format "integer literal has non-integer type ~a"
                           (rt-type-display ty))
                   e))
     (unless (int-literal-fits? ty (rt-int-value e))
       (type-error (format "integer literal ~a out of range for ~a"
                           (rt-int-value e) (rt-type-display ty))
                   e))
     (rt-int (rt-int-value e) ty)]
    [(rt-prim? e)
     (rt-prim (rt-prim-op e)
              (finalize-type st (rt-prim-type e))
              (for/vector ([a (in-vector (rt-prim-args e))])
                (resolve-typed-expr st a)))]
    [(rt-call? e)
     (rt-call (rt-call-callee e)
              (for/vector ([a (in-vector (rt-call-args e))])
                (resolve-typed-expr st a))
              (rt-call-ret e))]
    [(rt-if? e)
     (rt-if (resolve-typed-expr st (rt-if-test e))
            (resolve-typed-expr st (rt-if-then e))
            (resolve-typed-expr st (rt-if-alt e)))]
    [(rt-vector? e)
     (rt-vector (for/vector ([x (in-vector (rt-vector-exprs e))])
                  (resolve-typed-expr st x))
                (finalize-type st (rt-vector-type e)))]
    [(rt-when? e)
     (rt-when (resolve-typed-expr st (rt-when-test e))
              (for/vector ([x (in-vector (rt-when-body e))])
                (resolve-typed-expr st x)))]
    [(rt-while? e)
     (rt-while (resolve-typed-expr st (rt-while-test e))
               (for/vector ([x (in-vector (rt-while-body e))])
                 (resolve-typed-expr st x)))]
    [(rt-begin? e)
     (rt-begin (for/vector ([x (in-vector (rt-begin-exprs e))])
                 (resolve-typed-expr st x)))]
    [(rt-let? e)
     (rt-let (for/vector ([b (in-vector (rt-let-bindings e))])
               (rt-let-binding (rt-let-binding-id b)
                               (rt-let-binding-name b)
                               (rt-let-binding-type b)
                               (resolve-typed-expr st (rt-let-binding-init b))))
             (for/vector ([x (in-vector (rt-let-body e))])
               (resolve-typed-expr st x)))]
    [(rt-set!? e)
     (rt-set! (rt-set!-id e)
              (rt-set!-name e)
              (resolve-typed-expr st (rt-set!-rhs e))
              (rt-set!-type e))]
    [(rt-global-set!? e)
     (rt-global-set! (rt-global-set!-name e)
                     (resolve-typed-expr st (rt-global-set!-rhs e))
                     (rt-global-set!-type e))]
    [(rt-return? e)
     (rt-return (and (rt-return-value e)
                     (resolve-typed-expr st (rt-return-value e))))]
    [else e]))

;; ---------------------------------------------------------------------------
;; function / program checking

(define (raw-function-sig f)
  (rt-signature
   (for/vector ([p (in-vector (raw-function-params f))])
     (raw-param-type p))
   (raw-function-ret f)))

(define (check-rt-function-sigs functions)
  (for/hash ([f (in-vector functions)])
    (values (raw-function-name f) (raw-function-sig f))))

(define (check-rt-function f sigs globals)
  (define st (make-tc-state))
  (define name (raw-function-name f))
  (define ret (raw-function-ret f))
  (define env (make-hash))
  (define seen-param-names (make-hash))
  (for ([p (in-vector (raw-function-params f))])
    (when (hash-has-key? env (raw-param-id p))
      (type-error (format "duplicate rt parameter id: ~a" (raw-param-id p)) f))
    (when (hash-has-key? seen-param-names (raw-param-name p))
      (type-error (format "duplicate rt parameter: ~a" (raw-param-name p)) f))
    (hash-set! seen-param-names (raw-param-name p) #t)
    (hash-set! env (raw-param-id p) (raw-param-type p)))
  (define body (raw-function-body f))
  (unless (positive? (vector-length body))
    (type-error (format "function ~a body must be non-empty" name) f))
  (define-values (typed-body last-type)
    (check-sequence body env ret sigs globals st))
  (ensure-compat! st last-type ret (format "function ~a body" name) f)
  (rt-function name
               (for/vector ([p (in-vector (raw-function-params f))])
                 (rt-param (raw-param-type p) (raw-param-id p)
                           (raw-param-name p)))
               ret
               (for/vector ([e (in-vector typed-body)])
                 (resolve-typed-expr st e))))

(define (check-rt-program/impl program)
  (define raw-functions (raw-program-functions program))
  (define raw-globals (raw-program-globals program))
  (define globals (make-hash))
  (for ([g (in-vector raw-globals)])
    (define name (raw-global-name g))
    (when (hash-has-key? globals name)
      (type-error (format "duplicate rt global: ~a" name) g))
    (hash-set! globals name (raw-global-type g)))
  (define sigs (check-rt-function-sigs raw-functions))
  (define seen-functions (make-hash))
  (for ([f (in-vector raw-functions)])
    (define name (raw-function-name f))
    (when (hash-has-key? seen-functions name)
      (type-error (format "duplicate rt function: ~a" name) f))
    (hash-set! seen-functions name #t))
  ;; Name resolution sees every global in the program (forward references are
  ;; allowed); initialization itself remains sequential at runtime.
  (define empty-env (make-hash))
  (define typed-globals
    (for/list ([g (in-vector raw-globals)])
      (define ty (raw-global-type g))
      (define st (make-tc-state))
      (define-values (tinit actual)
        (check-rt-expr (raw-global-init g) empty-env #f sigs globals st))
      (ensure-compat! st actual ty (format "global ~a" (raw-global-name g)) g)
      (rt-global (raw-global-name g) ty (resolve-typed-expr st tinit))))
  (define typed-functions
    (for/vector ([f (in-vector raw-functions)])
      (check-rt-function f sigs globals)))
  ;; Modules reference the same globals as the program-level list; match by
  ;; name to rebuild typed module records.
  (define global-by-name
    (for/hash ([g (in-list typed-globals)]) (values (rt-global-name g) g)))
  (define typed-modules
    (for/vector ([m (in-vector (raw-program-modules program))])
      (rt-module (raw-module-path m)
                 (raw-module-init-name m)
                 (for/vector ([g (in-vector (raw-module-globals m))])
                   (hash-ref global-by-name (raw-global-name g))))))
  (rt-program (raw-program-entry program)
              typed-functions
              (list->vector typed-globals)
              typed-modules))

(define (check-rt-program program)
  (run-rt-pass (lambda () (check-rt-program/impl program))))
