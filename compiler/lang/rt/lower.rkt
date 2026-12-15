#lang racket/base

;; rt typed AST + storage-plan -> core IR.
;;
;; Main lowering path: scalar values, let/begin/if/when/while/return, direct
;; calls and tailcalls, lambda-ptr/call-ptr, primitives, scalar globals, places
;; and inline asm.  Aggregate construction/copying and vector literals are still
;; diagnosed as unsupported.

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
         "datum.rkt"
         "storage.rkt")

;; ---------------------------------------------------------------------------
;; internal state

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(struct lctx (plan decls fun-label) #:transparent)

(struct lstate
  (next-vreg next-slot next-block next-ret
   vregs-rev slots-rev done-rev
   current-label current-instrs-rev diags-rev
   consts-rev next-const decls)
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

(define (project-type t decls)
  (rt:type->lower-type t (rt-declarations-structs decls)))

(define (plan-core-vreg v decls)
  (make-core-vreg (plan-vreg-id v) (project-type (plan-vreg-type v) decls)
                  (plan-vreg-kind v) (plan-vreg-name v)
                  (plan-vreg-key v)))

(define (plan-core-slot s decls)
  (make-core-slot (plan-slot-id s) (project-type (plan-slot-type s) decls)
                  (plan-slot-kind s) (plan-slot-name s)))

(define (check-plan-vregs plan st)
  (for/fold ([st st]) ([pv (in-list (storage-plan-vregs plan))])
    (if (rt:type-register-allocatable? (plan-vreg-type pv))
        st
        (add-diag st "storage-plan vreg type is not register-allocatable" pv))))

(define (initial-state plan decls)
  (define pvs (storage-plan-vregs plan))
  (define pss (storage-plan-slots plan))
  (lstate (add1 (max-id pvs plan-vreg-id))
          (add1 (max-id pss plan-slot-id))
          1 0
          (reverse (map (lambda (v) (plan-core-vreg v decls)) pvs))
          (reverse (map (lambda (s) (plan-core-slot s decls)) pss))
          '()
          (list 'block 0)
          '()
          '()
          '()
          0
          decls))

(define (new-vreg st type kind name)
  (define id (lstate-next-vreg st))
  (define v (make-core-vreg id (project-type type (lstate-decls st)) kind name #f))
  (values id
          (struct-copy lstate st
                       [next-vreg (add1 id)]
                       [vregs-rev (cons v (lstate-vregs-rev st))])))

(define (new-slot st type kind name)
  (define id (lstate-next-slot st))
  (define slot (make-core-slot id (project-type type (lstate-decls st)) kind name))
  (values id
          (struct-copy lstate st
                       [next-slot (add1 id)]
                       [slots-rev (cons slot (lstate-slots-rev st))])))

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

;; Dead branches are not lowered, but the storage plan may still have reserved
;; vregs for locals declared inside them.  Drop vregs that no remaining block
;; references and renumber the rest densely (0..n-1) across operands and asm
;; bind/fixed/reads/writes fields.

(define (asm-vreg-ids instr)
  (append
   (for/list ([b (in-list (core-asm-bind instr))]) (cadr b))
   (for/list ([f (in-list (core-asm-fixed instr))]) (car f))
   (core-asm-reads instr)
   (core-asm-writes instr)))

(define (instr-vreg-ids instr)
  (if (eq? (core-instr-op instr) 'asm)
      (asm-vreg-ids instr)
      (filter exact-nonnegative-integer?
              (for/list ([a (in-list (core-instr-args instr))])
                (and (core-operand-vreg? a)
                     (core-operand-vreg-id a))))))

(define (block-vreg-ids b)
  (append*
   (for/list ([i (in-list (core-block-instrs+term b))])
     (instr-vreg-ids i))))

(define (prune-vregs fun)
  (define seen (make-hash))
  (for ([b (in-list (core-fun-blocks fun))])
    (for ([id (in-list (block-vreg-ids b))])
      (hash-set! seen id #t)))
  (define ids (sort (hash-keys seen) <))
  (define mp (make-hash))
  (for ([id (in-list ids)] [i (in-naturals)])
    (hash-set! mp id i))
  (define (remap id) (hash-ref mp id))
  (define (rename-operand a)
    (if (core-operand-vreg? a)
        (core-v (remap (core-operand-vreg-id a)))
        a))
  (define (rename-asm instr)
    (define fields
      (for/list ([f (in-list (cddr instr))])
        (case (car f)
          [(bind)
           (list 'bind
                 (for/list ([b (in-list (cadr f))])
                   (list (car b) (remap (cadr b)) (caddr b))))]
          [(fixed)
           (list 'fixed
                 (for/list ([x (in-list (cadr f))])
                   (list (remap (car x)) (cadr x))))]
          [(reads writes)
           (list (car f) (map remap (cadr f)))]
          [else f])))
    (apply core-instr 'asm (core-instr-src instr) fields))
  (define (rename-instr instr)
    (if (eq? (core-instr-op instr) 'asm)
        (rename-asm instr)
        (apply core-instr (core-instr-op instr) (core-instr-src instr)
               (map rename-operand (core-instr-args instr)))))
  (define blocks
    (for/list ([b (in-list (core-fun-blocks fun))])
      (make-core-block (core-block-label b)
                       (for/list ([i (in-list (core-block-instrs b))])
                         (rename-instr i))
                       (rename-instr (core-block-term b))
                       (core-block-src b))))
  (define vregs
    (for/list ([id (in-list ids)] [new-id (in-naturals)])
      (define v (findf (lambda (v) (= (core-vreg-id v) id))
                       (core-fun-vregs fun)))
      (unless v
        (error 'rt-lower "referenced vreg has no metadata" id))
      (make-core-vreg new-id (core-vreg-type v) (core-vreg-kind v)
                      (core-vreg-name v) (core-vreg-key v))))
  (core-fun-with-blocks (core-fun-with-vregs fun vregs) blocks))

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
             (define st* (emit-instr st (core-instr 'load src (project-type type (lctx-decls ctx))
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
      (make-core-param (plan-param-slot p))))
  (define sret
    (for/list ([id (in-list (storage-plan-sret plan))])
      (define s (plan-slot-by-id plan id))
      (unless s
        (error 'rt-lower "storage-plan sret slot is missing" id))
      (make-core-param id)))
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

;; Core address roles only accept a vreg or a frame slot.  A constant raw
;; address (for example `(deref #x10000000 T)`) arrives as an immediate, so
;; materialize it into a scratch vreg before using it as an address.
(define (ensure-addr-vreg st src op)
  (if (core-operand-imm? op)
      (let-values ([(id st*) (new-vreg st (rt:make-bnum 64 #f) 'temp "addr")])
        (values (core-v id) (emit-mov st* src (core-v id) op)))
      (values op st)))

(define (emit-copy st src dst-addr src-addr size)
  (emit-instr st (i 'copy-bytes src dst-addr src-addr (core-i size))))

(define (emit-zero st src dst-addr size)
  (emit-instr st (i 'zero-bytes src dst-addr (core-i size))))

(define (emit-const st src dst val)
  (emit-instr st (i 'const src dst val)))

(define (emit-global-get st src dst global)
  (emit-instr st (i 'global-get src dst global)))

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

(define (array-stride elem decls)
  (rt:type-size elem (rt-declarations-structs decls)))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (type-size-in ctx type)
  (rt:type-size type (rt-declarations-structs (lctx-decls ctx))))

(define (type-align-in ctx type)
  (rt:type-align type (rt-declarations-structs (lctx-decls ctx))))

(define (struct-field-type ctx struct-type fk)
  (define sd (decl-struct (lctx-decls ctx) (cadr struct-type)))
  (define fld (and sd (findf (lambda (x) (equal? (car x) fk))
                             (struct-decl-fields sd))))
  (and fld (caddr fld)))

(define (slot-address-vreg st src slot-id value-type name)
  (define-values (id st*) (new-vreg st (rt:make-ptr value-type) 'temp name))
  (values (core-v id)
          (emit-lea st* src (core-v id) (core-s slot-id) (core-i 0))))

(define (slot-field-address-vreg st src slot-id field-type off name)
  (define-values (id st*) (new-vreg st (rt:make-ptr field-type) 'temp name))
  (values (core-v id)
          (emit-lea st* src (core-v id) (core-s slot-id) (core-i off))))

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
    [(make) (lower-make ctx env st e)]
    [(zero) (lower-zero ctx env st e)]
    [(array-of) (lower-array-like ctx env st e #f)]
    [(vector-literal) (lower-array-like ctx env st e #t)]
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
        (if (aggregate? type)
            (emit-copy st1 src (core-s (loc-id loc)) v (type-size-in ctx type))
            (emit-store st1 src (project-type type (lctx-decls ctx))
                        (core-s (loc-id loc)) (core-i 0) v))]
       [else (add-diag st1 "define-var bound to bad location" loc)])]))

(define (lower-read ctx env st e)
  (define place (ast-ref e 0))
  (define type (ast-type e))
  (define src (ast-src e))
  (cond
    [(aggregate? type)
     (define-values (addr st1) (lower-place-address ctx env st place))
     (define-values (sid st2) (new-slot st1 type 'aggregate "read"))
     (define st3 (emit-copy st2 src (core-s sid) addr (type-size-in ctx type)))
     (define-values (ptr st4) (slot-address-vreg st3 src sid type "agg"))
     (values ptr st4)]
    [else
     (define-values (addr st1) (lower-place-address ctx env st place))
     (define-values (id st2) (new-vreg st1 type 'temp "load"))
     (values (core-v id)
             (emit-load st2 src (project-type type (lctx-decls ctx)) (core-v id) addr (core-i 0)))]))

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
        (values (core-i 0)
                (emit-copy st2 src addr value
                           (type-size-in ctx (place-type place))))]
       [else
        (values (core-i 0)
                (emit-store st2 src (project-type (place-type place) (lctx-decls ctx)) addr (core-i 0) value))])]))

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
        (define-values (id st*) (new-vreg st (rt:make-ptr type) 'temp "addr"))
        (values (core-v id)
                (emit-lea st* src (core-v id) (core-s (loc-id loc)) (core-i 0)))]
       [(loc-global? loc)
        (define-values (id st*) (new-vreg st (rt:make-ptr type) 'temp "gaddr"))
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
        (define-values (id st2) (new-vreg st1 (rt:make-ptr type) 'temp "faddr"))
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
        (define-values (off st3) (new-vreg st2 '(bnum 64 #f) 'temp "idx"))
        (define st4 (emit-binop st3 src 'mul (core-v off) idx (core-i stride)))
        (define-values (id st5) (new-vreg st4 (rt:make-ptr type) 'temp "iaddr"))
        (values (core-v id)
                (emit-lea st5 src (core-v id) base-addr (core-v off)))])]
    [(deref)
     (define-values (addr st1) (lower-expr ctx env st (place-ref p 0)))
     (ensure-addr-vreg st1 src addr)]
    [else (values (core-i 0) (add-diag st "bad place" p))]))

;; ---------------------------------------------------------------------------
;; control

;; ---------------------------------------------------------------------------
;; constant control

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

(define (lower-if-value ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define test-e (ast-ref e 0))
  (define then-e (ast-ref e 1))
  (define else-e (ast-ref e 2))
  (define cb (constant-bool test-e))
  (cond
    [(void-or-never? type)
     (values (core-i 0) (lower-if-stmt ctx env st e))]
    [(aggregate? type)
     (define-values (test st1) (lower-expr ctx env st test-e))
     (define-values (sid st2) (new-slot st1 type 'aggregate "if"))
     (define-values (ls st3) (fresh-blocks st2 3))
     (define then-l (list-ref ls 0))
     (define else-l (list-ref ls 1))
     (define join-l (list-ref ls 2))
     (define st4 (constant-branch-term st3 src test cb then-l else-l))
     (define (branch expr label st0)
       (define st* (start-block st0 label))
       (define expr-src (ast-src expr))
       (define-values (v st** ) (lower-expr ctx env st* expr))
       (cond
         [(lstate-current-label st**)
          (define st*** (emit-copy st** expr-src (core-s sid) v
                                   (type-size-in ctx type)))
          (emit-jump st*** expr-src join-l)]
         [else st**]))
     (define st5 (branch then-e then-l st4))
     (define st6 (branch else-e else-l st5))
     (define st7 (start-block st6 join-l))
     (define-values (ptr st8) (slot-address-vreg st7 src sid type "if"))
     (values ptr st8)]
    [else
     (define-values (test st1) (lower-expr ctx env st test-e))
     (define-values (dst st2) (new-vreg st1 type 'temp "if"))
     (define-values (ls st3) (fresh-blocks st2 3))
     (define then-l (list-ref ls 0))
     (define else-l (list-ref ls 1))
     (define join-l (list-ref ls 2))
     (define st4 (constant-branch-term st3 src test cb then-l else-l))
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
  (define cb (constant-bool test-e))
  (define-values (test st1) (lower-expr ctx env st test-e))
  (define-values (ls st2) (fresh-blocks st1 3))
  (define then-l (list-ref ls 0))
  (define else-l (list-ref ls 1))
  (define join-l (list-ref ls 2))
  (define st3 (constant-branch-term st2 src test cb then-l else-l))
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
          (define st2
            (if (aggregate? type)
                (emit-copy st1 (binding-src b) (core-s id) v (type-size-in ctx type))
                (emit-store st1 (binding-src b) (project-type type (lctx-decls ctx))
                            (core-s id) (core-i 0) v)))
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
        (emit-aggregate-return ctx src st1 v (ast-type e))]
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
             (eq? (aggregate? (ast-type e)) (aggregate? ret-type)))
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
           (emit-aggregate-return ctx (ast-src e) st1 v ret-type)]
          [else (emit-ret st1 (ast-src e) v)])])]))

(define (lower-if-tail ctx env st e ret-type)
  (define src (ast-src e))
  (define test-e (ast-ref e 0))
  (define cb (constant-bool test-e))
  (define-values (test st1) (lower-expr ctx env st test-e))
  (define-values (ls st2) (fresh-blocks st1 2))
  (define then-l (list-ref ls 0))
  (define else-l (list-ref ls 1))
  (define st3 (constant-branch-term st2 src test cb then-l else-l))
  (define st4 (lower-tail ctx env (start-block st3 then-l) (ast-ref e 1) ret-type))
  (lower-tail ctx env (start-block st4 else-l) (ast-ref e 2) ret-type))

;; ---------------------------------------------------------------------------
;; calls

(define (lower-call-parts ctx env st e ptr?)
  (define callee (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define-values (ops st1) (lower-exprs ctx env st rands))
  (define target
    (cond
      [ptr? callee]
      [else
       (define d (decl-fun (lctx-decls ctx) callee))
       (and d (fun-decl-label d))]))
  (values target callee ops st1))

(define (lower-tail-call ctx env st e)
  (define src (ast-src e))
  (define type (ast-type e))
  (define ptr? (eq? (ast-tag e) 'call-ptr))
  (define-values (target callee ops st1)
    (lower-call-parts ctx env st e ptr?))
  (cond
    [(not target)
     (values #t (emit-ret (add-diag st1 "call to unknown function" callee)
                          src #f))]
    [(aggregate? type)
     (define sret-ids (storage-plan-sret (lctx-plan ctx)))
     (cond
       [(null? sret-ids)
        (values #f (add-diag st1 "missing sret slot for aggregate tailcall" e))]
       [else
        (define sid (car sret-ids))
        (define ptr-type (rt:make-ptr type))
        (define-values (sret-v st2) (new-vreg st1 ptr-type 'temp "sret"))
        (define st3
          (emit-load st2 src (project-type ptr-type (lctx-decls ctx))
                     (core-v sret-v) (core-s sid) (core-i 0)))
        (define instr
          (apply core-instr
                 (append (list 'tailcall src (core-c target))
                         ops
                         (list (core-v sret-v)))))
        (values #t (emit-term st3 instr))])]
    [else
     (define instr
       (apply core-instr
              (append (list 'tailcall src (core-c target)) ops)))
     (values #t (emit-term st1 instr))]))

(define (lower-call ctx env st e ptr?)
  (define src (ast-src e))
  (define type (ast-type e))
  (define-values (target callee ops st1)
    (lower-call-parts ctx env st e ptr?))
  (cond
    [(not target)
     (values (core-i 0) (add-diag st1 "call to unknown function" callee))]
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
     (values result-ptr st6)]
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
       (match-define (list target p-e off-e v-e) rands)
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
       (match-define (list target x-e) rands)
       (define target-type target)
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
                                           (project-type type (lctx-decls ctx)))
                                st3))
                (values (core-v dst) st4))
              (values (core-i 0) (add-diag st1 "bad primitive arity" e))))
        ;; Unary integer ops keep the operand type and normalize narrow
        ;; results.  `reverse?` swaps the operands for neg: 0 - x (not x - 0).
        (define (unop op reverse?)
          (if (arity 1)
              (let* ([x (car ops)]
                     [a (if reverse? (core-i 0) x)]
                     [b (if reverse? x (core-i -1))])
                (let-values ([(dst st2) (new-vreg st1 type 'temp (symbol->string name))])
                  (define st3 (emit-binop st2 src op (core-v dst) a b))
                  (define st4
                    (if (and (rt:type-bnum? type) (< (cadr type) 64))
                        (emit-norm st3 src (core-v dst) (core-v dst)
                                   (project-type type (lctx-decls ctx)))
                        st3))
                  (values (core-v dst) st4)))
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
          [(neg) (unop 'sub #t)]
          [(bnot) (unop 'xor #f)]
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
  (define st0 (check-plan-vregs plan (initial-state plan decls)))
  (define env0 (global-env decls))
  (define-values (env1 st1) (lower-params ctx tf st0 env0))
  (define ret (typed-fun-ret tf))
  (define st2 (lower-tail ctx env1 st1 (typed-fun-body tf) ret))
  (define st3 (finish-state st2))
  (define blocks
    (prune-blocks (reverse (lstate-done-rev st3)) (list 'block 0)))
  (define raw-fun
    (make-core-fun (typed-fun-label tf)
                   (typed-fun-name tf)
                   (core-params tf plan)
                   (project-type ret decls)
                   (reverse (lstate-vregs-rev st3))
                   (reverse (lstate-slots-rev st3))
                   (list 'block 0)
                   blocks
                   (typed-fun-src tf)))
  (define fun (prune-vregs raw-fun))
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

(define (core-globals-from-decls decls)
  (for/list ([g (in-list (rt-declarations-globals decls))])
    (make-core-global (global-decl-label g)
                      (project-type (global-decl-type g) decls)
                      #f)))

(define (core-globals-from-defs globals decls)
  (for/list ([g (in-list globals)])
    (make-core-global (rt-global-label g)
                      (project-type (rt-global-type g) decls)
                      (translate-global-init (rt-global-init g)))))

(define (append-global-diags globals diags)
  (append
   diags
   (for/list ([g (in-list globals)]
              #:when (and (rt-global-init g)
                          (not (translate-global-init (rt-global-init g)))
                          (not (ast? (rt-global-init g)))))
     (make-diagnostic 'rt-lower "global initializer is not a constant"
                      (rt-global-init g)))))

;; Convenience for a single-module slice.
(define (lower-module path tf plan decls)
  (define-values (fun consts diags) (lower-fun* tf plan decls))
  (define globals
    (append consts (core-globals-from-decls decls)))
  (values (make-core-module path globals (list fun))
          (append-global-diags '() diags)))

;; Full typed-module lowering used by the rebuilt rt frontend.
(define (resolve-entry-fun decls entry-function)
  (and entry-function
       (entry-function? entry-function)
       (findf (lambda (fd)
                (equal? (fun-decl-key fd) (entry-function-key entry-function)))
              (rt-declarations-funs decls))))

;; Any global whose typed AST initializer is not statically encodable belongs
;; in the synthetic #%image-init function.  This includes aggregates and
;; scalar/lambda-ptr globals with non-literal initializer expressions.
(define (lower-image-init-fun gls)
  (define src #f)
  (for/list ([g (in-list gls)]
             #:when (let ([init (rt-global-init g)])
                      (and init
                           (ast? init)
                           (not (translate-global-init init)))))
    (ast-set src 'void
             (place-var src (rt-global-type g) (rt-global-key g))
             (rt-global-init g))))

(define (lower-typed-module typed-module decls plan-module
                            #:entry-function [entry-function #f]
                            #:image-init? [image-init? #t])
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
  (define-values (funs* init-consts diags*)
    (if (not image-init?)
        (values funs '() diags)
        (let ([fd (resolve-entry-fun decls entry-function)])
          (cond
            [(not fd)
             ;; No entry to wrap (e.g. library-only module); no image-init.
             (values funs '() diags)]
            [(not (null? (fun-decl-param-types fd)))
             (values funs '()
                     (append diags
                             (list (make-diagnostic
                                    'rt-lower
                                    "#%image-init entry function must take no parameters"
                                    (fun-decl-label fd)))))]
            [else
             (define init-sets (lower-image-init-fun gls))
             (define entry-call
               (ast-call #f (fun-decl-ret fd) (fun-decl-key fd) '()))
             (define body
               (ast-begin #f 'void (append init-sets (list entry-call))))
             (define init-tf
               (make-typed-fun '#%image-init "#%image-init" '() 'void body #f))
             (define init-plan (plan-typed-fun init-tf))
             (define-values (init-core init-consts init-diags)
               (lower-fun* init-tf init-plan decls))
             (values (append funs (list init-core))
                     init-consts
                     (append diags init-diags))]))))
  (define globals
    (append consts init-consts (core-globals-from-defs gls decls)))
  (values (make-core-module (rt-module-path typed-module)
                            globals funs*)
          (append-global-diags gls diags*)))
