#lang racket/base

;; rt typed AST + storage-plan -> core IR.
;;
;; v1 slice: scalar values, let/begin/if/when/while/return, direct calls,
;; lambda-ptr/call-ptr, arithmetic/comparison primitives, scalar globals.
;; Aggregates and asm are diagnosed as unsupported for now.

(provide lower-fun
         lower-fun*
         lower-module
         lower-typed-module
         lower-place-address)

(require racket/list
         racket/match
         "../../common/diagnostic.rkt"
         "../../core/api.rkt"
         (prefix-in rt: "types.rkt")
         "datum.rkt")

;; ---------------------------------------------------------------------------
;; internal state

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(struct lctx (plan decls fun-label) #:transparent)

(struct lstate
  (next-vreg next-slot next-block next-ret
   vregs-rev slots-rev done-rev
   current-label current-instrs-rev diags-rev
   consts-rev next-const)
  #:transparent)

(define (loc-vreg id) (list 'loc-vreg id))
(define (loc-slot id) (list 'loc-slot id))
(define (loc-global label) (list 'loc-global label))

(define (loc-vreg? x) (tagged? x 'loc-vreg))
(define (loc-slot? x) (tagged? x 'loc-slot))
(define (loc-global? x) (tagged? x 'loc-global))
(define (loc-id x) (cadr x))
(define (loc-label x) (cadr x))

(define (env-lookup env key)
  (define p (assoc key env))
  (and p (cdr p)))

(define (env-extend env key loc)
  (cons (cons key loc) env))

(define (diag who msg form)
  (make-diagnostic who msg form))

(define (add-diag st msg form)
  (struct-copy lstate st
               [diags-rev (cons (diag 'rt-lower msg form)
                                (lstate-diags-rev st))]))

(define (add-diagnostics st ds)
  (for/fold ([st st]) ([d (in-list ds)])
    (struct-copy lstate st
                 [diags-rev (cons d (lstate-diags-rev st))])))

;; ---------------------------------------------------------------------------
;; plan helpers

(define (plan-vreg-by-key plan key)
  (findf (lambda (v) (equal? key (plan-vreg-key v)))
         (storage-plan-vregs plan)))

(define (plan-slot-by-key plan key)
  (findf (lambda (s) (equal? key (plan-slot-key s)))
         (storage-plan-slots plan)))

(define (plan-param-by-key plan key)
  (findf (lambda (p) (equal? key (plan-param-key p)))
         (storage-plan-params plan)))

(define (plan-slot-by-id plan id)
  (findf (lambda (s) (= id (plan-slot-id s)))
         (storage-plan-slots plan)))

(define (max-id xs id)
  (for/fold ([m -1]) ([x (in-list xs)])
    (max m (id x))))

(define (project-type t) (rt:type->lower-type t))

(define (plan-core-vreg v)
  (make-core-vreg (plan-vreg-id v) (project-type (plan-vreg-type v))
                  (plan-vreg-kind v) (plan-vreg-name v)
                  (plan-vreg-key v)))

(define (plan-core-slot s)
  (make-core-slot (plan-slot-id s) (project-type (plan-slot-type s))
                  (plan-slot-kind s) (plan-slot-name s)))

(define (check-plan-vregs plan st)
  (for/fold ([st st]) ([pv (in-list (storage-plan-vregs plan))])
    (if (rt:type-register-allocatable? (plan-vreg-type pv))
        st
        (add-diag st "storage-plan vreg type is not register-allocatable" pv))))

(define (initial-state plan)
  (define pvs (storage-plan-vregs plan))
  (define pss (storage-plan-slots plan))
  (lstate (add1 (max-id pvs plan-vreg-id))
          (add1 (max-id pss plan-slot-id))
          1 0
          (reverse (map plan-core-vreg pvs))
          (reverse (map plan-core-slot pss))
          '()
          (list 'block 0)
          '()
          '()
          '()
          0))

(define (new-vreg st type kind name)
  (define id (lstate-next-vreg st))
  (define v (make-core-vreg id (project-type type) kind name #f))
  (values id
          (struct-copy lstate st
                       [next-vreg (add1 id)]
                       [vregs-rev (cons v (lstate-vregs-rev st))])))

(define (new-slot st type kind name)
  (define id (lstate-next-slot st))
  (define s (make-core-slot id (project-type type) kind name))
  (values id
          (struct-copy lstate st
                       [next-slot (add1 id)]
                       [slots-rev (cons s (lstate-slots-rev st))])))

(define (fresh-block st)
  (define label (list 'block (lstate-next-block st)))
  (values label
          (struct-copy lstate st
                       [next-block (add1 (lstate-next-block st))])))

(define (fresh-blocks st n)
  (let loop ([n n] [st st] [acc '()])
    (cond
      [(zero? n) (values (reverse acc) st)]
      [else
       (define-values (l st*) (fresh-block st))
       (loop (sub1 n) st* (cons l acc))])))

(define (fresh-ret st)
  (define label (list 'ret (lstate-next-ret st)))
  (values label
          (struct-copy lstate st
                       [next-ret (add1 (lstate-next-ret st))])))

(define (start-block st label)
  (struct-copy lstate st
               [current-label label]
               [current-instrs-rev '()]))

(define (ensure-block st)
  (if (lstate-current-label st)
      (values (lstate-current-label st) st)
      (let-values ([(label st*) (fresh-block st)])
        (values label (start-block st* label)))))

(define (emit-instr st instr)
  (define-values (_label st*) (ensure-block st))
  (struct-copy lstate st*
               [current-instrs-rev
                (cons instr (lstate-current-instrs-rev st*))]))

(define (emit-term st term)
  (define-values (label st*) (ensure-block st))
  (define block
    (make-core-block label
                     (reverse (lstate-current-instrs-rev st*))
                     term
                     (core-instr-src term)))
  (struct-copy lstate st*
               [done-rev (cons block (lstate-done-rev st*))]
               [current-label #f]
               [current-instrs-rev '()]))

(define (finish-state st)
  (if (lstate-current-label st)
      (emit-term st (core-instr 'ret #f #f))
      st))

;; ---------------------------------------------------------------------------
;; CFG prune

(define (term-targets t)
  (case (core-instr-op t)
    [(jump) (list (list-ref (core-instr-args t) 0))]
    [(brz brnz) (list (list-ref (core-instr-args t) 1)
                      (list-ref (core-instr-args t) 2))]
    [(ret) '()]
    [else '()]))

(define (prune-blocks blocks entry)
  (define (walk todo seen)
    (cond
      [(null? todo) seen]
      [else
       (define l (car todo))
       (cond
         [(member l seen) (walk (cdr todo) seen)]
         [else
          (define b (findf (lambda (b) (equal? l (core-block-label b))) blocks))
          (define next (if b (term-targets (core-block-term b)) '()))
          (walk (append next (cdr todo)) (cons l seen))])]))
  (define reachable (walk (list entry) '()))
  (for/list ([b (in-list blocks)]
             #:when (member (core-block-label b) reachable))
    b))

;; ---------------------------------------------------------------------------
;; environments / params

(define (global-env decls)
  (for/list ([g (in-list (rt-declarations-globals decls))])
    (cons (global-decl-key g) (loc-global (global-decl-label g)))))

(define (lower-params ctx tf st env)
  (define plan (lctx-plan ctx))
  (define src (typed-fun-src tf))
  (let loop ([fs (typed-fun-formals tf)] [env env] [st st])
    (cond
      [(null? fs) (values env st)]
      [else
       (define f (car fs))
       (define key (typed-formal-key f))
       (define type (typed-formal-type f))
       (define p (plan-param-by-key plan key))
       (cond
         [(not p)
          (loop (cdr fs) env (add-diag st "missing param slot" f))]
         [else
          (define slot (plan-param-slot p))
          (define pv (plan-vreg-by-key plan key))
          (cond
            [pv
             (define id (plan-vreg-id pv))
             (define st* (emit-instr st (core-instr 'load src (project-type type)
                                                    (core-v id) (core-s slot)
                                                    (core-i 0))))
             (loop (cdr fs) (env-extend env key (loc-vreg id)) st*)]
            [else
             (loop (cdr fs) (env-extend env key (loc-slot slot)) st)])])])))

(define (core-params tf plan)
  (define ps
    (sort (storage-plan-params plan) < #:key plan-param-index))
  (define source
    (for/list ([p (in-list ps)])
      (define f (findf (lambda (x) (equal? (plan-param-key p) (typed-formal-key x)))
                       (typed-fun-formals tf)))
      (make-core-param (plan-param-slot p)
                       (project-type (if f (typed-formal-type f) 'addr))
                       (if f (typed-formal-name f) 'param))))
  (define sret
    (for/list ([id (in-list (storage-plan-sret plan))])
      (define s (plan-slot-by-id plan id))
      (make-core-param id (project-type (if s (plan-slot-type s) (make-ptr (typed-fun-ret tf)))) "sret")))
  (append source sret))

;; ---------------------------------------------------------------------------
;; helpers for instructions

(define (i op src . args) (apply core-instr op src args))

(define (emit-mov st src dst val)
  (emit-instr st (i 'mov src dst val)))

(define (emit-store st src type base off val)
  (emit-instr st (i 'store src type base off val)))

(define (emit-load st src type dst base off)
  (emit-instr st (i 'load src type dst base off)))

(define (emit-lea st src dst base off)
  (emit-instr st (i 'lea src dst base off)))

(define (emit-const st src dst val)
  (emit-instr st (i 'const src dst val)))

(define (emit-global-get st src dst global)
  (emit-instr st (i 'global-get src dst global)))

(define (emit-global-set st src global val)
  (emit-instr st (i 'global-set src global val)))

(define (emit-binop st src op dst a b)
  (emit-instr st (i 'binop src op dst a b)))

(define (emit-cmp st src cc dst a b)
  (emit-instr st (i 'cmp src cc dst a b)))

(define (emit-norm st src dst val type)
  (emit-instr st (i 'norm src dst val type)))

(define (emit-jump st src label)
  (emit-term st (i 'jump src label)))

(define (emit-brz st src value zero-label nonzero-label)
  (emit-term st (i 'brz src value zero-label nonzero-label)))

(define (emit-ret st src value)
  (emit-term st (i 'ret src value)))

(define (emit-call st src dst code rands ret-label)
  (emit-instr st (apply core-instr
                        (append (list 'call src dst code)
                                rands
                                (list ret-label)))))

;; ---------------------------------------------------------------------------
;; type helpers

(define (void-or-never? t)
  (or (rt:type-void? t) (rt:type-never? t)))

(define (aggregate? t) (rt:type-aggregate? t))

(define (bnum-narrow? t)
  (and (rt:type-bnum? t) (< (cadr t) 64)))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (array-stride elem decls)
  (rt:type-size elem (rt-declarations-structs decls)))

;; ---------------------------------------------------------------------------
;; expression lowering

(define (lower-exprs ctx env st exprs)
  (let loop ([es exprs] [ops '()] [st st])
    (cond
      [(null? es) (values (reverse ops) st)]
      [else
       (define-values (op st*) (lower-expr ctx env st (car es)))
       (loop (cdr es) (cons op ops) st*)])))

(define (lower-expr ctx env st e)
  (define tag (ast-tag e))
  (case tag
    [(literal) (lower-literal ctx st e)]
    [(void) (values (core-i 0) st)]
    [(var) (lower-var ctx env st e)]
    [(define-var)
     (define st* (lower-define-var ctx env st e))
     (values (core-i 0) st*)]
    [(set) (lower-set ctx env st e)]
    [(if) (lower-if-value ctx env st e)]
    [(begin) (lower-begin-value ctx env st e)]
    [(let) (lower-let-value ctx env st e)]
    [(call) (lower-call ctx env st e #f)]
    [(call-ptr) (lower-call ctx env st e #t)]
    [(lambda-ptr)
     (define type (ast-type e))
     (define target (ast-ref e 0))
     (define-values (id st*) (new-vreg st type 'temp "lptr"))
     (values (core-v id) (emit-const st* (ast-src e) (core-v id) (core-c target)))]
    [(prim) (lower-prim ctx env st e)]
    [(addr-of)
     (lower-place-address ctx env st (ast-ref e 0))]
    [(read) (lower-read ctx env st e)]
    [(make) (values (core-i 0) (add-diag st "aggregate make is not lowered yet" e))]
    [(zero) (values (core-i 0) (add-diag st "aggregate make-zero is not lowered yet" e))]
    [(array-of) (values (core-i 0) (add-diag st "array-of is not lowered yet" e))]
    [(vector-literal) (values (core-i 0) (add-diag st "vector literal is not lowered yet" e))]
    [(asm) (lower-asm ctx env st e)]
    [(return)
     (define st* (lower-return ctx env st e))
     (values (core-i 0) st*)]
    [(when)
     (define st* (lower-when ctx env st e))
     (values (core-i 0) st*)]
    [(while)
     (define st* (lower-while ctx env st e))
     (values (core-i 0) st*)]
    [else
     (values (core-i 0) (add-diag st (format "unsupported expression ~a" tag) e))]))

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
     (define gtype (project-type type))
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

(define (lower-define-var ctx env st e)
  (define key (ast-ref e 0))
  (define init (ast-ref e 1))
  (define type (ast-type e))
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
        (emit-store st1 src (project-type type) (core-s (loc-id loc)) (core-i 0) v)]
       [else (add-diag st1 "define-var bound to bad location" loc)])]))

(define (lower-read ctx env st e)
  (define place (ast-ref e 0))
  (define type (ast-type e))
  (define src (ast-src e))
  (cond
    [(aggregate? type)
     (values (core-i 0) (add-diag st "aggregate read is not lowered yet" e))]
    [else
     (define-values (addr st1) (lower-place-address ctx env st place))
     (define-values (id st2) (new-vreg st1 type 'temp "load"))
     (values (core-v id)
             (emit-load st2 src (project-type type) (core-v id) addr (core-i 0)))]))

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
        (define-values (id st*) (new-vreg st (make-ptr type) 'temp "agg-addr"))
        (values (core-v id)
                (emit-lea st* src (core-v id) (core-s (loc-id loc)) (core-i 0)))]
       [else
        (define-values (id st*) (new-vreg st type 'temp "load"))
        (values (core-v id)
                (emit-load st* src (project-type type) (core-v id) (core-s (loc-id loc)) (core-i 0)))])]
    [(loc-global? loc)
     (cond
       [(aggregate? type)
        (define-values (id st*) (new-vreg st (make-ptr type) 'temp "gaddr"))
        (values (core-v id)
                (emit-const st* src (core-v id) (core-g (loc-label loc))))]
       [else
        (define-values (id st*) (new-vreg st type 'temp "gload"))
        (values (core-v id)
                (emit-global-get st* src (core-v id) (core-g (loc-label loc))))])]
    [else (values (core-i 0) (add-diag st "bad variable location" loc))]))

;; ---------------------------------------------------------------------------
;; assignment / places

(define (lower-set ctx env st e)
  (define place (ast-ref e 0))
  (define value-e (ast-ref e 1))
  (define src (ast-src e))
  (define-values (value st1) (lower-expr ctx env st value-e))
  ;; RHS is lowered first, then the place address.
  (cond
    [(and (eq? (place-tag place) 'var)
          (let ([loc (env-lookup env (place-ref place 0))])
            (and loc (loc-vreg? loc))))
     (define loc (env-lookup env (place-ref place 0)))
     (values (core-i 0) (emit-mov st1 src (core-v (loc-id loc)) value))]
    [else
     (define-values (addr st2) (lower-place-address ctx env st1 place))
     (cond
       [(aggregate? (place-type place))
        (values (core-i 0) (add-diag st2 "aggregate assignment is not lowered yet" e))]
       [else
        (values (core-i 0)
                (emit-store st2 src (project-type (place-type place)) addr (core-i 0) value))])]))

(define (lower-place-address ctx env st p)
  (define src (place-src p))
  (define type (place-type p))
  (case (place-tag p)
    [(var)
     (define key (place-ref p 0))
     (define loc (env-lookup env key))
     (cond
       [(not loc) (values (core-i 0) (add-diag st "unbound place variable" key))]
       [(loc-slot? loc)
        (define-values (id st*) (new-vreg st (make-ptr type) 'temp "addr"))
        (values (core-v id)
                (emit-lea st* src (core-v id) (core-s (loc-id loc)) (core-i 0)))]
       [(loc-global? loc)
        (define-values (id st*) (new-vreg st (make-ptr type) 'temp "gaddr"))
        (values (core-v id)
                (emit-const st* src (core-v id) (core-g (loc-label loc))))]
       [else
        (values (core-i 0)
                (add-diag st "address of a scalar vreg; storage should use a slot" key))])]
    [(field)
     (define base (place-ref p 0))
     (define field-key (place-ref p 1))
     (define base-type (place-type base))
     (define struct-label
       (and (pair? base-type) (eq? (car base-type) 'struct) (cadr base-type)))
     (define sd (and struct-label (decl-struct (lctx-decls ctx) struct-label)))
     (define off (and sd (struct-field-offset sd field-key)))
     (cond
       [(not off)
        (values (core-i 0) (add-diag st "unknown struct field/offset" field-key))]
       [else
        (define-values (base-addr st1) (lower-place-address ctx env st base))
        (define-values (id st2) (new-vreg st1 (make-ptr type) 'temp "faddr"))
        (values (core-v id)
                (emit-lea st2 src (core-v id) base-addr (core-i off)))])]
    [(index)
     (define base (place-ref p 0))
     (define idx-e (place-ref p 1))
     (define base-type (place-type base))
     (define elem (and (pair? base-type) (memq (car base-type) '(array vector)) (cadr base-type)))
     (cond
       [(not elem)
        (values (core-i 0) (add-diag st "index base is not an array" base-type))]
       [else
        (define-values (base-addr st1) (lower-place-address ctx env st base))
        (define-values (idx st2) (lower-expr ctx env st1 idx-e))
        (define stride (array-stride elem (lctx-decls ctx)))
        (define-values (off st3) (new-vreg st2 '(bnum 64 #t) 'temp "idx"))
        (define st4 (emit-binop st3 src 'mul (core-v off) idx (core-i stride)))
        (define-values (id st5) (new-vreg st4 (make-ptr type) 'temp "iaddr"))
        (values (core-v id)
                (emit-lea st5 src (core-v id) base-addr (core-v off)))])]
    [(deref)
     (lower-expr ctx env st (place-ref p 0))]
    [else (values (core-i 0) (add-diag st "bad place" p))]))

;; ---------------------------------------------------------------------------
;; control

(define (lower-if-value ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define test-e (ast-ref e 0))
  (define then-e (ast-ref e 1))
  (define else-e (ast-ref e 2))
  (cond
    [(void-or-never? type)
     (values (core-i 0) (lower-if-stmt ctx env st e))]
    [else
     (define-values (test st1) (lower-expr ctx env st test-e))
     (define-values (dst st2) (new-vreg st1 type 'temp "if"))
     (define-values (ls st3) (fresh-blocks st2 3))
     (define then-l (list-ref ls 0))
     (define else-l (list-ref ls 1))
     (define join-l (list-ref ls 2))
     (define st4 (emit-brz st3 src test else-l then-l))
     (define st5 (lower-branch-value ctx env st4 then-e then-l join-l dst))
     (define st6 (lower-branch-value ctx env st5 else-e else-l join-l dst))
     (define st7 (start-block st6 join-l))
     (values (core-v dst) st7)]))

(define (lower-branch-value ctx env st expr label join dst)
  (define st1 (start-block st label))
  (define src (ast-src expr))
  (define-values (v st2) (lower-expr ctx env st1 expr))
  (cond
    [(lstate-current-label st2)
     (define st3 (emit-mov st2 src (core-v dst) v))
     (emit-jump st3 src join)]
    [else st2]))

(define (lower-if-stmt ctx env st e)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define then-e (ast-ref e 1))
  (define else-e (ast-ref e 2))
  (define-values (test st1) (lower-expr ctx env st test-e))
  (define-values (ls st2) (fresh-blocks st1 3))
  (define then-l (list-ref ls 0))
  (define else-l (list-ref ls 1))
  (define join-l (list-ref ls 2))
  (define st3 (emit-brz st2 src test else-l then-l))
  (define st4 (lower-branch-stmt ctx env (start-block st3 then-l) then-e join-l))
  (define st5 (lower-branch-stmt ctx env (start-block st4 else-l) else-e join-l))
  (start-block st5 join-l))

(define (lower-branch-stmt ctx env st expr join)
  (define src (ast-src expr))
  (define st1 (lower-stmt ctx env st expr))
  (cond
    [(lstate-current-label st1) (emit-jump st1 src join)]
    [else st1]))

(define (lower-when ctx env st e)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define body (ast-ref e 1))
  (define-values (test st1) (lower-expr ctx env st test-e))
  (define-values (ls st2) (fresh-blocks st1 2))
  (define body-l (list-ref ls 0))
  (define join-l (list-ref ls 1))
  (define st3 (emit-brz st2 src test join-l body-l))
  (define st4 (lower-stmts ctx env (start-block st3 body-l) body))
  (define st5 (if (lstate-current-label st4) (emit-jump st4 src join-l) st4))
  (start-block st5 join-l))

(define (lower-while ctx env st e)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define body (ast-ref e 1))
  (define-values (ls st1) (fresh-blocks st 3))
  (define head-l (list-ref ls 0))
  (define body-l (list-ref ls 1))
  (define exit-l (list-ref ls 2))
  (define st2 (emit-jump st1 src head-l))
  (define st3 (start-block st2 head-l))
  (define-values (test st4) (lower-expr ctx env st3 test-e))
  (define st5 (emit-brz st4 src test exit-l body-l))
  (define st6 (lower-stmts ctx env (start-block st5 body-l) body))
  (define st7 (if (lstate-current-label st6) (emit-jump st6 src head-l) st6))
  (start-block st7 exit-l))

(define (plan-loc-for-key plan key)
  (define pv (plan-vreg-by-key plan key))
  (cond
    [pv (loc-vreg (plan-vreg-id pv))]
    [else
     (define ps (plan-slot-by-key plan key))
     (and ps (loc-slot (plan-slot-id ps)))]))

(define (prebind-block env plan exprs)
  (for/fold ([env env]) ([e (in-list exprs)]
                         #:when (eq? (ast-tag e) 'define-var))
    (define key (ast-ref e 0))
    (define loc (plan-loc-for-key plan key))
    (if loc (env-extend env key loc) env)))

(define (lower-block-stmts ctx env st exprs)
  (define env* (prebind-block env (lctx-plan ctx) exprs))
  (values env*
          (for/fold ([st st]) ([e (in-list exprs)])
            (lower-stmt ctx env* st e))))

(define (lower-begin-value ctx env st e)
  (define exprs (ast-ref e 0))
  (cond
    [(null? exprs) (values (core-i 0) st)]
    [else
     (define env* (prebind-block env (lctx-plan ctx) exprs))
     (define-values (_env st1)
       (lower-block-stmts ctx env* st (drop-right exprs 1)))
     (lower-expr ctx env* st1 (last exprs))]))

(define (lower-stmts ctx env st exprs)
  (define-values (_env st*) (lower-block-stmts ctx env st exprs))
  st*)

(define (lower-let-bindings ctx env st bindings)
  (define plan (lctx-plan ctx))
  (let loop ([bs bindings] [env env] [st st])
    (cond
      [(null? bs) (values env st)]
      [else
       (define b (car bs))
       (define key (binding-key b))
       (define type (binding-type b))
       (define init (binding-init b))
       (define-values (v st1) (lower-expr ctx env st init))
       (define pv (plan-vreg-by-key plan key))
       (define ps (plan-slot-by-key plan key))
       (cond
         [pv
          (define id (plan-vreg-id pv))
          (define st2 (emit-mov st1 (binding-src b) (core-v id) v))
          (loop (cdr bs) (env-extend env key (loc-vreg id)) st2)]
         [ps
          (define id (plan-slot-id ps))
          (define st2 (emit-store st1 (binding-src b) (project-type type) (core-s id) (core-i 0) v))
          (loop (cdr bs) (env-extend env key (loc-slot id)) st2)]
         [else
          (loop (cdr bs) env (add-diag st1 "let binding has no storage" key))])])))

(define (lower-let-value ctx env st e)
  (define bindings (ast-ref e 0))
  (define body (ast-ref e 1))
  (define-values (env* st1) (lower-let-bindings ctx env st bindings))
  (lower-expr ctx env* st1 body))

(define (lower-let-stmt ctx env st e)
  (define bindings (ast-ref e 0))
  (define body (ast-ref e 1))
  (define-values (env* st1) (lower-let-bindings ctx env st bindings))
  (lower-stmt ctx env* st1 body))

;; ---------------------------------------------------------------------------
;; statement lowering

(define (lower-stmt ctx env st e)
  (case (ast-tag e)
    [(return) (lower-return ctx env st e)]
    [(if) (lower-if-stmt ctx env st e)]
    [(when) (lower-when ctx env st e)]
    [(while) (lower-while ctx env st e)]
    [(begin) (lower-stmts ctx env st (ast-ref e 0))]
    [(define-var) (lower-define-var ctx env st e)]
    [(let) (lower-let-stmt ctx env st e)]
    [else
     (define-values (_v st*) (lower-expr ctx env st e))
     st*]))

(define (tail-call-expr? e)
  (and (pair? e) (memq (ast-tag e) '(call call-ptr))))

(define (lower-return ctx env st e)
  (define src (ast-src e))
  (define value-e (ast-ref e 0))
  (cond
    [(not value-e) (emit-ret st src #f)]
    [(and (tail-call-expr? value-e)
          (not (aggregate? (ast-type value-e))))
     (define-values (handled? st*) (lower-tail-call ctx env st value-e))
     (if handled?
         st*
         (let-values ([(v st1) (lower-expr ctx env st value-e)])
           (emit-ret st1 src v)))]
    [else
     (define-values (v st1) (lower-expr ctx env st value-e))
     (cond
       [(aggregate? (ast-type e))
        (emit-ret (add-diag st1 "aggregate return is not lowered yet" e) src #f)]
       [else (emit-ret st1 src v)])]))

;; ---------------------------------------------------------------------------
;; tail lowering

(define (lower-tail ctx env st e ret-type)
  (case (ast-tag e)
    [(return) (lower-return ctx env st e)]
    [(begin)
     (define exprs (ast-ref e 0))
     (cond
       [(null? exprs)
        (emit-ret (add-diag st "empty function body" e) (ast-src e) #f)]
       [else
        (define env* (prebind-block env (lctx-plan ctx) exprs))
        (define-values (_env st1)
          (lower-block-stmts ctx env* st (drop-right exprs 1)))
        (lower-tail ctx env* st1 (last exprs) ret-type)])]
    [(if) (lower-if-tail ctx env st e ret-type)]
    [(let)
     (define-values (env* st1)
       (lower-let-bindings ctx env st (ast-ref e 0)))
     (lower-tail ctx env* st1 (ast-ref e 1) ret-type)]
    [(when while)
     (define st1 (lower-stmt ctx env st e))
     (emit-ret st1 (ast-src e) #f)]
    [else
     (cond
       [(and (tail-call-expr? e)
             (not (aggregate? (ast-type e)))
             (not (aggregate? ret-type)))
        (define-values (handled? st1) (lower-tail-call ctx env st e))
        (if handled?
            st1
            (let-values ([(v st2) (lower-expr ctx env st e)])
              (emit-ret st2 (ast-src e) v)))]
       [else
        (define-values (v st1) (lower-expr ctx env st e))
        (cond
          [(void-or-never? ret-type) (emit-ret st1 (ast-src e) #f)]
          [(aggregate? ret-type)
           (emit-ret (add-diag st1 "aggregate return is not lowered yet" e)
                     (ast-src e) #f)]
          [else (emit-ret st1 (ast-src e) v)])])]))

(define (lower-if-tail ctx env st e ret-type)
  (define src (ast-src e))
  (define-values (test st1) (lower-expr ctx env st (ast-ref e 0)))
  (define-values (ls st2) (fresh-blocks st1 2))
  (define then-l (list-ref ls 0))
  (define else-l (list-ref ls 1))
  (define st3 (emit-brz st2 src test else-l then-l))
  (define st4 (lower-tail ctx env (start-block st3 then-l) (ast-ref e 1) ret-type))
  (lower-tail ctx env (start-block st4 else-l) (ast-ref e 2) ret-type))

;; ---------------------------------------------------------------------------
;; calls

(define (lower-rands ctx env st rands)
  (lower-exprs ctx env st rands))

(define (lower-tail-call ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define ptr? (eq? (ast-tag e) 'call-ptr))
  (define callee (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define-values (ops st1) (lower-rands ctx env st rands))
  (define target
    (cond
      [ptr? callee]
      [else
       (define d (decl-fun (lctx-decls ctx) callee))
       (and d (fun-decl-label d))]))
  (cond
    [(not target)
     (values #t (emit-ret (add-diag st1 "call to unknown function" callee)
                          src #f))]
    [(aggregate? type)
     (values #f st1)]
    [else
     (define instr
       (apply core-instr
              (append (list 'tailcall src (core-c target)) ops)))
     (values #t (emit-term st1 instr))]))

(define (lower-call ctx env st e ptr?)
  (define src (ast-src e))
  (define type (ast-type e))
  (define callee (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define-values (ops st1) (lower-rands ctx env st rands))
  (define target
    (cond
      [ptr? callee]
      [else
       (define d (decl-fun (lctx-decls ctx) callee))
       (and d (fun-decl-label d))]))
  (cond
    [(not target)
     (values (core-i 0) (add-diag st1 "call to unknown function" callee))]
    [(aggregate? type)
     (values (core-i 0)
             (add-diag st1 "aggregate call/return is not lowered yet" e))]
    [else
     (define dst?
       (not (void-or-never? type)))
     (define-values (dst st2)
       (if dst?
           (new-vreg st1 type 'temp "ret")
           (values #f st1)))
     (define-values (ret-label st3) (fresh-ret st2))
     (define dst-op (if dst? (core-v dst) #f))
     (values (or dst-op (core-i 0))
             (emit-call st3 src dst-op (core-c target) ops ret-label))]))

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
       (define t (car rands))
       (list (core-i (rt:type-size t decl-structs)) st)]
      [(alignof)
       (unless (arity 1) (error 'rt-lower "bad alignof arity"))
       (define t (car rands))
       (list (core-i (rt:type-align t decl-structs)) st)]
      [(offsetof)
       (unless (arity 2) (error 'rt-lower "bad offsetof arity"))
       (define t (car rands))
       (define fk (cadr rands))
       (define off (rt:type-field-offset t fk decl-structs))
       (if off
           (list (core-i off) st)
           (list (core-i 0) (add-diag st "unknown offsetof field" fk)))]
      [(load)
       (unless (arity 3) (error 'rt-lower "bad load arity"))
       (match-define (list target p-e off-e) rands)
       (define-values (base st1) (lower-expr ctx env st p-e))
       (define-values (off st2) (lower-expr ctx env st1 off-e))
       (define-values (addr st3)
         (cond
           [(core-operand-imm? off) (list base st2)]
           [else
            (define-values (a st*) (new-vreg st2 (rt:make-ptr (rt:make-bnum 8 #f)) 'temp "laddr"))
            (list (core-v a)
                    (emit-binop st* src 'add (core-v a) base off))]))
       (define-values (dst st4) (new-vreg st3 target 'temp "load"))
       (define off0 (if (core-operand-imm? off) off (core-i 0)))
       (list (core-v dst)
               (emit-load st4 src (project-type target) (core-v dst) addr off0))]
      [(store)
       (unless (arity 4) (error 'rt-lower "bad store arity"))
       (match-define (list target p-e off-e v-e) rands)
       (define-values (base st1) (lower-expr ctx env st p-e))
       (define-values (off st2) (lower-expr ctx env st1 off-e))
       (define-values (val st3) (lower-expr ctx env st2 v-e))
       (define-values (addr st4)
         (cond
           [(core-operand-imm? off) (list base st3)]
           [else
            (define-values (a st*) (new-vreg st3 (rt:make-ptr (rt:make-bnum 8 #f)) 'temp "saddr"))
            (list (core-v a)
                    (emit-binop st* src 'add (core-v a) base off))]))
       (define off0 (if (core-operand-imm? off) off (core-i 0)))
       (list (core-i 0)
               (emit-store st4 src (project-type target) addr off0 val))]
      [(truncate zext sext bitcast)
       (unless (arity 2) (error 'rt-lower "bad conversion arity"))
       (match-define (list target x-e) rands)
       (define target-type target)
       (define-values (v st1) (lower-expr ctx env st x-e))
       (define-values (dst st2) (new-vreg st1 target-type 'temp (symbol->string name)))
       (define st3 (emit-mov st2 src (core-v dst) v))
       (define st4
         (if (rt:type-bnum? target-type)
             (emit-norm st3 src (core-v dst) (core-v dst)
                        (project-type target-type))
             st3))
       (list (core-v dst) st4)]
      [(object-as-layout layout-as-object)
       (unless (arity 2) (error 'rt-lower "bad object/layout conversion arity"))
       (match-define (list x-e target) rands)
       (define-values (v st1) (lower-expr ctx env st x-e))
       (define-values (dst st2) (new-vreg st1 type 'temp "cast"))
       (list (core-v dst) (emit-mov st2 src (core-v dst) v))]
      [else #f]))
  (define typed-result (lower-typed-prim))
  (if typed-result
      (values (car typed-result) (cadr typed-result))
      (let ()
        (define-values (ops st1) (lower-rands* rands))
        (define (binop op)
          (if (arity 2)
              (let-values ([(dst st2) (new-vreg st1 type 'temp (symbol->string name))])
                (define st3 (emit-binop st2 src op (core-v dst) (car ops) (cadr ops)))
                (define st4 (if (and (rt:type-bnum? type) (not (void-or-never? type))
                                     (< (cadr type) 64))
                                (emit-norm st3 src (core-v dst) (core-v dst)
                                           (project-type type))
                                st3))
                (values (core-v dst) st4))
              (values (core-i 0) (add-diag st1 "bad primitive arity" e))))
        (define (unop op rhs)
          (if (arity 1)
              (let-values ([(dst st2) (new-vreg st1 type 'temp (symbol->string name))])
                (values (core-v dst)
                        (emit-binop st2 src op (core-v dst) (car ops) rhs)))
              (values (core-i 0) (add-diag st1 "bad primitive arity" e))))
        (define (cmp cc)
          (if (arity 2)
              (let-values ([(dst st2) (new-vreg st1 'bool 'temp "cmp")])
                (values (core-v dst)
                        (emit-cmp st2 src cc (core-v dst) (car ops) (cadr ops))))
              (values (core-i 0) (add-diag st1 "bad comparison arity" e))))
        (case name
          [(+) (binop 'add)]
          [(-) (binop 'sub)]
          [(*) (binop 'mul)]
          [(/) (binop (if (and (rt:type-bnum? type) (not (caddr type))) 'divu 'div))]
          [(rem) (binop (if (and (rt:type-bnum? type) (not (caddr type))) 'remu 'rem))]
          [(band) (binop 'and)]
          [(bor) (binop 'or)]
          [(bxor) (binop 'xor)]
          [(shl) (binop 'shl)]
          [(shr) (binop 'shr)]
          [(sar) (binop 'sar)]
          [(neg) (unop 'sub (core-i 0))]
          [(bnot) (unop 'xor (core-i -1))]
          [(=) (cmp 'eq)] [(!=) (cmp 'ne)]
          [(<) (cmp 'lt)] [(<=) (cmp 'le)]
          [(>) (cmp 'gt)] [(>=) (cmp 'ge)]
          [(land) (binop 'and)]
          [(lor) (binop 'or)]
          [(lnot)
           (if (arity 1)
               (let-values ([(dst st2) (new-vreg st1 'bool 'temp "lnot")])
                 (values (core-v dst)
                         (emit-binop st2 src 'xor (core-v dst) (car ops) (core-i 1))))
               (values (core-i 0) (add-diag st1 "bad lnot arity" e)))]
          [(ptr-add) (binop 'add)]
          [(ptr-sub) (binop 'sub)]
          [(ptr-diff) (binop 'sub)]
          [(ptr-null)
           (let-values ([(dst st2) (new-vreg st1 type 'temp "null")])
             (values (core-v dst) (emit-const st2 src (core-v dst) (core-i 0))))]
          [(ptr-null?)
           (if (arity 1)
               (let-values ([(dst st2) (new-vreg st1 'bool 'temp "null?")])
                 (values (core-v dst)
                         (emit-cmp st2 src 'eq (core-v dst) (car ops) (core-i 0))))
               (values (core-i 0) (add-diag st1 "bad ptr-null? arity" e)))]
          [else
           (values (core-i 0)
                   (add-diag st1 (format "primitive ~a is not lowered yet" name) e))]))))

;; ---------------------------------------------------------------------------
;; inline asm

;; Inline asm is an analysis boundary, not an allocation boundary.  in/out/inout
;; reuse the existing scalar vreg; only temp creates a new asm-local vreg.
(define (lower-asm ctx env st e)
  (define src (ast-src e))
  (define bind-spec (ast-asm-bind e))
  (define fixed-spec (ast-asm-fixed e))
  (define effects (ast-asm-effects e))
  (define instrs (ast-asm-instrs e))
  (define-values (st1 bind-id bind-core mode-map first-out diags)
    (for/fold ([st st] [bid '()] [bcore '()] [mm '()] [first #f] [ds '()])
              ([b (in-list bind-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm bind entry" b))
      (cond
        [(not (and (list? b)
                   (= 4 (length b))
                   (symbol? (car b))
                   (symbol? (cadr b))))
         (values st bid bcore mm first (cons bad ds))]
        [else
         (define name (car b))
         (define mode (cadr b))
         (define key (caddr b))
         (define vtype (cadddr b))
         (case mode
           [(in out inout)
            (define loc (env-lookup env key))
            (cond
              [(and loc (loc-vreg? loc))
               (define id (loc-id loc))
               (values st
                       (cons (cons name id) bid)
                       (cons (list name id mode) bcore)
                       (cons (cons name mode) mm)
                       (if (and (memq mode '(out inout)) (not first))
                           id first)
                       ds)]
              [else
               (values st bid bcore mm first
                       (cons (make-diagnostic
                              'rt-lower
                              "asm in/out binding must be a scalar vreg"
                              b)
                             ds))])]
           [(temp)
            (define-values (id st*) (new-vreg st vtype 'asm name))
            (values st*
                    (cons (cons name id) bid)
                    (cons (list name id mode) bcore)
                    (cons (cons name mode) mm)
                    first ds)]
           [else
            (values st bid bcore mm first
                    (cons (make-diagnostic
                           'rt-lower "unknown asm binding mode" b)
                          ds))])])))

  (define-values (fixed-core fixed-names diags2)
    (for/fold ([fc '()] [fn '()] [ds diags])
              ([f (in-list fixed-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm fixed-reg entry" f))
      (cond
        [(not (and (list? f)
                   (= 2 (length f))
                   (symbol? (car f))
                   (symbol? (cadr f))))
         (values fc fn (cons bad ds))]
        [else
         (define name (car f))
         (define preg (cadr f))
         (define p (assoc name bind-id))
         (cond
           [(not p)
            (values fc fn
                    (cons (make-diagnostic
                           'rt-lower "asm fixed-reg names an unbound asm-name" f)
                          ds))]
           [else
            (values (cons (list (cdr p) preg) fc)
                    (cons (list name preg) fn)
                    ds)])])))

  (define-values (reads writes asm-diags)
    (asm-check bind-id fixed-names mode-map effects instrs))
  (define st2 (add-diagnostics st1 (append diags diags2 asm-diags)))
  (define core-asm
    (list 'asm src
          (list 'bind (reverse bind-core))
          (list 'fixed (reverse fixed-core))
          (list 'effects effects)
          (list 'reads reads)
          (list 'writes writes)
          (list 'instrs instrs)))
  (define st3 (emit-instr st2 core-asm))
  (values (if first-out (core-v first-out) (core-i 0)) st3))

;; ---------------------------------------------------------------------------
;; entry

(define (lower-fun* tf plan decls)
  (define ctx (lctx plan decls (typed-fun-label tf)))
  (define st0 (check-plan-vregs plan (initial-state plan)))
  (define env0 (global-env decls))
  (define-values (env1 st1) (lower-params ctx tf st0 env0))
  (define ret (typed-fun-ret tf))
  (define st2 (lower-tail ctx env1 st1 (typed-fun-body tf) ret))
  (define st3 (finish-state st2))
  (define blocks
    (prune-blocks (reverse (lstate-done-rev st3)) (list 'block 0)))
  (define fun
    (make-core-fun (typed-fun-label tf)
                   (typed-fun-name tf)
                   (core-params tf plan)
                   (project-type ret)
                   (reverse (lstate-vregs-rev st3))
                   (reverse (lstate-slots-rev st3))
                   (list 'block 0)
                   blocks
                   (typed-fun-src tf)))
  (values fun
          (reverse (lstate-consts-rev st3))
          (reverse (lstate-diags-rev st3))))

(define (lower-fun tf plan decls)
  (define-values (fun _consts diags) (lower-fun* tf plan decls))
  (values fun diags))

(define (translate-global-init init)
  (cond
    [(not init) #f]
    [(and (pair? init) (memq (car init) '(i g c))) init]
    [(and (ast? init) (eq? (ast-tag init) 'literal))
     (define d (ast-ref init 0))
     (cond
       [(boolean? d) (core-i (if d 1 0))]
       [(integer? d) (core-i d)]
       [(and (pair? d) (eq? (car d) 'char)) (core-i (cadr d))]
       [(and (pair? d) (or (eq? (car d) 'string) (eq? (car d) 'bytes)))
        (list 'bytes (cdr d))]
       [(and (pair? d) (eq? (car d) 'layout-ref)) (core-i 0)]
       [else #f])]
    [(and (pair? init) (eq? (car init) 'bytes)) init]
    [else #f]))

(define (core-globals-from decls)
  (for/list ([g (in-list decls)])
    (define init (translate-global-init (global-decl-init g)))
    (make-core-global (global-decl-label g)
                      (project-type (global-decl-type g))
                      init)))

(define (append-global-diags decls diags)
  (append
   diags
   (for/list ([g (in-list decls)]
              #:when (and (global-decl-init g)
                          (not (translate-global-init (global-decl-init g)))
                          (not (ast? (global-decl-init g)))))
     (make-diagnostic 'rt-lower "global initializer is not a constant"
                      (global-decl-init g)))))

;; Convenience for a single-module slice.
(define (lower-module path tf plan decls)
  (define-values (fun consts diags) (lower-fun* tf plan decls))
  (define globals
    (append consts (core-globals-from (rt-declarations-globals decls))))
  (values (make-core-module path globals (list fun))
          (append-global-diags (rt-declarations-globals decls) diags)))

;; Full typed-module lowering used by the rebuilt rt frontend.
(define (lower-typed-module typed-module decls plan-module)
  (define entries (storage-plan-module-entries plan-module))
  (define plan-by-label (make-hash))
  (for ([e (in-list entries)])
    (hash-set! plan-by-label (car e) (cadr e)))
  (define-values (funs consts diags)
    (for/fold ([fs '()] [cs '()] [ds '()])
              ([tf (in-list (rt-module-funs typed-module))])
      (define p (hash-ref plan-by-label (typed-fun-label tf) #f))
      (cond
        [(not p)
         (values fs cs
                 (append ds (list (make-diagnostic
                                   'rt-lower
                                   "missing storage-plan for function"
                                   (typed-fun-label tf)))))]
        [else
         (define-values (cf cg cd) (lower-fun* tf p decls))
         (values (append fs (list cf))
                 (append cs cg)
                 (append ds cd))])))
  (define gls (rt-module-globals typed-module))
  (define globals (append consts (core-globals-from gls)))
  (values (make-core-module (rt-module-path typed-module) globals funs)
          (append-global-diags gls diags)))
