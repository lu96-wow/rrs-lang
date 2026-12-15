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

(require (for-syntax racket/base "../../common/compiler-site.rkt")
         racket/list
         racket/match
         "../../common/diagnostic.rkt"
         "../../common/compiler-site.rkt"
         "../../core/api.rkt"
         (prefix-in rt: "types.rkt")
         "datum.rkt"
         "storage.rkt")

;; ---------------------------------------------------------------------------
;; internal state

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(struct lctx (plan decls fun-label ret-type) #:transparent)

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

(define (form-loc form)
  (cond
    [(ast? form) (src->srcloc (ast-src form))]
    [(place? form) (src->srcloc (place-src form))]
    [(let-binding? form) (src->srcloc (binding-src form))]
    [(typed-fun? form) (src->srcloc (typed-fun-src form))]
    [(and (rt-global? form) (rt-global-init form))
     (src->srcloc (ast-src (rt-global-init form)))]
    [else (src->srcloc form)]))

(define (diag* who msg form site)
  (make-diagnostic* who msg form (form-loc form) #f site))

(define-syntax (add-diag stx)
  (syntax-case stx ()
    [(_ st msg form)
     #`(struct-copy lstate st
                    [diags-rev
                     (cons (diag* 'rt-lower msg form
                                  (quote #,(syntax->compiler-site stx)))
                           (lstate-diags-rev st))])]))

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
  ;; A terminated path emits nothing; callers must not continue normal lowering.
  (if (not (lstate-current-label st))
      st
      (struct-copy lstate st
                   [current-instrs-rev
                    (cons instr (lstate-current-instrs-rev st))])))

(define (emit-term st term)
  (if (not (lstate-current-label st))
      st
      (let ([label (lstate-current-label st)])
        (define block
          (make-core-block label
                           (reverse (lstate-current-instrs-rev st))
                           term
                           (core-instr-src term)))
        (struct-copy lstate st
                     [done-rev (cons block (lstate-done-rev st))]
                     [current-label #f]
                     [current-instrs-rev '()]))))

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

;; Flat function environment: storage-plan already assigns every formal/local
;; key to a vreg or slot, and keys are unique (no closures).  Scalar params have
;; both a param slot and a vreg; env prefers the vreg (entry code loads into it).
(define (flat-env decls plan)
  (define vreg-keys (make-hash))
  (define vpairs
    (for/list ([v (in-list (storage-plan-vregs plan))])
      (hash-set! vreg-keys (plan-vreg-key v) #t)
      (cons (plan-vreg-key v) (loc-vreg (plan-vreg-id v)))))
  (define spairs
    (for/list ([sl (in-list (storage-plan-slots plan))]
               #:unless (hash-has-key? vreg-keys (plan-slot-key sl)))
      (cons (plan-slot-key sl) (loc-slot (plan-slot-id sl)))))
  (append (global-env decls) vpairs spairs))

(define (lower-params ctx tf st)
  (define plan (lctx-plan ctx))
  (define src (typed-fun-src tf))
  (let loop ([fs (typed-fun-formals tf)] [st st])
    (cond
      [(null? fs) st]
      [else
       (define f (car fs))
       (define key (typed-formal-key f))
       (define type (typed-formal-type f))
       (define p (plan-param-by-key plan key))
       (cond
         [(not p)
          (loop (cdr fs) (add-diag st "missing param slot" f))]
         [else
          (define slot (plan-param-slot p))
          (define pv (plan-vreg-by-key plan key))
          (cond
            [pv
             (define id (plan-vreg-id pv))
             (define st* (emit-instr st (core-instr 'load src (project-type type (lctx-decls ctx))
                                                    (core-v id) (core-s slot)
                                                    (core-i 0))))
             (loop (cdr fs) st*)]
            [else (loop (cdr fs) st)])])])))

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
  (define-values (st1 bind-id bind-core mode-map first-out diags post-writes-rev)
    (for/fold ([st st] [bid '()] [bcore '()] [mm '()] [first #f] [ds '()] [post '()])
              ([b (in-list bind-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm bind entry" b
                         #:srcloc (src->srcloc src)))
      (cond
        [(not (and (list? b)
                   (= 4 (length b))
                   (symbol? (car b))
                   (symbol? (cadr b))))
         (values st bid bcore mm first (cons bad ds) post)]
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
                       ds post)]
              [(and loc (loc-global? loc))
               ;; Module/imported globals are memory locations, not vregs.
               ;; Materialize in/inout with global-get before the asm and write
               ;; out/inout back with global-set after it.
               (define-values (vid st-ready)
                 (let-values ([(id st*) (new-vreg st vtype 'asm
                                                 (symbol->string name))])
                   (if (memq mode '(in inout))
                       (values id
                               (emit-global-get st* src (core-v id)
                                                (core-g (loc-label loc))))
                       (values id st*))))
               (values st-ready
                       (cons (cons name vid) bid)
                       (cons (list name vid mode) bcore)
                       (cons (cons name mode) mm)
                       (if (and (memq mode '(out inout)) (not first))
                           vid first)
                       ds
                       (if (memq mode '(out inout))
                           (cons (cons (loc-label loc) vid) post)
                           post))]
              [else
               (values st bid bcore mm first
                       (cons (make-diagnostic
                              'rt-lower
                              "asm in/out binding must be a scalar vreg"
                              b
                              #:srcloc (src->srcloc src))
                             ds)
                       post)])]
           [(temp)
            (define-values (id st*) (new-vreg st vtype 'asm name))
            (values st*
                    (cons (cons name id) bid)
                    (cons (list name id mode) bcore)
                    (cons (cons name mode) mm)
                    first ds post)]
           [else
            (values st bid bcore mm first
                    (cons (make-diagnostic
                           'rt-lower "unknown asm binding mode" b
                           #:srcloc (src->srcloc src))
                          ds)
                    post)])])))

  (define-values (fixed-core fixed-names diags2)
    (for/fold ([fc '()] [fn '()] [ds diags])
              ([f (in-list fixed-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm fixed-reg entry" f
                         #:srcloc (src->srcloc src)))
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
                           'rt-lower "asm fixed-reg names an unbound asm-name" f
                           #:srcloc (src->srcloc src))
                          ds))]
           [else
            (values (cons (list (cdr p) preg) fc)
                    (cons (list name preg) fn)
                    ds)])])))

  (define-values (reads writes asm-diags)
    (asm-check bind-id fixed-names mode-map effects instrs
               #:srcloc (src->srcloc src)))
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
  (define st4
    (for/fold ([s st3]) ([pw (in-list (reverse post-writes-rev))])
      (emit-instr s (i 'global-set src (core-g (car pw)) (core-v (cdr pw))))))
  (values (if first-out (core-v first-out) (core-i 0)) st4))

;; ---------------------------------------------------------------------------
;; entry

(define (lower-fun* tf plan decls)
  (define ret (typed-fun-ret tf))
  (define ctx (lctx plan decls (typed-fun-label tf) ret))
  (define st0 (check-plan-vregs plan (initial-state plan decls)))
  (define env (flat-env decls plan))
  (define st1 (lower-params ctx tf st0))
  (define st2 (lower-tail ctx env st1 (typed-fun-body tf) ret))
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
                      (rt-global-init g)
                      #:srcloc (and (ast? (rt-global-init g))
                                    (src->srcloc (ast-src (rt-global-init g))))))))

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
                                   (typed-fun-label tf)
                                   #:srcloc (src->srcloc (typed-fun-src tf))))))]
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
               (ast-call #f (fun-decl-ret fd) (fun-decl-label fd) '()))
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
