#lang racket/base

;; Expression, place, and asm checking.  Primitive rules live in `prim.rkt`.

(provide check-expr)

(require racket/list
         racket/match
         "../../../common/api.rkt"
         "../datum.rkt"
         "../types.rkt"
         "../names.rkt"
         "../prim.rkt"
         "state.rkt"
         "unify.rkt"
         "error.rkt"
         "prim.rkt")

(define (check-literal c e)
  (define src (expr-src e))
  (define d (ast-ref e 0))
  (define st (cctx-st c))
  (cond
    [(exact-integer? d) (ast-literal src (fresh-ivar! st) d)]
    [(boolean? d) (ast-literal src bool-type d)]
    [(and (pair? d) (eq? (car d) 'char))
     (ast-literal src char-type d)]
    [(and (pair? d) (eq? (car d) 'string))
     (ast-literal src string-type d)]
    [(and (pair? d) (eq? (car d) 'bytes))
     (ast-literal src bytes-type d)]
    [(and (pair? d) (eq? (car d) 'layout-ref))
     (ast-literal src (make-bnum 64 #t) d)]
    [else (fail 'rt-check (format "unsupported literal: ~a" d) e src)]))

;; ---------------------------------------------------------------------------
;; expression checking

(define (check-expr c e)
  (define src (expr-src e))
  (case (ast-tag e)
    [(literal) (check-literal c e)]
    [(var) (check-var c e)]
    [(define-var)
     (define key (ast-ref e 0))
     (define declared (ast-ref e 1))
     (define init (ast-ref e 2))
     (define init* (and init (check-expr c init)))
     (when init*
       (unify! declared (expr-type init*) (cctx-st c) 'rt-check 'define-var src))
     (env-add! c key declared)
     (ast-define-var src key declared init*)]
    [(set)
     (define place (check-place c (ast-ref e 0)))
     (define rhs (check-expr c (ast-ref e 1)))
     (define pt (place-type place))
     (define rt (expr-type rhs))
     (define pt* (deref pt (cctx-st c)))
     (define rt* (deref rt (cctx-st c)))
     (when (and (or (type-aggregate? pt*) (type-aggregate? rt*))
                (not (or (ivar? pt*) (ivar? rt*)))
                (not (check-core-equal? (type->check-core pt*)
                                        (type->check-core rt*))))
       (fail 'rt-check "aggregate assignment requires identical types" e src))
     (unify! pt rt (cctx-st c) 'rt-check 'set! src)
     (ast-set src void-type place rhs)]
    [(if)
     (define test (check-expr c (ast-ref e 0)))
     (expect-bool! (expr-type test) (cctx-st c) (ast-ref e 0) src)
     (define then (check-expr c (ast-ref e 1)))
     (define else (check-expr c (ast-ref e 2)))
     (define t (join-types (expr-type then) (expr-type else) (cctx-st c)
                           e src))
     (ast-if src t test then else)]
    [(when)
     (define test (check-expr c (ast-ref e 0)))
     (expect-bool! (expr-type test) (cctx-st c) (ast-ref e 0) src)
     (define body (check-expr c (ast-ref e 1)))
     (ast-when src void-type test body)]
    [(while)
     (define test (check-expr c (ast-ref e 0)))
     (expect-bool! (expr-type test) (cctx-st c) (ast-ref e 0) src)
     (define body (check-expr c (ast-ref e 1)))
     (ast-while src void-type test body)]
    [(return)
     (define ret-type (cctx-ret-type c))
     (unless ret-type
       (fail 'rt-check "return is only valid inside a function" e src))
     (define v (ast-ref e 0))
     (define v* (and v (check-expr c v)))
     (cond
       [v*
        (when (type-void? (deref ret-type (cctx-st c)))
          (fail 'rt-check "void function cannot return a value" e src))
        (unify! ret-type (expr-type v*) (cctx-st c) 'rt-check 'return src)
        (ast-return src never-type v*)]
       [else
        (unless (type-void? (deref ret-type (cctx-st c)))
          (fail 'rt-check "non-void function must return a value" e src))
        (ast-return src never-type #f)])]
    [(block)
     (define es (check-stmts c (ast-ref e 0)))
     (define t (if (null? es) void-type (expr-type (last es))))
     (ast-block src t es)]
    [(let)
     (define bindings (ast-ref e 0))
     (define checked-bindings
       (for/list ([b (in-list bindings)])
         ;; Sequential: check init BEFORE adding this binding to env.
         (define init* (check-expr c (binding-init b)))
         (define type (binding-type b))
         (unify! type (expr-type init*) (cctx-st c) 'rt-check 'let
                 (binding-src b))
         (env-add! c (binding-key b) type)
         (make-let-binding (binding-key b) type init* (binding-src b))))
     (define body* (check-expr c (ast-ref e 1)))
     (ast-let src (expr-type body*) checked-bindings body*)]
    [(call)
     (define callee (ast-ref e 0))
     (define rands (ast-ref e 1))
     (define f (hash-ref (cctx-funs-by-key c) callee #f))
     (unless f
       (fail 'rt-check (format "call to unknown function: ~a" callee) e src))
     (define checked (for/list ([r (in-list rands)]) (check-expr c r)))
     (unless (= (length checked) (length (fun-decl-param-types f)))
       (fail 'rt-check "arity mismatch" e src))
     (for ([r (in-list checked)] [p (in-list (fun-decl-param-types f))])
       (unify! p (expr-type r) (cctx-st c) 'rt-check 'call src))
     (ast-call src (fun-decl-ret f) (fun-decl-label f) checked)]
    [(call-ptr)
     (define target* (check-expr c (ast-ref e 0)))
     (define tt (deref (expr-type target*) (cctx-st c)))
     (unless (type-lambda-ptr? tt)
       (fail 'rt-check
             (format "lambda-ptr-call target must be lambda-ptr, got ~a"
                     (type->string tt))
             e src))
     (define ptypes (cadr tt))
     (define ret-type (caddr tt))
     (define checked
       (for/list ([r (in-list (ast-ref e 1))]) (check-expr c r)))
     (unless (= (length checked) (length ptypes))
       (fail 'rt-check "arity mismatch" e src))
     (for ([r (in-list checked)] [p (in-list ptypes)])
       (unify! p (expr-type r) (cctx-st c) 'rt-check 'call-ptr src))
     (ast-call-ptr src ret-type target* checked)]
    [(lambda-ptr)
     (define target (ast-ref e 0))
     (define fd (hash-ref (cctx-funs-by-label c) target #f))
     (unless fd
       (fail 'rt-check (format "lambda-ptr target not found: ~a" target) e src))
     (ast-lambda-ptr src
                     (list 'lambda-ptr
                           (fun-decl-param-types fd)
                           (fun-decl-ret fd))
                     target)]

    [(prim) (check-prim c e check-expr)]
    [(addr-of)
     (define p (check-place c (ast-ref e 0)))
     (define pt (deref (place-type p) (cctx-st c)))
     (when (or (type-void? pt) (type-never? pt))
       (fail 'rt-check "cannot take address of void/never" e src))
     (ast-addr-of src (make-ptr pt) p)]
    [(read)
     (define p (check-place c (ast-ref e 0)))
     (ast-read src (place-type p) p)]
    [(make)
     (define st (ast-ref e 0))
     (define st* (deref st (cctx-st c)))
     (unless (type-struct? st*)
       (fail 'rt-check "make needs a struct type" e src))
     (define sd (hash-ref (cctx-structs-by-key c) (cadr st*) #f))
     (unless sd (fail 'rt-check "unknown struct type" e src))
     (define seen (make-hash))
     (define fields
       (for/list ([entry (in-list (ast-ref e 1))])
         (define fk0 (car entry))
         (define fk (resolve-field-key sd fk0))
         (unless fk (fail 'rt-check "unknown struct field in make" entry src))
         (when (hash-has-key? seen fk)
           (fail 'rt-check "duplicate field in make" fk src))
         (hash-set! seen fk #t)
         (define ftype (field-type-of sd fk))
         (define val* (check-expr c (cdr entry)))
         (unify! ftype (expr-type val*) (cctx-st c) 'rt-check 'make src)
         (cons fk val*)))
     (for ([fld (in-list (struct-decl-fields sd))])
       (unless (hash-has-key? seen (car fld))
         (fail 'rt-check "make is missing a field" (car fld) src)))
     (ast-make src st* st* fields)]
    [(zero)
     (define t (deref (ast-ref e 0) (cctx-st c)))
     (unless (type-aggregate? t)
       (fail 'rt-check "make-zero needs aggregate type" e src))
     (ast-zero src t t)]
    [(array-of)
     (define et (ast-ref e 0))
     (define elems (ast-ref e 1))
     (define checked (for/list ([x (in-list elems)]) (check-expr c x)))
     (for ([x (in-list checked)])
       (unify! et (expr-type x) (cctx-st c) 'rt-check 'array-of src))
     (ast-array-of src (make-array et (length checked)) et checked)]
    [(vector-literal)
     (define elems (ast-ref e 1))
     (define checked (for/list ([x (in-list elems)]) (check-expr c x)))
     (define et
       (cond
         [(null? checked) (fresh-ivar! (cctx-st c))]
         [else
          (define first-t (expr-type (car checked)))
          (for ([x (in-list (cdr checked))])
            (unify! first-t (expr-type x) (cctx-st c) 'rt-check 'vector-literal src))
          first-t]))
     (ast-vector-literal src (make-vector et (length checked)) et checked)]
    [(asm)
     (check-asm c e)]
    [else (fail 'rt-check (format "cannot check expression tag: ~a" (ast-tag e)) e src)]))

(define (fun-decl-by-label? c label)
  (and (hash-ref (cctx-funs-by-label c) label #f) #t))

(define (field-type-of sd fk)
  (define fld (findf (lambda (x) (equal? (car x) fk)) (struct-decl-fields sd)))
  (and fld (caddr fld)))

(define (check-var c e)
  (define key (ast-ref e 0))
  (define type (env-lookup-type c key))
  (unless type
    (fail 'rt-check (format "unbound variable key: ~a" key) e (expr-src e)))
  (ast-var (expr-src e) type key))

(define (check-stmts c exprs)
  ;; Block-level define-var names are in scope for the whole block.
  (for ([x (in-list exprs)] #:when (eq? (ast-tag x) 'define-var))
    (env-add! c (ast-define-var-key x) (ast-define-var-btype x)))
  (for/list ([x (in-list exprs)]) (check-expr c x)))

(define (check-place c p)
  (define src (place-src p))
  (case (place-tag p)
    [(var)
     (define key (place-ref p 0))
     (when (hash-ref (cctx-consts-by-key c) key #f)
       (fail 'rt-check (format "constant cannot be used as a place: ~a" key)
             p src))
     (define type (env-lookup-type c key))
     (unless type
       (fail 'rt-check (format "unbound place variable: ~a" key) p src))
     (place-var src type key)]
    [(field)
     (define base (check-place c (place-ref p 0)))
     (define bt (deref (place-type base) (cctx-st c)))
     (unless (type-struct? bt)
       (fail 'rt-check (format "field-ref base must be struct, got ~a"
                               (type->string bt))
             p src))
     (define sd (hash-ref (cctx-structs-by-key c) (cadr bt) #f))
     (unless sd (fail 'rt-check "unknown struct type" p src))
     (define fk (resolve-field-key sd (place-ref p 1)))
     (unless fk (fail 'rt-check "unknown struct field" (place-ref p 1) src))
     (define ftype (field-type-of sd fk))
     (place-field src ftype base fk)]
    [(index)
     (define base (check-place c (place-ref p 0)))
     (define bt (deref (place-type base) (cctx-st c)))
     (define elem
       (cond
         [(type-array? bt) (cadr bt)]
         [(type-vector? bt) (cadr bt)]
         [else (fail 'rt-check
                     (format "index-ref base must be array/vector, got ~a"
                             (type->string bt))
                     p src)]))
     (define idx (check-expr c (place-ref p 1)))
     (unify! (make-bnum 64 #f) (expr-type idx) (cctx-st c) 'rt-check 'index-ref src)
     (place-index src elem base idx)]
    [(deref)
     (define base (check-expr c (place-ref p 0)))
     (define explicit (place-deref-explicit p))
     (define result-type
       (cond
         [explicit explicit]
         [else
          (define bt (deref (expr-type base) (cctx-st c)))
          (cond
            [(type-ptr? bt) (cadr bt)]
            [else (fail 'rt-check
                        (format "deref base must be typed pointer, got ~a"
                                (type->string bt))
                        p src)])]))
     (place-deref src result-type base explicit)]
    [else (fail 'rt-check "bad place" p src)]))

;; ---------------------------------------------------------------------------
;; asm

(define (check-asm c e)
  (define binds (ast-asm-bind e))
  (for ([b (in-list binds)])
    (define key (caddr b))
    (when (and key (hash-ref (cctx-consts-by-key c) key #f))
      (fail 'rt-check (format "asm cannot bind a constant: ~a" key)
            b (ast-src e))))
  (define first-out
    (for/first ([b (in-list binds)]
                #:when (memq (cadr b) '(out inout)))
      (cadddr b)))
  (ast-asm (ast-src e) (or first-out void-type)
           binds (ast-asm-fixed e) (ast-asm-effects e) (ast-asm-instrs e)))
