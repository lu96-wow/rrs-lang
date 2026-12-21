#lang racket/base

;; Lowering state, plan binding, block/instruction emission, and core helpers.

(provide
 (struct-out lctx)
 (struct-out lstate)
 loc-vreg loc-slot loc-global
 loc-vreg? loc-slot? loc-global? loc-id loc-label
 env-lookup
 form-loc
 diag*
 add-diag
 add-diagnostics
 plan-vreg-by-key plan-slot-by-key plan-param-by-key plan-slot-by-id
 max-id
 project-type
 plan-core-vreg plan-core-slot
 check-plan-vregs
 initial-state
 new-vreg new-slot
 fresh-block fresh-blocks fresh-ret start-block ensure-block
 emit-instr emit-term finish-state
 term-targets prune-blocks
 asm-vreg-ids instr-vreg-ids block-vreg-ids prune-vregs
 global-env flat-env
 lower-params core-params
 i
 emit-mov emit-store emit-load emit-lea ensure-addr-vreg
 emit-copy emit-zero emit-const emit-global-get emit-binop
 emit-cmp emit-norm emit-jump emit-brz emit-ret emit-call
 void-or-never? aggregate? array-stride align-up
 type-size-in type-align-in struct-field-type
 slot-address-vreg slot-field-address-vreg)

(require (for-syntax racket/base "../../compiler/common/compiler-site.rkt")
         racket/list
         racket/match
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/compiler-site.rkt"
         "../../compiler/common/sexp.rkt"
         "../../compiler/core/api.rkt"
         (prefix-in rt: "../types.rkt")
         "../datum.rkt")

;; ---------------------------------------------------------------------------
;; internal state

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

(define (loc-vreg? x) (tagged-list? x 'loc-vreg))
(define (loc-slot? x) (tagged-list? x 'loc-slot))
(define (loc-global? x) (tagged-list? x 'loc-global))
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
  ;; Must match the layout rule used by type-size for (array elem n):
  ;; each element occupies align-up(size, align).
  (define structs (rt-declarations-structs decls))
  (align-up (rt:type-size elem structs)
            (max 1 (rt:type-align elem structs))))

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
