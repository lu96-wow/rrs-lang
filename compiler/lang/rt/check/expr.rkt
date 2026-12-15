#lang racket/base

;; Expression, place, primitive, and asm checking.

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
         "error.rkt")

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
     (define-values (label fd)
       (cond
         [(ast? callee)
          ;; raw lambda-ptr-call: resolve the static lambda-ptr type to a label.
          (define target* (check-expr c callee))
          (define tt (deref (expr-type target*) (cctx-st c)))
          (unless (type-lambda-ptr? tt)
            (fail 'rt-check
                  (format "lambda-ptr-call target must be lambda-ptr, got ~a"
                          (type->string tt))
                  e src))
          (define l (cadr tt))
          (define f (hash-ref (cctx-funs-by-label c) l #f))
          (unless f
            (fail 'rt-check
                  (format "lambda-ptr-call target not found: ~a" l) e src))
          (values l f)]
         [else
          (define f (hash-ref (cctx-funs-by-key c) callee #f))
          (unless f
            (fail 'rt-check (format "call to unknown function: ~a" callee) e src))
          (values (fun-decl-label f) f)]))
     (define checked (for/list ([r (in-list rands)]) (check-expr c r)))
     (unless (= (length checked) (length (fun-decl-param-types fd)))
       (fail 'rt-check "arity mismatch" e src))
     (for ([r (in-list checked)] [p (in-list (fun-decl-param-types fd))])
       (unify! p (expr-type r) (cctx-st c) 'rt-check 'call src))
     (ast-call src (fun-decl-ret fd) label checked)]
    [(lambda-ptr)
     (define target (ast-ref e 0))
     (define type (ast-type e))
     (unless (fun-decl-by-label? c target)
       (fail 'rt-check (format "lambda-ptr target not found: ~a" target) e src))
     (ast-lambda-ptr src type target)]

    [(prim) (check-prim c e)]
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
;; primitives

(define (check-prim c e)
  (define src (expr-src e))
  (define prim (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define st (cctx-st c))
  (define ar (prim-arity prim))
  (when (and ar (not (prim-arity-ok? (length rands) ar)))
    (fail 'rt-check
          (format "~a expects ~a argument(s), got ~a"
                  prim (prim-arity-label ar) (length rands))
          e src))
  (define (checked) (for/list ([r (in-list rands)]) (check-expr c r)))
  (define (unify-same-operand-types! what rs)
    ;; Unify operands left-to-right; on a concrete mismatch report the
    ;; offending operand position before falling back to generic unify!.
    (define t (expr-type (car rs)))
    (for ([r (in-list (cdr rs))] [i (in-naturals 2)])
      (define a (deref t st))
      (define b (deref (expr-type r) st))
      (when (and (not (ivar? a)) (not (ivar? b))
                 (not (check-core-equal? (type->check-core a)
                                         (type->check-core b))))
        (fail 'rt-check
              (format "~a operand ~a has type ~a, expected ~a"
                      what i (type->string b) (type->string a))
              r (expr-src r)))
      (set! t (unify! t (expr-type r) st what e src)))
    t)
  (define (same-int what)
    (define rs (checked))
    (define t (unify-same-operand-types! what rs))
    (define ti (expect-int! t st what e src))
    (ast-prim src ti prim rs))
  (case prim
    [(+ - * band bor bxor) (same-int prim)]
    [(/ rem)
     (same-int prim)]
    [(neg bnot)
     (define rs (checked))
     (define t (expect-int! (expr-type (car rs)) st prim e src))
     (ast-prim src t prim rs)]
    [(shl shr sar)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "shift arity" e src))
     (define t (expect-int! (expr-type (car rs)) st prim e src))
     (unify! (make-bnum 64 #f) (expr-type (cadr rs)) st prim e src)
     (ast-prim src t prim rs)]
    [(= < <= > >=)
     (define rs (checked))
     (define t (unify-same-operand-types! prim rs))
     (define t* (deref t st))
     (unless (or (ivar? t*)
                 (type-bnum? t*)
                 (and (memq t* '(char string bytes))
                      (andmap (lambda (r)
                                (equal? (deref (expr-type r) st) t*))
                              rs)))
       (fail 'rt-check
             (format "~a: cannot compare ~a" prim (type->string t*))
             e src))
     (ast-prim src bool-type prim rs)]
    [(!=)
     (define rs (checked))
     (define t (unify-same-operand-types! prim rs))
     (define t* (deref t st))
     (unless (or (ivar? t*) (type-bnum? t*)
                 (and (memq t* '(char string bytes))
                      (andmap (lambda (r)
                                (equal? (deref (expr-type r) st) t*))
                              rs)))
       (fail 'rt-check
             (format "~a: cannot compare ~a" prim (type->string t*))
             e src))
     (ast-prim src bool-type prim rs)]
    [(land lor lnot)
     (define rs (checked))
     (for ([r (in-list rs)])
       (expect-bool! (expr-type r) st e src))
     (ast-prim src bool-type prim rs)]
    [(ptr-add ptr-sub)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "ptr arithmetic arity" e src))
     (define lt (expect-address! (expr-type (car rs)) st e src))
     (unify! (make-bnum 64 #f) (expr-type (cadr rs)) st prim e src)
     (ast-prim src lt prim rs)]
    [(ptr-diff)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "ptr-diff arity" e src))
     (for ([r (in-list rs)]) (expect-address! (expr-type r) st e src))
     (ast-prim src (make-bnum 64 #t) prim rs)]
    [(ptr-null)
     (ast-prim src addr-type prim '())]
    [(ptr-null?)
     (define rs (checked))
     (expect-address! (expr-type (car rs)) st e src)
     (ast-prim src bool-type prim rs)]
    [(sizeof alignof array-bytes)
     ;; operands are explicit (type τ) wrappers, not expressions.
     (match rands
       [(list tops)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (ast-prim src (make-bnum 64 #t) prim rands)]
       [_ (fail 'rt-check (format "bad ~a" prim) e src)])]
    [(offsetof)
     (match rands
       [(list tops fops)
        (unless (and (prim-type? tops) (prim-field? fops))
          (fail 'rt-check "offsetof needs (type T) and (field-key f)" e src))
        (define typ (prim-type-value tops))
        (define fk (prim-field-value fops))
        (define st* (deref typ st))
        (define sd (and (type-struct? st*)
                        (hash-ref (cctx-structs-by-key c) (cadr st*) #f)))
        (unless sd (fail 'rt-check "offsetof needs a known struct type" e src))
        (define fk* (resolve-field-key sd fk))
        (unless fk* (fail 'rt-check "unknown offsetof field" fk src))
        (ast-prim src (make-bnum 64 #t) prim
                  (list (make-prim-type st*) (make-prim-field fk*)))]
       [_ (fail 'rt-check "bad offsetof" e src)])]
    [(load)
     (match rands
       [(list tops p off)
        (unless (prim-type? tops)
          (fail 'rt-check "load needs a (type T) operand" e src))
        (define target (prim-type-value tops))
        (unless (load-store-type? target)
          (fail 'rt-check "load type must be scalar/raw" target src))
        (define p* (check-expr c p))
        (expect-address! (expr-type p*) st e src)
        (define off* (check-expr c off))
        (unify! (make-bnum 64 #f) (expr-type off*) st 'rt-check 'load src)
        (ast-prim src target 'load (list tops p* off*))]
       [_ (fail 'rt-check "bad load" e src)])]
    [(store)
     (match rands
       [(list tops p off v)
        (unless (prim-type? tops)
          (fail 'rt-check "store needs a (type T) operand" e src))
        (define target (prim-type-value tops))
        (unless (load-store-type? target)
          (fail 'rt-check "store type must be scalar/raw" target src))
        (define p* (check-expr c p))
        (expect-address! (expr-type p*) st e src)
        (define off* (check-expr c off))
        (unify! (make-bnum 64 #f) (expr-type off*) st 'rt-check 'store src)
        (define v* (check-expr c v))
        (unify! target (expr-type v*) st 'rt-check 'store src)
        (ast-prim src void-type 'store (list tops p* off* v*))]
       [_ (fail 'rt-check "bad store" e src)])]
    [(truncate zext sext bitcast)
     (match rands
       [(list tops x)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (define target (prim-type-value tops))
        (define x* (check-expr c x))
        (check-conversion prim target x* e src st)
        (ast-prim src target prim (list tops x*))]
       [_ (fail 'rt-check "bad conversion" e src)])]
    [(object-as-layout layout-as-object)
     (match rands
       [(list x tops)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (define target (prim-type-value tops))
        (define x* (check-expr c x))
        (expect-address! (expr-type x*) st e src)
        (ast-prim src addr-type prim (list x* tops))]
       [_ (fail 'rt-check "bad object/layout conversion" e src)])]
    [(make-foreign)
     (define rs (checked))
     (expect-address! (expr-type (car rs)) st e src)
     (ast-prim src val-type prim rs)]
    [(foreign?)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src bool-type prim rs)]
    [(value-tag)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src (make-bnum 8 #f) prim rs)]
    [(foreign-ptr unsafe-borrow)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src addr-type prim rs)]
    [else (fail 'rt-check (format "unknown primitive: ~a" prim) e src)]))

(define (load-store-type? t)
  (or (type-bnum? t) (type-ptr? t) (type-lambda-ptr? t)
      (memq t '(bool addr char string bytes))))

(define (check-conversion prim target x e src st)
  (define tx (deref (expr-type x) st))
  (define x-ivar? (ivar? tx))
  (define target-lp (type-lambda-ptr? target))
  (define target-ptr (type-ptr? target))
  (define target-bnum (type-bnum? target))
  (define target-char (type-char? target))
  (unless (or target-lp target-ptr target-bnum target-char)
    (fail 'rt-check (format "~a target must be integer/char/ptr/lambda-ptr" prim) e src))
  (define x-lp (type-lambda-ptr? tx))
  (define x-ptr (type-ptr? tx))
  (define x-bnum (type-bnum? tx))
  (define x-char (type-char? tx))
  (unless (or x-lp x-ptr x-bnum x-char (ivar? tx))
    (fail 'rt-check "conversion source must be integer/char/ptr/lambda-ptr" e src))
  (define tw (cond [target-lp 64] [target-ptr 64] [target-bnum (cadr target)]
                   [target-char 32] [else #f]))
  (define sw (cond [x-lp 64] [x-ptr 64] [x-bnum (cadr tx)]
                   [x-char 32] [x-ivar? 64] [else #f]))
  (case prim
    [(truncate)
     (unless (and (or x-bnum x-char x-ivar?)
                  (or target-bnum target-char) (<= tw sw))
       (fail 'rt-check "truncate: target wider than source" e src))]
    [(zext)
     (define x-unsigned? (or x-char (and x-bnum (not (caddr tx)))))
     (unless (and x-unsigned? target-bnum (> tw sw))
       (fail 'rt-check "zext: source must be unsigned/char and target wider" e src))]
    [(sext)
     (unless (and x-bnum (caddr tx) target-bnum (> tw sw))
       (fail 'rt-check "sext: source must be signed and target wider" e src))]
    [(bitcast)
     (cond
       [target-char
        (unless (or x-char (and x-bnum (= sw 32)))
          (fail 'rt-check "bitcast: char target needs char or 32-bit source" e src))]
       [x-char
        (unless (or target-char (and target-bnum (= tw 32)))
          (fail 'rt-check "bitcast: char source needs char or 32-bit target" e src))]
       [(or target-lp target-ptr)
        (unless (or x-lp x-ptr (and x-bnum (= 64 sw)))
          (fail 'rt-check "bitcast: pointer target needs pointer/64-bit source" e src))]
       [(or x-lp x-ptr)
        (unless (= tw 64)
          (fail 'rt-check "bitcast: pointer source needs 64-bit target" e src))]
       [else
        (unless (and x-bnum target-bnum (= tw sw))
          (fail 'rt-check "bitcast: widths must match" e src))])]))

;; ---------------------------------------------------------------------------
;; asm

(define (check-asm c e)
  (define binds (ast-asm-bind e))
  (define first-out
    (for/first ([b (in-list binds)]
                #:when (memq (cadr b) '(out inout)))
      (cadddr b)))
  (ast-asm (ast-src e) (or first-out void-type)
           binds (ast-asm-fixed e) (ast-asm-effects e) (ast-asm-instrs e)))
