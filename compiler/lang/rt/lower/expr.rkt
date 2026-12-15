#lang racket/base

;; Typed-AST expression lowering, including places, aggregates, control flow,
;; calls/tailcalls, and primitives.

(provide lower-exprs
         lower-expr
         lower-place-address
         lower-tail)

(require racket/list
         racket/match
         "../../../common/diagnostic.rkt"
         "../../../common/sexp.rkt"
         "../../../core/api.rkt"
         (prefix-in rt: "../types.rkt")
         "../datum.rkt"
         "state.rkt"
         "asm.rkt")

(define (lower-exprs ctx env st exprs)
  (let loop ([es exprs] [ops '()] [st st])
    (cond
      [(null? es) (values (reverse ops) st)]
      [else
       (define-values (op st*) (lower-expr ctx env st (car es)))
       (loop (cdr es) (cons op ops) st*)])))

;; `lower-expr` keeps the old 4-argument value-returning view for leaf helpers;
;; with a continuation argument it uses the region protocol below.
(define (lower-expr ctx env st e [k #f])
  (if k
      (lower-expr-cps ctx env st e k)
      (lower-expr-values ctx env st e)))

(define (lower-expr-values ctx env st e)
  (if (not (lstate-current-label st))
      (values (core-i 0) st)
      (let ()
        (define result #f)
        (define st*
          (lower-expr-cps ctx env st e
                          (lambda (op s) (set! result (cons op s)) s)))
        (if result
            (values (car result) (cdr result))
            (values (core-i 0) st*)))))

(define (deliver k v st)
  (if (lstate-current-label st)
      (k v st)
      st))

(define (deliver-leaf k thunk)
  (call-with-values thunk (lambda (v st1) (deliver k v st1))))

(define (lower-expr-cps ctx env st e k)
  (case (ast-tag e)
    [(block) (lower-block-exprs-cps ctx env st (ast-ref e 0) k)]
    [(let) (lower-let-value-cps ctx env st e k)]
    [(if) (lower-if-value-cps ctx env st e k)]
    [(when) (lower-when-cps ctx env st e k)]
    [(while) (lower-while-cps ctx env st e k)]
    [(return) (lower-return-cps ctx env st e)]
    [(set) (lower-set-cps ctx env st e k)]
    [(read) (lower-read-cps ctx env st e k)]
    [(addr-of)
     (lower-place ctx env st (ast-ref e 0)
                  (lambda (addr st1) (deliver k addr st1)))]
    [(call) (lower-call-cps ctx env st e k)]
    [(define-var)
     (define st1 (lower-define-var ctx env st e))
     (deliver k (core-i 0) st1)]
    [(literal)
     (deliver-leaf k (lambda () (lower-literal ctx st e)))]
    [(var)
     (deliver-leaf k (lambda () (lower-var ctx env st e)))]
    [(lambda-ptr)
     (define type (ast-type e))
     (define target (ast-ref e 0))
     (define-values (id st1) (new-vreg st type 'temp "lptr"))
     (define st2 (emit-const st1 (ast-src e) (core-v id) (core-c target)))
     (deliver k (core-v id) st2)]
    [(prim)
     (deliver-leaf k (lambda () (lower-prim ctx env st e)))]
    [(make)
     (deliver-leaf k (lambda () (lower-make ctx env st e)))]
    [(zero)
     (deliver-leaf k (lambda () (lower-zero ctx env st e)))]
    [(array-of)
     (deliver-leaf k (lambda () (lower-array-like ctx env st e #f)))]
    [(vector-literal)
     (deliver-leaf k (lambda () (lower-array-like ctx env st e #t)))]
    [(asm)
     (deliver-leaf k (lambda () (lower-asm ctx env st e)))]
    [else
     (deliver k (core-i 0)
              (add-diag st (format "unsupported expression ~a" (ast-tag e)) e))]))

(define (lower-literal ctx st e)
  (define datum (ast-ref e 0))
  (define src (ast-src e))
  (define type (ast-type e))
  (cond
    [(boolean? datum) (values (core-i (if datum 1 0)) st)]
    [(integer? datum) (values (core-i datum) st)]
    [(and (pair? datum) (eq? (car datum) 'char))
     (values (core-i (cadr datum)) st)]
    [(and (pair? datum) (or (eq? (car datum) 'string) (eq? (car datum) 'bytes)))
     ;; Literal data gets a deterministic module-visible global label.  Lowering
     ;; records the bytes in the global init; emitting rodata is a backend
     ;; integration step.
     (define kind (car datum))
     (define bs (cdr datum))
     (define n (lstate-next-const st))
     (define label (list 'const (lctx-fun-label ctx) n))
     (define gtype (project-type type (lctx-decls ctx)))
     (define init (list 'bytes bs))
     (define gdecl (make-core-global label gtype init))
     (define st1 (struct-copy lstate st
                  [next-const (add1 n)]
                  [consts-rev (cons gdecl (lstate-consts-rev st))]))
     (define-values (id st2) (new-vreg st1 type 'temp (symbol->string kind)))
     (values (core-v id)
             (emit-const st2 src (core-v id) (core-g label)))]
    [(and (pair? datum) (eq? (car datum) 'layout-ref))
     (values (core-i 0) st)]
    [else (values (core-i 0) (add-diag st "unsupported literal datum" datum))]))

;; ---------------------------------------------------------------------------
;; aggregate construction / reads

(define (lower-make ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define type-size (type-size-in ctx type))
  (define-values (sid st1) (new-slot st type 'aggregate "make"))
  (define st2 (emit-zero st1 src (core-s sid) type-size))
  (define st3
    (for/fold ([st st2]) ([entry (in-list (ast-ref e 1))])
      (define fk (car entry))
      (define val-e (cdr entry))
      (define ftype (struct-field-type ctx type fk))
      (define off (rt:type-field-offset type fk
                                        (rt-declarations-structs (lctx-decls ctx))))
      (define-values (v st*) (lower-expr ctx env st val-e))
      (define field-size (type-size-in ctx ftype))
      (cond
        [(aggregate? ftype)
         (define-values (field-addr st**)
           (slot-field-address-vreg st* src sid ftype off "faddr"))
         (emit-copy st** src field-addr v field-size)]
        [else
         (emit-store st* src (project-type ftype (lctx-decls ctx))
                     (core-s sid) (core-i off) v)])))
  (define-values (ptr st4) (slot-address-vreg st3 src sid type "agg"))
  (values ptr st4))

(define (lower-zero ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define-values (sid st1) (new-slot st type 'aggregate "zero"))
  (define st2 (emit-zero st1 src (core-s sid) (type-size-in ctx type)))
  (define-values (ptr st3) (slot-address-vreg st2 src sid type "agg"))
  (values ptr st3))

(define (lower-array-like ctx env st e vector?)
  (define src (ast-src e))
  (define type (ast-type e))
  (define elem-type (ast-ref e 0))
  (define elems (ast-ref e 1))
  (define total (type-size-in ctx type))
  (define stride (align-up (type-size-in ctx elem-type)
                           (type-align-in ctx elem-type)))
  (define-values (sid st1) (new-slot st type 'aggregate
                                    (if vector? "vector" "array")))
  (define st2 (emit-zero st1 src (core-s sid) total))
  (define st3
    (for/fold ([st st2]) ([elem (in-list elems)] [idx (in-naturals)])
      (define off (* idx stride))
      (define-values (v st*) (lower-expr ctx env st elem))
      (cond
        [(aggregate? elem-type)
         (define-values (elem-addr st**)
           (slot-field-address-vreg st* src sid elem-type off "eaddr"))
         (emit-copy st** src elem-addr v (type-size-in ctx elem-type))]
        [else
         (emit-store st* src (project-type elem-type (lctx-decls ctx))
                     (core-s sid) (core-i off) v)])))
  (define-values (ptr st4) (slot-address-vreg st3 src sid type "agg"))
  (values ptr st4))

(define (lower-define-var ctx env st e)
  (define key (ast-ref e 0))
  (define type (ast-ref e 1))
  (define init (ast-ref e 2))
  (define src (ast-src e))
  (define loc (env-lookup env key))
  (cond
    [(not init) st] ; declaration without initializer only allocates storage
    [(not loc) (add-diag st "define-var has no storage" key)]
    [else
     (define-values (v st1) (lower-expr ctx env st init))
     (cond
       [(loc-vreg? loc) (emit-mov st1 src (core-v (loc-id loc)) v)]
       [(loc-slot? loc)
        (if (aggregate? type)
            (emit-copy st1 src (core-s (loc-id loc)) v (type-size-in ctx type))
            (emit-store st1 src (project-type type (lctx-decls ctx))
                        (core-s (loc-id loc)) (core-i 0) v))]
       [else (add-diag st1 "define-var bound to bad location" loc)])]))

(define (lower-var ctx env st e)
  (define key (ast-ref e 0))
  (define type (ast-type e))
  (define src (ast-src e))
  (define loc (env-lookup env key))
  (cond
    [(not loc)
     (values (core-i 0) (add-diag st "unbound variable" key))]
    [(loc-vreg? loc)
     (values (core-v (loc-id loc)) st)]
    [(loc-slot? loc)
     (cond
       [(aggregate? type)
        (define-values (id st*) (new-vreg st (rt:make-ptr type) 'temp "agg-addr"))
        (values (core-v id)
                (emit-lea st* src (core-v id) (core-s (loc-id loc)) (core-i 0)))]
       [else
        (define-values (id st*) (new-vreg st type 'temp "load"))
        (values (core-v id)
                (emit-load st* src (project-type type (lctx-decls ctx)) (core-v id) (core-s (loc-id loc)) (core-i 0)))])]
    [(loc-global? loc)
     (cond
       [(aggregate? type)
        (define-values (id st*) (new-vreg st (rt:make-ptr type) 'temp "gaddr"))
        (values (core-v id)
                (emit-const st* src (core-v id) (core-g (loc-label loc))))]
       [else
        (define-values (id st*) (new-vreg st type 'temp "gload"))
        (values (core-v id)
                (emit-global-get st* src (core-v id) (core-g (loc-label loc))))])]
    [else (values (core-i 0) (add-diag st "bad variable location" loc))]))

;; ---------------------------------------------------------------------------
;; assignment / places

;; ---------------------------------------------------------------------------
;; control / binding (CPS region lowering)

(define (constant-bool e)
  (cond
    [(and (ast? e)
          (eq? (ast-tag e) 'literal)
          (boolean? (ast-ref e 0)))
     (if (ast-ref e 0) 'true 'false)]
    [else #f]))

(define (constant-branch-term st src test cb then-l else-l)
  (cond
    [(eq? cb 'true) (emit-jump st src then-l)]
    [(eq? cb 'false) (emit-jump st src else-l)]
    [else (emit-brz st src test else-l then-l)]))

(define (lower-exprs-cps ctx env st exprs k)
  (let loop ([es exprs] [ops '()] [st st])
    (cond
      [(null? es) (k (reverse ops) st)]
      [else
       (lower-expr-cps ctx env st (car es)
         (lambda (v st1) (loop (cdr es) (cons v ops) st1)))])))

(define (lower-block-discard-exprs ctx env st exprs)
  (let loop ([es exprs] [st st])
    (cond
      [(null? es) st]
      [(not (lstate-current-label st)) st]
      [else
       (define st1 (lower-discard ctx env st (car es)))
       (loop (cdr es) st1)])))

(define (lower-block-exprs-cps ctx env st exprs k)
  (cond
    [(null? exprs) (deliver k (core-i 0) st)]
    [else
     (define st1 (lower-block-discard-exprs ctx env st (drop-right exprs 1)))
     (if (lstate-current-label st1)
         (lower-expr-cps ctx env st1 (last exprs) k)
         st1)]))

(define (lower-discard ctx env st e)
  (case (ast-tag e)
    [(block) (lower-block-discard-exprs ctx env st (ast-ref e 0))]
    [(let)
     (lower-let-bindings-cps ctx env st (ast-ref e 0)
       (lambda (st1) (lower-discard ctx env st1 (ast-ref e 1))))]
    [(if) (lower-if-discard-cps ctx env st e)]
    [else
     (lower-expr-cps ctx env st e (lambda (_v st1) st1))]))

(define (write-binding-value ctx b v st)
  (define plan (lctx-plan ctx))
  (define key (binding-key b))
  (define type (binding-type b))
  (define pv (plan-vreg-by-key plan key))
  (define ps (plan-slot-by-key plan key))
  (cond
    [pv
     (define id (plan-vreg-id pv))
     (emit-mov st (binding-src b) (core-v id) v)]
    [ps
     (define id (plan-slot-id ps))
     (if (aggregate? type)
         (emit-copy st (binding-src b) (core-s id) v (type-size-in ctx type))
         (emit-store st (binding-src b) (project-type type (lctx-decls ctx))
                     (core-s id) (core-i 0) v))]
    [else (add-diag st "let binding has no storage" key)]))

(define (lower-let-bindings-cps ctx env st bindings k)
  (let loop ([bs bindings] [st st])
    (cond
      [(null? bs) (k st)]
      [else
       (define b (car bs))
       (lower-expr-cps ctx env st (binding-init b)
         (lambda (v st1)
           (loop (cdr bs) (write-binding-value ctx b v st1))))])))

(define (lower-let-value-cps ctx env st e k)
  (lower-let-bindings-cps ctx env st (ast-ref e 0)
    (lambda (st1)
      (lower-expr-cps ctx env st1 (ast-ref e 1) k))))

(define (lower-let-tail-cps ctx env st e ret-type)
  (lower-let-bindings-cps ctx env st (ast-ref e 0)
    (lambda (st1)
      (lower-tail ctx env st1 (ast-ref e 1) ret-type))))

(define (lower-if-branch-value ctx env st expr join dst-id type mark-normal)
  (lower-expr-cps ctx env st expr
    (lambda (v st1)
      (mark-normal)
      (define st2
        (if (aggregate? type)
            (emit-copy st1 (ast-src expr) (core-s dst-id) v (type-size-in ctx type))
            (emit-mov st1 (ast-src expr) (core-v dst-id) v)))
      (emit-jump st2 (ast-src expr) join))))

(define (lower-if-value-cps ctx env st e k)
  (define src (ast-src e))
  (define type (ast-type e))
  (define test-e (ast-ref e 0))
  (define then-e (ast-ref e 1))
  (define else-e (ast-ref e 2))
  (define cb (constant-bool test-e))
  (if (void-or-never? type)
      (lower-if-discard-cps ctx env st e k)
      (lower-expr-cps ctx env st test-e
        (lambda (test st1)
          (define-values (dst-id st2)
            (if (aggregate? type)
                (new-slot st1 type 'aggregate "if")
                (new-vreg st1 type 'temp "if")))
          (define-values (ls st3) (fresh-blocks st2 3))
          (define then-l (list-ref ls 0))
          (define else-l (list-ref ls 1))
          (define join-l (list-ref ls 2))
          (define st4 (constant-branch-term st3 src test cb then-l else-l))
          (define then-normal? #f)
          (define else-normal? #f)
          (define st5
            (lower-if-branch-value ctx env (start-block st4 then-l)
                                   then-e join-l dst-id type
                                   (lambda () (set! then-normal? #t))))
          (define st6
            (lower-if-branch-value ctx env (start-block st5 else-l)
                                   else-e join-l dst-id type
                                   (lambda () (set! else-normal? #t))))
          (define join-ok?
            (case cb
              [(true) then-normal?]
              [(false) else-normal?]
              [else (or then-normal? else-normal?)]))
          (if join-ok?
              (let ([st7 (start-block st6 join-l)])
                (if (aggregate? type)
                    (let-values ([(ptr st8)
                                  (slot-address-vreg st7 src dst-id type "if")])
                      (k ptr st8))
                    (k (core-v dst-id) st7)))
              st6)))))

(define (lower-if-discard-cps ctx env st e [k #f])
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define then-e (ast-ref e 1))
  (define else-e (ast-ref e 2))
  (define cb (constant-bool test-e))
  (lower-expr-cps ctx env st test-e
    (lambda (test st1)
      (define-values (ls st2) (fresh-blocks st1 3))
      (define then-l (list-ref ls 0))
      (define else-l (list-ref ls 1))
      (define join-l (list-ref ls 2))
      (define st3 (constant-branch-term st2 src test cb then-l else-l))
      (define then-normal? #f)
      (define else-normal? #f)
      (define st4
        (let ([s0 (start-block st3 then-l)])
          (define s1 (lower-discard ctx env s0 then-e))
          (if (lstate-current-label s1)
              (begin (set! then-normal? #t)
                     (emit-jump s1 (ast-src then-e) join-l))
              s1)))
      (define st5
        (let ([s0 (start-block st4 else-l)])
          (define s1 (lower-discard ctx env s0 else-e))
          (if (lstate-current-label s1)
              (begin (set! else-normal? #t)
                     (emit-jump s1 (ast-src else-e) join-l))
              s1)))
      (define join-ok?
        (case cb
          [(true) then-normal?]
          [(false) else-normal?]
          [else (or then-normal? else-normal?)]))
      (if join-ok?
          (let ([st6 (start-block st5 join-l)])
            (if k (k (core-i 0) st6) st6))
          st5))))

(define (lower-if-tail ctx env st e ret-type)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define cb (constant-bool test-e))
  (lower-expr-cps ctx env st test-e
    (lambda (test st1)
      (define-values (ls st2) (fresh-blocks st1 2))
      (define then-l (list-ref ls 0))
      (define else-l (list-ref ls 1))
      (define st3 (constant-branch-term st2 src test cb then-l else-l))
      (define st4
        (lower-tail ctx env (start-block st3 then-l) (ast-ref e 1) ret-type))
      (lower-tail ctx env (start-block st4 else-l) (ast-ref e 2) ret-type))))

(define (lower-when-cps ctx env st e k)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define body (ast-ref e 1))
  (lower-expr-cps ctx env st test-e
    (lambda (test st1)
      (define-values (ls st2) (fresh-blocks st1 2))
      (define body-l (list-ref ls 0))
      (define exit-l (list-ref ls 1))
      (define st3 (emit-brz st2 src test exit-l body-l))
      (define st4 (lower-discard ctx env (start-block st3 body-l) body))
      (define st5
        (if (lstate-current-label st4)
            (emit-jump st4 src exit-l)
            st4))
      (define st6 (start-block st5 exit-l))
      (deliver k (core-i 0) st6))))

(define (lower-while-cps ctx env st e k)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define body (ast-ref e 1))
  (define-values (ls st1) (fresh-blocks st 3))
  (define head-l (list-ref ls 0))
  (define body-l (list-ref ls 1))
  (define exit-l (list-ref ls 2))
  (define st2 (emit-jump st1 src head-l))
  (define st3 (start-block st2 head-l))
  (lower-expr-cps ctx env st3 test-e
    (lambda (test st4)
      (define st5 (emit-brz st4 src test exit-l body-l))
      (define st6 (lower-discard ctx env (start-block st5 body-l) body))
      (define st7
        (if (lstate-current-label st6)
            (emit-jump st6 src head-l)
            st6))
      (define st8 (start-block st7 exit-l))
      (deliver k (core-i 0) st8))))

(define (lower-place ctx env st p k)
  (define src (place-src p))
  (define type (place-type p))
  (case (place-tag p)
    [(var)
     (define key (place-ref p 0))
     (define loc (env-lookup env key))
     (cond
       [(not loc)
        (k (core-i 0) (add-diag st "unbound place variable" key))]
       [(loc-slot? loc)
        (define-values (addr st*) (slot-address-vreg st src (loc-id loc) type "addr"))
        (k addr st*)]
       [(loc-global? loc)
        (define-values (id st*) (new-vreg st (rt:make-ptr type) 'temp "gaddr"))
        (define st** (emit-const st* src (core-v id) (core-g (loc-label loc))))
        (k (core-v id) st**)]
       [else
        (k (core-i 0)
           (add-diag st "address of a scalar vreg; storage should use a slot" key))])]
    [(field)
     (define base (place-ref p 0))
     (define field-key (place-ref p 1))
     (define base-type (place-type base))
     (define struct-label
       (and (pair? base-type) (eq? (car base-type) 'struct) (cadr base-type)))
     (define sd (and struct-label (decl-struct (lctx-decls ctx) struct-label)))
     (define off (and sd (struct-field-offset sd field-key)))
     (if (not off)
         (k (core-i 0) (add-diag st "unknown struct field/offset" field-key))
         (lower-place ctx env st base
           (lambda (base-addr st1)
             (define-values (id st2)
               (new-vreg st1 (rt:make-ptr type) 'temp "faddr"))
             (define st3 (emit-lea st2 src (core-v id) base-addr (core-i off)))
             (k (core-v id) st3))))]
    [(index)
     (define base (place-ref p 0))
     (define idx-e (place-ref p 1))
     (define base-type (place-type base))
     (define elem
       (and (pair? base-type) (memq (car base-type) '(array vector))
            (cadr base-type)))
     (if (not elem)
         (k (core-i 0) (add-diag st "index base is not an array" base-type))
         (lower-place ctx env st base
           (lambda (base-addr st1)
             (lower-expr-cps ctx env st1 idx-e
               (lambda (idx st2)
                 (define stride (array-stride elem (lctx-decls ctx)))
                 (define-values (off st3)
                   (new-vreg st2 '(bnum 64 #f) 'temp "idx"))
                 (define st4 (emit-binop st3 src 'mul (core-v off) idx (core-i stride)))
                 (define-values (id st5)
                   (new-vreg st4 (rt:make-ptr type) 'temp "iaddr"))
                 (define st6 (emit-lea st5 src (core-v id) base-addr (core-v off)))
                 (k (core-v id) st6))))))]
    [(deref)
     (lower-expr-cps ctx env st (place-ref p 0)
       (lambda (addr st1)
         (define-values (addr* st2) (ensure-addr-vreg st1 src addr))
         (k addr* st2)))]
    [else (k (core-i 0) (add-diag st "bad place" p))]))

(define (lower-place-address ctx env st p)
  (define out #f)
  (define st*
    (lower-place ctx env st p (lambda (addr s) (set! out (cons addr s)) s)))
  (if out
      (values (car out) (cdr out))
      (values (core-i 0) st*)))

(define (lower-read-cps ctx env st e k)
  (define place (ast-ref e 0))
  (define type (ast-type e))
  (define src (ast-src e))
  (lower-place ctx env st place
    (lambda (addr st1)
      (if (aggregate? type)
          (let-values ([(sid st2) (new-slot st1 type 'aggregate "read")])
            (define st3 (emit-copy st2 src (core-s sid) addr
                                   (type-size-in ctx type)))
            (let-values ([(ptr st4)
                          (slot-address-vreg st3 src sid type "agg")])
              (deliver k ptr st4)))
          (let-values ([(id st2) (new-vreg st1 type 'temp "load")])
            (define st3
              (emit-load st2 src (project-type type (lctx-decls ctx))
                         (core-v id) addr (core-i 0)))
            (deliver k (core-v id) st3))))))

(define (lower-set-cps ctx env st e k)
  (define place (ast-ref e 0))
  (define value-e (ast-ref e 1))
  (define src (ast-src e))
  ;; Evaluation order: rhs first, then place address subexpressions.
  (lower-expr-cps ctx env st value-e
    (lambda (value st1)
      (define var-loc
        (and (eq? (place-tag place) 'var)
             (env-lookup env (place-ref place 0))))
      (if (and var-loc (loc-vreg? var-loc))
          (deliver k (core-i 0)
                   (emit-mov st1 src (core-v (loc-id var-loc)) value))
          (lower-place ctx env st1 place
            (lambda (addr st2)
              (define pt (place-type place))
              (define st3
                (if (aggregate? pt)
                    (emit-copy st2 src addr value (type-size-in ctx pt))
                    (emit-store st2 src (project-type pt (lctx-decls ctx))
                                addr (core-i 0) value)))
              (deliver k (core-i 0) st3)))))))

(define (lower-return-cps ctx env st e)
  (define src (ast-src e))
  (define value-e (ast-ref e 0))
  (define ret-type (lctx-ret-type ctx))
  (cond
    [(not value-e) (emit-ret st src #f)]
    [(and (tail-call-expr? value-e)
          (not (aggregate? (ast-type value-e))))
     (lower-tail-call-cps ctx env st value-e)]
    [else
     (lower-expr-cps ctx env st value-e
       (lambda (v st1)
         (if (aggregate? ret-type)
             (emit-aggregate-return ctx src st1 v ret-type)
             (emit-ret st1 src v))))]))

(define (emit-aggregate-return ctx src st v value-type)
  (define sret-ids (storage-plan-sret (lctx-plan ctx)))
  (cond
    [(null? sret-ids)
     (emit-ret (add-diag st "missing sret slot for aggregate return" value-type)
               src #f)]
    [else
     (define sid (car sret-ids))
     (define ptr-type (rt:make-ptr value-type))
     (define-values (sret-v st2)
       (new-vreg st ptr-type 'temp "sret"))
     (define st3
       (emit-load st2 src (project-type ptr-type (lctx-decls ctx))
                  (core-v sret-v) (core-s sid) (core-i 0)))
     (define st4
       (emit-copy st3 src (core-v sret-v) v
                  (type-size-in ctx value-type)))
     (emit-ret st4 src #f)]))

(define (lower-block-tail-cps ctx env st exprs ret-type)
  (cond
    [(null? exprs) (emit-ret st #f #f)]
    [else
     (define st1 (lower-block-discard-exprs ctx env st (drop-right exprs 1)))
     (if (lstate-current-label st1)
         (lower-tail ctx env st1 (last exprs) ret-type)
         st1)]))

(define (tail-call-expr? e)
  (and (pair? e) (eq? (ast-tag e) 'call)))

(define (emit-tail-return ctx src st v ret-type)
  (cond
    [(void-or-never? ret-type) (emit-ret st src #f)]
    [(aggregate? ret-type) (emit-aggregate-return ctx src st v ret-type)]
    [else (emit-ret st src v)]))

(define (lower-tail ctx env st e ret-type)
  (case (ast-tag e)
    [(return) (lower-return-cps ctx env st e)]
    [(block) (lower-block-tail-cps ctx env st (ast-ref e 0) ret-type)]
    [(if) (lower-if-tail ctx env st e ret-type)]
    [(let) (lower-let-tail-cps ctx env st e ret-type)]
    [(when while)
     (lower-expr-cps ctx env st e
       (lambda (_v st1) (emit-ret st1 (ast-src e) #f)))]
    [else
     (cond
       [(and (tail-call-expr? e)
             (eq? (aggregate? (ast-type e)) (aggregate? ret-type)))
        (lower-tail-call-cps ctx env st e)]
       [else
        (lower-expr-cps ctx env st e
          (lambda (v st1)
            (emit-tail-return ctx (ast-src e) st1 v ret-type)))])]))

(define (lower-tail-call-cps ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define target (ast-ref e 0))
  (define rands (ast-ref e 1))
  (lower-exprs-cps ctx env st rands
    (lambda (ops st1)
      (cond
        [(aggregate? type)
         (define sret-ids (storage-plan-sret (lctx-plan ctx)))
         (cond
           [(null? sret-ids)
            (add-diag st1 "missing sret slot for aggregate tailcall" e)]
           [else
            (define sid (car sret-ids))
            (define ptr-type (rt:make-ptr type))
            (define-values (sret-v st2)
              (new-vreg st1 ptr-type 'temp "sret"))
            (define st3
              (emit-load st2 src (project-type ptr-type (lctx-decls ctx))
                         (core-v sret-v) (core-s sid) (core-i 0)))
            (define instr
              (apply core-instr
                     (append (list 'tailcall src (core-c target))
                             ops
                             (list (core-v sret-v)))))
            (emit-term st3 instr)])]
        [else
         (define instr
           (apply core-instr
                  (append (list 'tailcall src (core-c target)) ops)))
         (emit-term st1 instr)]))))

(define (lower-call-cps ctx env st e k)
  (define src (ast-src e))
  (define type (ast-type e))
  (define target (ast-ref e 0))
  (define rands (ast-ref e 1))
  (lower-exprs-cps ctx env st rands
    (lambda (ops st1)
      (cond
        [(aggregate? type)
         (define-values (sid st2) (new-slot st1 type 'aggregate "callret"))
         (define-values (sret-arg st3)
           (slot-address-vreg st2 src sid type "sret-arg"))
         (define-values (ret-label st4) (fresh-ret st3))
         (define st5
           (emit-instr st4
                       (apply core-instr
                              (append (list 'call src #f (core-c target))
                                      ops
                                      (list sret-arg ret-label)))))
         (define-values (result-ptr st6)
           (slot-address-vreg st5 src sid type "callret"))
         (deliver k result-ptr st6)]
        [else
         (define dst? (not (void-or-never? type)))
         (define-values (dst st2)
           (if dst?
               (new-vreg st1 type 'temp "ret")
               (values #f st1)))
         (define-values (ret-label st3) (fresh-ret st2))
         (define dst-op (if dst? (core-v dst) #f))
         (define st4
           (emit-call st3 src dst-op (core-c target) ops ret-label))
         (deliver k (or dst-op (core-i 0)) st4)]))))

;; ---------------------------------------------------------------------------
;; primitives

(define (lower-prim ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define name (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define decl-structs (rt-declarations-structs (lctx-decls ctx)))
  (define (lower-rands* rs) (lower-exprs ctx env st rs))
  (define (arity n)
    (and (= (length rands) n) #t))

  (define (lower-typed-prim)
    (case name
      [(sizeof array-bytes)
       (unless (arity 1) (error 'rt-lower "bad sizeof arity"))
       (define t (prim-type-value (car rands)))
       (list (core-i (rt:type-size t decl-structs)) st)]
      [(alignof)
       (unless (arity 1) (error 'rt-lower "bad alignof arity"))
       (define t (prim-type-value (car rands)))
       (list (core-i (rt:type-align t decl-structs)) st)]
      [(offsetof)
       (unless (arity 2) (error 'rt-lower "bad offsetof arity"))
       (define t (prim-type-value (car rands)))
       (define fk (prim-field-value (cadr rands)))
       (define off (rt:type-field-offset t fk decl-structs))
       (if off
           (list (core-i off) st)
           (list (core-i 0) (add-diag st "unknown offsetof field" fk)))]
      [(load)
       (unless (arity 3) (error 'rt-lower "bad load arity"))
       (match-define (list tops p-e off-e) rands)
       (define target (prim-type-value tops))
       (define-values (base0 st0) (lower-expr ctx env st p-e))
       (define-values (base st1) (ensure-addr-vreg st0 src base0))
       (define-values (off st2) (lower-expr ctx env st1 off-e))
       (define-values (addr st3)
         (cond
           [(core-operand-imm? off) (values base st2)]
           [else
            (define-values (a st*) (new-vreg st2 (rt:make-ptr (rt:make-bnum 8 #f)) 'temp "laddr"))
            (values (core-v a)
                    (emit-binop st* src 'add (core-v a) base off))]))
       (define-values (dst st4) (new-vreg st3 target 'temp "load"))
       (define off0 (if (core-operand-imm? off) off (core-i 0)))
       (list (core-v dst)
               (emit-load st4 src (project-type target (lctx-decls ctx)) (core-v dst) addr off0))]
      [(store)
       (unless (arity 4) (error 'rt-lower "bad store arity"))
       (match-define (list tops p-e off-e v-e) rands)
       (define target (prim-type-value tops))
       (define-values (base0 st0) (lower-expr ctx env st p-e))
       (define-values (base st1) (ensure-addr-vreg st0 src base0))
       (define-values (off st2) (lower-expr ctx env st1 off-e))
       (define-values (val st3) (lower-expr ctx env st2 v-e))
       (define-values (addr st4)
         (cond
           [(core-operand-imm? off) (values base st3)]
           [else
            (define-values (a st*) (new-vreg st3 (rt:make-ptr (rt:make-bnum 8 #f)) 'temp "saddr"))
            (values (core-v a)
                    (emit-binop st* src 'add (core-v a) base off))]))
       (define off0 (if (core-operand-imm? off) off (core-i 0)))
       (list (core-i 0)
               (emit-store st4 src (project-type target (lctx-decls ctx)) addr off0 val))]
      [(truncate zext sext bitcast)
       (unless (arity 2) (error 'rt-lower "bad conversion arity"))
       (match-define (list tops x-e) rands)
       (define target-type (prim-type-value tops))
       (define target-core (project-type target-type (lctx-decls ctx)))
       (define-values (v st1) (lower-expr ctx env st x-e))
       (define-values (dst st2) (new-vreg st1 target-type 'temp (symbol->string name)))
       (define st3 (emit-mov st2 src (core-v dst) v))
       (define st4
         (if (type-bnum? target-core)
             (emit-norm st3 src (core-v dst) (core-v dst) target-core)
             st3))
       (list (core-v dst) st4)]
      [(object-as-layout layout-as-object)
       (unless (arity 2) (error 'rt-lower "bad object/layout conversion arity"))
       (match-define (list x-e tops) rands)
       (define target (prim-type-value tops))
       (define-values (v st1) (lower-expr ctx env st x-e))
       (define-values (dst st2) (new-vreg st1 type 'temp "cast"))
       (list (core-v dst) (emit-mov st2 src (core-v dst) v))]
      [(make-foreign)
       (unless (arity 1) (error 'rt-lower "bad make-foreign arity"))
       (define-values (v st1) (lower-expr ctx env st (car rands)))
       (define-values (dst st2) (new-vreg st1 'val 'temp "foreign"))
       ;; Foreign pointers are tagged with low bits 100.
       (list (core-v dst)
             (emit-binop st2 src 'or (core-v dst) v (core-i 4)))]
      [(foreign?)
       (unless (arity 1) (error 'rt-lower "bad foreign? arity"))
       (define-values (v st1) (lower-expr ctx env st (car rands)))
       (define-values (masked st2) (new-vreg st1 '(bnum 8 #f) 'temp "vtmp"))
       (define st3 (emit-binop st2 src 'and (core-v masked) v (core-i 7)))
       (define-values (dst st4) (new-vreg st3 'bool 'temp "foreign?"))
       (list (core-v dst)
             (emit-cmp st4 src 'eq (core-v dst) (core-v masked) (core-i 4)))]
      [(foreign-ptr unsafe-borrow)
       (unless (arity 1) (error 'rt-lower "bad foreign conversion arity"))
       (define-values (v st1) (lower-expr ctx env st (car rands)))
       (define-values (dst st2) (new-vreg st1 type 'temp "foreign-ptr"))
       (list (core-v dst)
             (emit-binop st2 src 'and (core-v dst) v (core-i -8)))]
      [(value-tag)
       (unless (arity 1) (error 'rt-lower "bad value-tag arity"))
       (define-values (v st1) (lower-expr ctx env st (car rands)))
       (define-values (dst st2) (new-vreg st1 type 'temp "value-tag"))
       (define st3 (emit-binop st2 src 'and (core-v dst) v (core-i 7)))
       (list (core-v dst)
             (emit-norm st3 src (core-v dst) (core-v dst)
                        (project-type type (lctx-decls ctx))))]
      [else #f]))
  (define typed-result (lower-typed-prim))
  (if typed-result
      (values (car typed-result) (cadr typed-result))
      (let ()
        (define (norm-result st0 dst)
          (if (and (rt:type-bnum? type) (not (void-or-never? type))
                   (< (cadr type) 64))
              (emit-norm st0 src (core-v dst) (core-v dst)
                         (project-type type (lctx-decls ctx)))
              st0))
        (define (emit-binop-dst op a b st0)
          (define-values (dst st2) (new-vreg st0 type 'temp (symbol->string name)))
          (define st3 (emit-binop st2 src op (core-v dst) a b))
          (values dst (norm-result st3 dst)))
        (define (fold-left-binop op)
          (if (< (length rands) 2)
              (values (core-i 0) (add-diag st "bad primitive arity" e))
              (let loop ([rs rands] [st0 st] [acc #f])
                (cond
                  [(null? rs) (values acc st0)]
                  [else
                   (define-values (v st1) (lower-expr ctx env st0 (car rs)))
                   (if acc
                       (let-values ([(dst st2) (emit-binop-dst op acc v st1)])
                         (loop (cdr rs) st2 (core-v dst)))
                       (loop (cdr rs) st1 v))]))))
        (define (binary-binop op)
          (if (arity 2)
              (let-values ([(a st1) (lower-expr ctx env st (car rands))])
                (let-values ([(b st2) (lower-expr ctx env st1 (cadr rands))])
                  (let-values ([(dst st3) (emit-binop-dst op a b st2)])
                    (values (core-v dst) st3))))
              (values (core-i 0) (add-diag st "bad primitive arity" e))))
        ;; Unary integer ops keep the operand type and normalize narrow
        ;; results.  `reverse?` swaps the operands for neg: 0 - x (not x - 0).
        (define (unop op reverse?)
          (if (arity 1)
              (let-values ([(x st1) (lower-expr ctx env st (car rands))])
                (define a (if reverse? (core-i 0) x))
                (define b (if reverse? x (core-i -1)))
                (let-values ([(dst st2) (new-vreg st1 type 'temp (symbol->string name))])
                  (define st3 (emit-binop st2 src op (core-v dst) a b))
                  (define st4 (norm-result st3 dst))
                  (values (core-v dst) st4)))
              (values (core-i 0) (add-diag st "bad primitive arity" e))))
        (define (emit-cmp-dst cc a b st0)
          (define-values (dst st2) (new-vreg st0 'bool 'temp "cmp"))
          (values (core-v dst)
                  (emit-cmp st2 src cc (core-v dst) a b)))
        (define (cmp-binary cc)
          (if (arity 2)
              (let-values ([(a st1) (lower-expr ctx env st (car rands))])
                (let-values ([(b st2) (lower-expr ctx env st1 (cadr rands))])
                  (emit-cmp-dst cc a b st2)))
              (values (core-i 0) (add-diag st "bad comparison arity" e))))
        (define (chain-cmp cc)
          (if (< (length rands) 2)
              (values (core-i 0) (add-diag st "bad comparison arity" e))
              (let-values ([(v0 st0) (lower-expr ctx env st (car rands))])
                (let loop ([rs (cdr rands)] [prev v0] [st1 st0] [acc #f])
                  (cond
                    [(null? rs)
                     (values (or acc (core-i 0)) st1)]
                    [else
                     (define-values (v st2) (lower-expr ctx env st1 (car rs)))
                     (define-values (c st3) (emit-cmp-dst cc prev v st2))
                     (define-values (acc* st4)
                       (if acc
                           (let-values ([(dst st*) (new-vreg st3 'bool 'temp "chain")])
                             (define st** (emit-binop st* src 'and (core-v dst) acc c))
                             (values (core-v dst) st**))
                           (values c st3)))
                     (loop (cdr rs) v st4 acc*)])))))
        (case name
          [(+ - * / rem band bor bxor)
           (fold-left-binop
            (case name
              [(+) 'add]
              [(-) 'sub]
              [(*) 'mul]
              [(/) (if (and (rt:type-bnum? type) (not (caddr type))) 'divu 'div)]
              [(rem) (if (and (rt:type-bnum? type) (not (caddr type))) 'remu 'rem)]
              [(band) 'and]
              [(bor) 'or]
              [(bxor) 'xor]))]
          [(shl shr sar)
           (binary-binop (case name [(shl) 'shl] [(shr) 'shr] [(sar) 'sar]))]
          [(neg) (unop 'sub #t)]
          [(bnot) (unop 'xor #f)]
          [(=) (chain-cmp 'eq)]
          [(!=) (cmp-binary 'ne)]
          [(<) (chain-cmp 'lt)]
          [(<=) (chain-cmp 'le)]
          [(>) (chain-cmp 'gt)]
          [(>=) (chain-cmp 'ge)]
          [(land lor)
           (fold-left-binop (if (eq? name 'land) 'and 'or))]
          [(lnot)
           (if (arity 1)
               (let-values ([(v st1) (lower-expr ctx env st (car rands))])
                 (let-values ([(dst st2) (new-vreg st1 'bool 'temp "lnot")])
                   (values (core-v dst)
                           (emit-binop st2 src 'xor (core-v dst) v (core-i 1)))))
               (values (core-i 0) (add-diag st "bad lnot arity" e)))]
          [(ptr-add) (binary-binop 'add)]
          [(ptr-sub) (binary-binop 'sub)]
          [(ptr-diff) (binary-binop 'sub)]
          [(ptr-null)
           (let-values ([(dst st1) (new-vreg st type 'temp "null")])
             (values (core-v dst) (emit-const st1 src (core-v dst) (core-i 0))))]
          [(ptr-null?)
           (if (arity 1)
               (let-values ([(v st1) (lower-expr ctx env st (car rands))])
                 (let-values ([(dst st2) (new-vreg st1 'bool 'temp "null?")])
                   (values (core-v dst)
                           (emit-cmp st2 src 'eq (core-v dst) v (core-i 0)))))
               (values (core-i 0) (add-diag st "bad ptr-null? arity" e)))]
          [else
           (values (core-i 0)
                   (add-diag st (format "primitive ~a is not lowered yet" name) e))]))))
