#lang racket/base

;; rt lower pass: optimized typed AST + storage plans + declarations -> LIR.
;;
;; Produces a single LIR chain with explicit basic blocks/terminators.  This
;; pass handles scalar/control/call/aggregate/place/load-store/cast/asm forms
;; and generates per-global init helpers, module init functions and %rt-start.
;; Tail calls are not yet specialized (ordinary call/ret preserves semantics);
;; later passes can add tailcall lowering without changing front-end contracts.

(provide lower-rt-program)

(require racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/analyzer.rkt"
         "types.rkt"
         "declarations.rkt"
         "ast.rkt"
         "storage.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; info tables from declarations

(struct global-info (label type size align init-kind loc) #:transparent)
(struct func-info (label sig loc) #:transparent)
(struct decl-info (structs globals funcs module-inits entry-label entry-sig entry-loc)
  #:transparent)

(define (collect-decl-info declared)
  (define structs (make-hash))
  (define globals (make-hash))
  (define funcs (make-hash))
  (define module-inits '())
  (for ([dm (in-vector (declared-program-modules declared))])
    (set! module-inits
          (append module-inits (list (list (declared-module-path dm)
                                           (declared-module-init-label dm)))))
    (for ([(tid sd) (in-hash (declared-module-structs dm))])
      (hash-set! structs tid sd))
    (for ([f (in-vector (declared-module-functions dm))])
      (hash-set! funcs (function-decl-id f)
                 (func-info (function-decl-link-label f)
                            (rt-signature
                             (for/vector ([p (in-vector (function-decl-params f))])
                               (param-decl-type p))
                             (function-decl-ret f))
                            (function-decl-loc f))))
    (for ([g (in-vector (declared-module-globals dm))])
      (hash-set! globals (global-decl-id g)
                 (global-info (global-decl-link-label g)
                              (global-decl-type g)
                              0 0
                              (global-decl-init-kind g)
                              (global-decl-loc g)))))
  (define entry-bid (declared-program-entry-function declared))
  (define entry-fi (hash-ref funcs entry-bid #f))
  (unless entry-fi
    (parse-error 'rt-lower "entry function declaration not found" #f))
  (decl-info structs globals funcs module-inits
             (func-info-label entry-fi) (func-info-sig entry-fi)
             (func-info-loc entry-fi)))

(define (layout-lookup info)
  (lambda (tid)
    (define sd (hash-ref (decl-info-structs info) tid #f))
    (and sd (cons (struct-decl-size sd) (struct-decl-align sd)))))

(define (type-size* info t) (type-size t (layout-lookup info)))
(define (type-align* info t) (type-align t (layout-lookup info)))

;; ---------------------------------------------------------------------------
;; lower function state and CFG builder

(struct local-loc (kind id type) #:transparent) ; kind=vreg|slot
(struct place-vreg (id type) #:transparent)
(struct place-addr (operand type) #:transparent)

(struct mblock (label instrs term) #:mutable)

(struct lfunc
  (info
   name
   nparams
   ret-type
   sret?
   sret-vreg
   slots-rev
   next-slot
   next-vreg
   next-block
   blocks
   order-rev
   current
   env
   vreg-types   ; vreg-id -> type (front-end type)
   func-loc)
  #:mutable)

(define (fresh-block-label! lf)
  (define n (lfunc-next-block lf))
  (set-lfunc-next-block! lf (add1 n))
  (string->symbol (format "b~a" n)))

(define (begin-block! lf label)
  (define mb (mblock label '() #f))
  (hash-set! (lfunc-blocks lf) label mb)
  (set-lfunc-order-rev! lf (cons label (lfunc-order-rev lf)))
  (set-lfunc-current! lf label)
  label)

(define (new-block! lf [label #f])
  (begin-block! lf (or label (fresh-block-label! lf))))

(define (current-block lf)
  (hash-ref (lfunc-blocks lf) (lfunc-current lf)))

(define (emit! lf instr)
  (define b (current-block lf))
  (when (mblock-term b)
    (rt-error 'rt-lower
              (format "emit into terminated block ~a" (mblock-label b))
              (or (lfunc-func-loc lf) (origin 'rt-lower 'block #f))))
  (set-mblock-instrs! b (cons instr (mblock-instrs b))))

(define (terminate! lf term)
  (define b (current-block lf))
  (when (mblock-term b)
    (rt-error 'rt-lower
              (format "double terminator in block ~a" (mblock-label b))
              (or (lfunc-func-loc lf) (origin 'rt-lower 'block #f))))
  (set-mblock-term! b term))

(define (term-set? lf)
  (and (mblock-term (current-block lf)) #t))

(define (new-vreg! lf type)
  (define id (lfunc-next-vreg lf))
  (set-lfunc-next-vreg! lf (add1 id))
  (hash-set! (lfunc-vreg-types lf) id type)
  id)

(define (new-vreg-op! lf type)
  (lir-vreg (new-vreg! lf type)))

(define (alloc-temp-slot! lf type kind [name "tmp"] [loc #f])
  (define-values (size align) (type-size-align type (layout-lookup (lfunc-info lf))))
  (define id (lfunc-next-slot lf))
  (set-lfunc-next-slot! lf (add1 id))
  (define sloc (or loc (lfunc-func-loc lf)
                   (origin 'rt-lower 'temp-slot #f)))
  (define s (lir-slot id kind type size align name sloc))
  (set-lfunc-slots-rev! lf (cons s (lfunc-slots-rev lf)))
  s)

(define (alloc-temp-slot-op! lf type [kind 'temp] [name "tmp"] [loc #f])
  (lir-slot-op (lir-slot-id (alloc-temp-slot! lf type kind name loc))))

(define (slot-size lf op-or-slot)
  (define id (if (lir-slot-op? op-or-slot) (lir-slot-op-id op-or-slot)
                 (lir-slot-id op-or-slot)))
  (for/first ([s (in-list (lfunc-slots-rev lf))]
              #:when (= (lir-slot-id s) id))
    (lir-slot-size s)))

(define (predicate-fail who msg)
  (parse-error who msg #f))

;; `emit-entry?` controls whether entry param reads / sret pointer load are
;; emitted.  Module-init and %rt-start synthetic functions have empty plans.
(define (new-lfunc info name nparams ret sret? plan [emit-entry? #t] [func-loc #f])
  (define floc (or func-loc (origin 'rt-lower 'function #f)))
  (define (mk-slot s)
    (define ty (plan-slot-type s))
    (define-values (size align) (type-size-align ty (layout-lookup info)))
    (lir-slot (plan-slot-id s) (plan-slot-kind s) ty size align
              (plan-slot-name s) (or (plan-slot-loc s) floc)))
  (define slots-rev (reverse (map mk-slot (vector->list (storage-plan-function-slots plan)))))
  (define next-slot (vector-length (storage-plan-function-slots plan)))
  (define plan-vregs (storage-plan-function-vregs plan))
  (define next-vreg (vector-length plan-vregs))
  (define env (make-hash))
  (define vreg-types (make-hash))
  (for ([v (in-vector plan-vregs)])
    (hash-set! env (plan-vreg-ref v)
               (local-loc 'vreg (plan-vreg-id v) (plan-vreg-type v)))
    (hash-set! vreg-types (plan-vreg-id v) (plan-vreg-type v)))
  (for ([s (in-vector (storage-plan-function-slots plan))])
    (define ref (plan-slot-ref s))
    (when (and (exact-integer? ref) (not (hash-has-key? env ref)))
      (hash-set! env ref (local-loc 'slot (plan-slot-id s) (plan-slot-type s)))))
  (define lf
    (lfunc info name nparams ret sret? #f slots-rev next-slot next-vreg 0
           (make-hash) '() #f env vreg-types floc))
  (new-block! lf 'entry)
  (when emit-entry?
    ;; Scalar parameters with vreg homes are read from ABI param slots at entry.
    (for ([v (in-vector plan-vregs)])
      (when (eq? (plan-vreg-kind v) 'param)
        (define pp
          (for/first ([p (in-vector (storage-plan-function-params plan))]
                      #:when (equal? (plan-param-ref p) (plan-vreg-ref v)))
            p))
        (unless pp
          (predicate-fail 'rt-lower
                          (format "param vreg missing param record: ~a"
                                  (plan-vreg-name v))))
        (emit! lf (lir-param (lir-vreg (plan-vreg-id v))
                             (plan-param-index pp)
                             (or (plan-param-loc pp) floc)))))
    ;; Hidden sret parameter is stored in its param slot as a raw pointer.
    (when sret?
      (define sret-slot
        (for/first ([s (in-vector (storage-plan-function-slots plan))]
                    #:when (eq? (plan-slot-kind s) 'sret))
          s))
      (unless sret-slot
        (predicate-fail 'rt-lower "aggregate return function missing sret slot"))
      (define dst (new-vreg-op! lf (ptr-type ret)))
      (emit! lf (lir-load (ptr-type ret) dst
                          (lir-slot-op (plan-slot-id sret-slot)) 0
                          (or (plan-slot-loc sret-slot) floc)))
      (set-lfunc-sret-vreg! lf dst)))
  lf)

(define (emit-const-int! lf value loc)
  (define dst (new-vreg-op! lf 's64))
  (emit! lf (lir-const dst value loc))
  dst)

;; ---------------------------------------------------------------------------
;; typed expression type helper

(define (typed-expr-type e)
  (cond
    [(rt-int? e) (rt-int-type e)]
    [(rt-bool? e) 'bool]
    [(rt-void? e) 'void]
    [(rt-var? e) (rt-var-type e)]
    [(rt-define-var? e) 'void]
    [(rt-set? e) 'void]
    [(rt-if? e) (rt-if-type e)]
    [(rt-when? e) 'void]
    [(rt-while? e) (rt-while-type e)]
    [(rt-block? e) (rt-block-type e)]
    [(rt-let? e) (rt-let-type e)]
    [(rt-return? e) 'never]
    [(rt-call? e) (rt-call-ret e)]
    [(rt-call-ptr? e) (rt-call-ptr-ret e)]
    [(rt-lambda-ptr-ref? e) (rt-lambda-ptr-ref-type e)]
    [(rt-prim? e) (rt-prim-type e)]
    [(rt-read? e) (rt-read-type e)]
    [(rt-addr-of? e) (rt-addr-of-type e)]
    [(rt-make? e) (rt-make-type e)]
    [(rt-zero? e) (rt-zero-type e)]
    [(rt-array-of? e) (rt-array-of-type e)]
    [(rt-asm? e)
     (or (for/first ([b (in-vector (rt-asm-bindings e))]
                     #:when (or (rt-asm-out? b) (rt-asm-inout? b)))
           (if (rt-asm-out? b) (rt-asm-out-type b) (rt-asm-inout-type b)))
         'void)]
    [else #f]))

(define (aggregate-type? t) (rt-aggregate-type? t))

;; ---------------------------------------------------------------------------
;; address helpers

(define (materialize-address! lf op loc [result-type 'addr])
  ;; Return an operand suitable as a pointer value (vreg/imm).  Frame slot and
  ;; global operands denote addresses; convert them via addr-of into a vreg.
  (cond
    [(or (lir-slot-op? op) (lir-global-op? op))
     (define dst (new-vreg-op! lf result-type))
     (emit! lf (lir-addr-of dst op loc))
     dst]
    [else op]))

(define (addr-add-imm! lf base off loc)
  (if (and (exact-integer? off) (zero? off))
      base
      (let ([dst (new-vreg-op! lf 'addr)])
        (emit! lf (lir-binop '+ 'b64 dst base (lir-imm off) loc))
        dst)))

(define (addr-at-offset! lf base off loc)
  (addr-add-imm! lf (materialize-address! lf base loc) off loc))

;; ---------------------------------------------------------------------------
;; place lowering

(define (lower-place lf p)
  (cond
    [(rt-place-var? p)
     (define ref (rt-place-var-ref p))
     (if (exact-integer? ref)
         (let ([loc (hash-ref (lfunc-env lf) ref #f)])
           (unless loc
             (predicate-fail 'rt-lower
                             (format "unbound local in place: ~a" (rt-place-var-name p))))
           (if (eq? (local-loc-kind loc) 'vreg)
               (values (place-vreg (local-loc-id loc) (local-loc-type loc))
                       (local-loc-type loc))
               (values (place-addr (lir-slot-op (local-loc-id loc))
                                   (local-loc-type loc))
                       (local-loc-type loc))))
         (let ([gi (hash-ref (decl-info-globals (lfunc-info lf)) ref #f)])
           (unless gi
             (predicate-fail 'rt-lower
                             (format "unbound global in place: ~a" (rt-place-var-name p))))
           (values (place-addr (lir-global-op (global-info-label gi))
                               (global-info-type gi))
                   (global-info-type gi))))]
    [(rt-place-field? p)
     (define-values (loc base-ty) (lower-place lf (rt-place-field-base p)))
     (unless (struct-type? base-ty)
       (predicate-fail 'rt-lower "field-ref base is not a struct place"))
     (define sd (hash-ref (decl-info-structs (lfunc-info lf))
                          (struct-type-id base-ty) #f))
     (unless sd (predicate-fail 'rt-lower "unknown struct type in field-ref"))
     (define fid (rt-place-field-field-id p))
     (define fd
       (for/first ([f (in-vector (struct-decl-fields sd))]
                   #:when (field-id=? (field-decl-id f) fid))
         f))
     (unless fd (predicate-fail 'rt-lower "unknown struct field in field-ref"))
     (define base-op
       (cond
         [(place-addr? loc) (place-addr-operand loc)]
         [else (predicate-fail 'rt-lower "field-ref on vreg place")]))
     ;; A frame/global slot operand denotes a place address here; convert it
     ;; to a pointer value before address arithmetic or value consumers would
     ;; treat it as a stored scalar value.
     (define base-addr
       (materialize-address! lf base-op (rt-place-field-loc p)))
     (define addr (addr-add-imm! lf base-addr (field-decl-offset fd)
                                 (rt-place-field-loc p)))
     (values (place-addr addr (field-decl-type fd)) (field-decl-type fd))]
    [(rt-place-index? p)
     (define-values (loc base-ty) (lower-place lf (rt-place-index-base p)))
     (unless (array-type? base-ty)
       (predicate-fail 'rt-lower "index-ref base is not an array place"))
     (define base-op (if (place-addr? loc) (place-addr-operand loc)
                         (predicate-fail 'rt-lower "index-ref on vreg place")))
     (define base-addr
       (materialize-address! lf base-op (rt-place-index-loc p)))
     (define-values (idx-op idx-ty) (lower-expr lf (rt-place-index-index p)))
     (when (eq? idx-ty 'never) (values (place-addr base-addr base-ty) base-ty))
     (define stride (type-size* (lfunc-info lf) (array-type-elem base-ty)))
     (define off-op
       (if (and (lir-imm? idx-op) (exact-integer? (lir-imm-value idx-op)))
           (lir-imm (* (lir-imm-value idx-op) stride))
           (let ([dst (new-vreg-op! lf 'b64)])
             (emit! lf (lir-binop '* 'b64 dst idx-op (lir-imm stride)
                                  (rt-place-index-loc p)))
             dst)))
     (define addr
       (if (and (lir-imm? off-op) (zero? (lir-imm-value off-op)))
           base-addr
           (let ([dst (new-vreg-op! lf 'addr)])
             (emit! lf (lir-binop '+ 'b64 dst base-addr off-op
                                  (rt-place-index-loc p)))
             dst)))
     (define ety (array-type-elem base-ty))
     (values (place-addr addr ety) ety)]
    [(rt-place-deref? p)
     (define-values (ptr-op _pty)
       (lower-expr lf (rt-place-deref-ptr-expr p)))
     (define ty (rt-place-deref-type p))
     (values (place-addr ptr-op ty) ty)]
    [else (predicate-fail 'rt-lower "invalid place")]))

(define (lower-read-place lf place ty loc)
  (define-values (loc* _pty) (lower-place lf place))
  (cond
    [(place-vreg? loc*)
     (values (lir-vreg (place-vreg-id loc*)) ty)]
    [else
     (define addr (place-addr-operand loc*))
     (if (aggregate-type? ty)
         (let ([tmp (alloc-temp-slot-op! lf ty 'temp "agg-read" loc)])
           (emit! lf (lir-copy-bytes tmp addr
                                     (type-size* (lfunc-info lf) ty) loc))
           (values tmp ty))
         (let ([dst (new-vreg-op! lf ty)])
           (emit! lf (lir-load ty dst addr 0 loc))
           (values dst ty)))]))

(define (lower-write-place! lf place rhs ty loc)
  (define-values (loc* _pty) (lower-place lf place))
  (cond
    [(place-vreg? loc*)
     (emit! lf (lir-mov (lir-vreg (place-vreg-id loc*)) rhs loc))]
    [else
     (define addr (place-addr-operand loc*))
     (if (aggregate-type? ty)
         (emit! lf (lir-copy-bytes addr rhs
                                   (type-size* (lfunc-info lf) ty) loc))
         (emit! lf (lir-store ty rhs addr 0 loc)))]))

;; ---------------------------------------------------------------------------
;; sequence / blocks

(define (lower-sequence lf exprs loc)
  (define n (vector-length exprs))
  (cond
    [(zero? n) (values #f 'void)]
    [else
     (let loop ([i 0])
       (define e (vector-ref exprs i))
       (if (= i (sub1 n))
           (lower-expr lf e)
           (let-values ([(_op ty) (lower-discard lf e)])
             (if (eq? ty 'never)
                 (values #f 'never)
                 (loop (add1 i))))))]))

(define (lower-discard lf e)
  (lower-expr lf e))

(define (lower-block lf b)
  (lower-sequence lf (rt-block-exprs b) (rt-block-loc b)))

;; Tail-position lowering.  Tail positions are the function body's last
;; expression, return values, let/block last expressions and both arms of an
;; if in tail position (but not when/while bodies).  Direct/indirect calls in
;; tail position become tailcall terminators; all other forms lower normally
;; and finish with the function's return sequence.
(define (finish-tail-value! lf op ty loc)
  (cond
    [(term-set? lf) (void)]
    [(eq? ty 'never)
     (terminate! lf (term-unreachable loc))]
    [else
     (define ret-ty (lfunc-ret-type lf))
     (cond
       [(eq? ret-ty 'void)
        (when op
          (predicate-fail 'rt-lower "void function tail expression produced a value"))
        (terminate! lf (term-ret #f loc))]
       [(aggregate-type? ret-ty)
        (unless op
          (predicate-fail 'rt-lower "aggregate tail expression missing value"))
        (define sret (lfunc-sret-vreg lf))
        (unless sret
          (predicate-fail 'rt-lower "aggregate tail return missing sret pointer"))
        (emit! lf (lir-copy-bytes sret op
                                  (type-size* (lfunc-info lf) ret-ty) loc))
        (terminate! lf (term-ret #f loc))]
       [else
        (unless op
          (predicate-fail 'rt-lower "scalar tail expression missing value"))
        (terminate! lf (term-ret op loc))])]))

(define (lower-tail lf e)
  (cond
    [(rt-return? e) (lower-return lf e)]
    [(rt-call? e)
     (define loc (rt-call-loc e))
     (define callee (rt-call-callee e))
     (define fi (hash-ref (decl-info-funcs (lfunc-info lf)) callee #f))
     (unless fi
       (predicate-fail 'rt-lower
                       (format "unknown function call target: ~a" callee)))
     (define sig (func-info-sig fi))
     (define callee-ret (rt-signature-ret sig))
     (if (rt-type=? callee-ret (lfunc-ret-type lf))
         (let ([params (rt-signature-param-types sig)]
               [label (func-info-label fi)])
           (define-values (args ok?)
             (lower-call-args lf (rt-call-args e) params loc))
           (if (not ok?)
               (begin
                 (unless (term-set? lf)
                   (terminate! lf (term-unreachable loc)))
                 (values #f 'never))
               (let ([sret-op
                      (and (aggregate-type? callee-ret)
                           (lfunc-sret-vreg lf))])
                 (when (and (aggregate-type? callee-ret) (not sret-op))
                   (predicate-fail 'rt-lower
                                   "aggregate tailcall missing sret pointer"))
                 (terminate! lf (term-tailcall label args sret-op loc))
                 (values #f 'never))))
         (let-values ([(op ty) (lower-expr lf e)])
           (finish-tail-value! lf op ty loc)
           (values #f 'never)))]
    [(rt-call-ptr? e)
     (define-values (target-op sig args ret loc ok?)
       (lower-call-ptr-parts lf e))
     (cond
       [(not ok?)
        (unless (term-set? lf)
          (terminate! lf (term-unreachable loc)))
        (values #f 'never)]
       [(rt-type=? ret (lfunc-ret-type lf))
        (define sret-op
          (and (aggregate-type? ret) (lfunc-sret-vreg lf)))
        (when (and (aggregate-type? ret) (not sret-op))
          (predicate-fail 'rt-lower
                          "aggregate tailcall-ptr missing sret pointer"))
        (terminate! lf (term-tailcall-ptr target-op sig args sret-op loc))
        (values #f 'never)]
       [(eq? ret 'never)
        (emit! lf (lir-call-ptr #f target-op sig args #f loc))
        (unless (term-set? lf)
          (terminate! lf (term-unreachable loc)))
        (values #f 'never)]
       [else
        (predicate-fail 'rt-lower
                        "tailcall-ptr return type does not match function return")])]
    [(rt-if? e)
     (define test-e (rt-if-test e))
     (define then-e (rt-if-then e))
     (define else-e (rt-if-else e))
     (cond
       [(rt-bool? test-e)
        (if (rt-bool-value test-e)
            (lower-tail lf then-e)
            (lower-tail lf else-e))]
       [else
        (define loc (rt-if-loc e))
        (define-values (test-op test-ty) (lower-expr lf test-e))
        (cond
          [(eq? test-ty 'never)
           (unless (term-set? lf) (terminate! lf (term-unreachable loc)))
           (values #f 'never)]
          [else
           (define then-l (fresh-block-label! lf))
           (define else-l (fresh-block-label! lf))
           (terminate! lf
                       (term-branch 'bne test-op (lir-imm 0)
                                    then-l else-l loc))
           (begin-block! lf then-l)
           (lower-tail lf then-e)
           (unless (term-set? lf)
             (terminate! lf (term-unreachable loc)))
           (begin-block! lf else-l)
           (lower-tail lf else-e)
           (unless (term-set? lf)
             (terminate! lf (term-unreachable loc)))
           (values #f 'never)])])]
    [(rt-block? e)
     (define exprs (rt-block-exprs e))
     (define loc (rt-block-loc e))
     (define n (vector-length exprs))
     (if (zero? n)
         (begin
           (finish-tail-value! lf #f 'void loc)
           (values #f 'never))
         (let loop ([i 0])
           (define e0 (vector-ref exprs i))
           (if (= i (sub1 n))
               (lower-tail lf e0)
               (let-values ([(_op ty) (lower-discard lf e0)])
                 (if (eq? ty 'never)
                     (begin
                       (unless (term-set? lf)
                         (terminate! lf (term-unreachable loc)))
                       (values #f 'never))
                     (loop (add1 i)))))))]
    [(rt-let? e)
     (let loop ([i 0])
       (define bs (rt-let-bindings e))
       (cond
         [(= i (vector-length bs))
          (lower-tail lf (rt-let-body e))]
         [else
          (define b (vector-ref bs i))
          (define-values (op ty0) (lower-expr lf (rt-let-binding-init b)))
          (if (eq? ty0 'never)
              (begin
                (unless (term-set? lf)
                  (terminate! lf (term-unreachable (rt-let-binding-loc b))))
                (values #f 'never))
              (begin
                (assign-local! lf (rt-let-binding-id b) op
                               (rt-let-binding-type b)
                               (rt-let-binding-loc b))
                (loop (add1 i))))]))]
    [else
     (define loc
       (cond [(rt-set? e) (rt-set-loc e)]
             [(rt-when? e) (rt-when-loc e)]
             [(rt-while? e) (rt-while-loc e)]
             [(rt-define-var? e) (rt-define-var-loc e)]
             [(rt-int? e) (rt-int-loc e)]
             [(rt-bool? e) (rt-bool-loc e)]
             [(rt-void? e) (rt-void-loc e)]
             [(rt-var? e) (rt-var-loc e)]
             [(rt-prim? e) (rt-prim-loc e)]
             [(rt-read? e) (rt-read-loc e)]
             [(rt-addr-of? e) (rt-addr-of-loc e)]
             [(rt-make? e) (rt-make-loc e)]
             [(rt-zero? e) (rt-zero-loc e)]
             [(rt-array-of? e) (rt-array-of-loc e)]
             [(rt-asm? e) (rt-asm-loc e)]
             [(rt-lambda-ptr-ref? e) (rt-lambda-ptr-ref-loc e)]
             [else #f]))
     (define-values (op ty) (lower-expr lf e))
     (finish-tail-value! lf op ty loc)
     (values #f 'never)]))

;; ---------------------------------------------------------------------------
;; local assignment

(define (assign-local! lf id op ty loc)
  (define locs (hash-ref (lfunc-env lf) id #f))
  (unless locs
    (predicate-fail 'rt-lower (format "local ~a missing from storage plan" id)))
  (cond
    [(eq? (local-loc-kind locs) 'vreg)
     (emit! lf (lir-mov (lir-vreg (local-loc-id locs)) op loc))]
    [(aggregate-type? ty)
     (emit! lf (lir-copy-bytes (lir-slot-op (local-loc-id locs)) op
                               (type-size* (lfunc-info lf) ty) loc))]
    [else
     (emit! lf (lir-store ty op (lir-slot-op (local-loc-id locs)) 0 loc))]))

;; ---------------------------------------------------------------------------
;; expression lowering

(define (lower-expr lf e)
  (cond
    [(rt-int? e)
     (define dst (new-vreg-op! lf (rt-int-type e)))
     (emit! lf (lir-const dst (rt-int-value e) (rt-int-loc e)))
     (values dst (rt-int-type e))]
    [(rt-bool? e)
     (define dst (new-vreg-op! lf 'bool))
     (emit! lf (lir-const dst (if (rt-bool-value e) 1 0) (rt-bool-loc e)))
     (values dst 'bool)]
    [(rt-void? e) (values #f 'void)]
    [(rt-var? e)
     (define ref (rt-var-ref e))
     (if (exact-integer? ref)
         (let ([loc (hash-ref (lfunc-env lf) ref #f)])
           (unless loc (predicate-fail 'rt-lower "unbound local variable read"))
           (if (eq? (local-loc-kind loc) 'vreg)
               (values (lir-vreg (local-loc-id loc)) (local-loc-type loc))
               (let ([ty (local-loc-type loc)]
                     [addr (lir-slot-op (local-loc-id loc))])
                 (if (aggregate-type? ty)
                     (let ([tmp (alloc-temp-slot-op! lf ty 'temp "agg-var" (rt-var-loc e))])
                       (emit! lf (lir-copy-bytes tmp addr
                                                 (type-size* (lfunc-info lf) ty)
                                                 (rt-var-loc e)))
                       (values tmp ty))
                     (let ([dst (new-vreg-op! lf ty)])
                       (emit! lf (lir-load ty dst addr 0 (rt-var-loc e)))
                       (values dst ty))))))
         (let ([gi (hash-ref (decl-info-globals (lfunc-info lf)) ref #f)])
           (unless gi (predicate-fail 'rt-lower "unbound global variable read"))
           (define ty (global-info-type gi))
           (if (aggregate-type? ty)
               (let ([tmp (alloc-temp-slot-op! lf ty 'temp "agg-gvar" (rt-var-loc e))])
                 (emit! lf (lir-copy-bytes tmp (lir-global-op (global-info-label gi))
                                           (type-size* (lfunc-info lf) ty)
                                           (rt-var-loc e)))
                 (values tmp ty))
               (let ([dst (new-vreg-op! lf ty)])
                 (emit! lf (lir-global-load dst (global-info-label gi) ty
                                            (rt-var-loc e)))
                 (values dst ty)))))]
    [(rt-define-var? e)
     (define init0 (rt-define-var-init e))
     (cond
       [(not init0) (values #f 'void)]
       [else
        (define-values (rhs rty) (lower-expr lf init0))
        (if (eq? rty 'never)
            (values #f 'never)
            (begin
              (assign-local! lf (rt-define-var-id e) rhs (rt-define-var-type e)
                             (rt-define-var-loc e))
              (values #f 'void)))])]
    [(rt-set? e)
     (define-values (rhs rty) (lower-expr lf (rt-set-rhs e)))
     (if (eq? rty 'never)
         (values #f 'never)
         (begin
           (lower-write-place! lf (rt-set-place e) rhs (rt-set-place-type e)
                               (rt-set-loc e))
           (values #f 'void)))]
    [(rt-if? e) (lower-if lf e)]
    [(rt-when? e) (lower-when lf e)]
    [(rt-while? e) (lower-while lf e)]
    [(rt-block? e) (lower-block lf e)]
    [(rt-let? e) (lower-let lf e)]
    [(rt-return? e) (lower-return lf e)]
    [(rt-call? e) (lower-call lf e)]
    [(rt-call-ptr? e) (lower-call-ptr lf e)]
    [(rt-lambda-ptr-ref? e)
     (define ty (rt-lambda-ptr-ref-type e))
     (define fid (rt-lambda-ptr-ref-function-id e))
     (define fi (hash-ref (decl-info-funcs (lfunc-info lf)) fid #f))
     (unless fi
       (predicate-fail 'rt-lower "lambda-ptr-ref target function not found"))
     (define dst (new-vreg-op! lf ty))
     (emit! lf (lir-addr-of dst (lir-code-ref (func-info-label fi))
                            (rt-lambda-ptr-ref-loc e)))
     (values dst ty)]
    [(rt-prim? e) (lower-prim lf e)]
    [(rt-read? e)
     (lower-read-place lf (rt-read-place e) (rt-read-type e) (rt-read-loc e))]
    [(rt-addr-of? e)
     (define-values (loc ty) (lower-place lf (rt-addr-of-place e)))
     (define pty (ptr-type ty))
     (cond
       [(place-addr? loc)
        (define op (place-addr-operand loc))
        (values (materialize-address! lf op (rt-addr-of-loc e) pty) pty)]
       [else
        ;; Storage planning must keep address-taken scalars in slots; a
        ;; vreg-backed place has no addressable storage.
        (predicate-fail 'rt-lower
                        "addr-of on vreg-backed place (storage plan bug)")])]
    [(rt-make? e) (lower-make lf e)]
    [(rt-zero? e)
     (define ty (rt-zero-type e))
     (define tmp (alloc-temp-slot-op! lf ty 'temp "zero" (rt-zero-loc e)))
     (emit! lf (lir-zero-bytes tmp (type-size* (lfunc-info lf) ty)
                               (rt-zero-loc e)))
     (values tmp ty)]
    [(rt-array-of? e) (lower-array-of lf e)]
    [(rt-asm? e) (lower-asm lf e)]
    [else (predicate-fail 'rt-lower (format "unsupported typed expression: ~a" e))]))

;; ---------------------------------------------------------------------------
;; let / if / when / while / return

(define (lower-let lf e)
  (let loop ([i 0])
    (define bs (rt-let-bindings e))
    (cond
      [(= i (vector-length bs))
       (lower-expr lf (rt-let-body e))]
      [else
       (define b (vector-ref bs i))
       (define-values (op ty) (lower-expr lf (rt-let-binding-init b)))
       (if (eq? ty 'never)
           (values #f 'never)
           (begin
             (assign-local! lf (rt-let-binding-id b) op (rt-let-binding-type b)
                            (rt-let-binding-loc b))
             (loop (add1 i))))])))

(define (lower-if lf e)
  (define test-e (rt-if-test e))
  (define then-e (rt-if-then e))
  (define else-e (rt-if-else e))
  (define res-ty (rt-if-type e))
  (cond
    [(rt-bool? test-e)
     (if (rt-bool-value test-e)
         (lower-expr lf then-e)
         (lower-expr lf else-e))]
    [else
     (define loc (rt-if-loc e))
     (define-values (test-op test-ty) (lower-expr lf test-e))
     (cond
       [(eq? test-ty 'never) (values #f 'never)]
       [else
        (define then-l (fresh-block-label! lf))
        (define else-l (fresh-block-label! lf))
        (define join-l (fresh-block-label! lf))
        (terminate! lf (term-branch 'bne test-op (lir-imm 0) then-l else-l loc))
        ;; Allocate a shared result home when the if produces a value.
        (define want-result? (and (not (memq res-ty '(void never))) #t))
        (define result-op
          (cond
            [(not want-result?) #f]
            [(aggregate-type? res-ty)
             (alloc-temp-slot-op! lf res-ty 'temp "ifres" loc)]
            [else
             (new-vreg-op! lf res-ty)]))
        (define reachable-arms 0)
        (define (lower-arm label expr)
          (begin-block! lf label)
          (define-values (op ty) (lower-expr lf expr))
          (cond
            [(eq? ty 'never)
             (unless (term-set? lf)
               (terminate! lf (term-unreachable loc)))]
            [else
             (set! reachable-arms (add1 reachable-arms))
             (when want-result?
               (cond
                 [(aggregate-type? res-ty)
                  (emit! lf (lir-copy-bytes result-op op
                                            (type-size* (lfunc-info lf) res-ty)
                                            loc))]
                 [(not (equal? op result-op))
                  (emit! lf (lir-mov result-op op loc))]))
             (unless (term-set? lf)
               (terminate! lf (term-jump join-l loc)))]))
        (lower-arm then-l then-e)
        (lower-arm else-l else-e)
        (begin-block! lf join-l)
        (cond
          [(zero? reachable-arms)
           (terminate! lf (term-unreachable loc))
           (values #f 'never)]
          [else
           (values result-op res-ty)])])]))

(define (lower-when lf e)
  (define test-e (rt-when-test e))
  (define body-e (rt-when-body e))
  (define loc (rt-when-loc e))
  (cond
    [(rt-bool? test-e)
     (if (rt-bool-value test-e)
         (let-values ([(_op ty) (lower-expr lf body-e)])
           (if (eq? ty 'never) (values #f 'never) (values #f 'void)))
         (values #f 'void))]
    [else
     (define-values (test-op test-ty) (lower-expr lf test-e))
     (cond
       [(eq? test-ty 'never) (values #f 'never)]
       [else
        (define body-l (fresh-block-label! lf))
        (define join-l (fresh-block-label! lf))
        (terminate! lf (term-branch 'bne test-op (lir-imm 0) body-l join-l loc))
        (begin-block! lf body-l)
        (define-values (_op _bty) (lower-expr lf body-e))
        (unless (term-set? lf)
          (terminate! lf (term-jump join-l loc)))
        (begin-block! lf join-l)
        ;; `when` result is always void: the test may take the false path even
        ;; if the body itself never completes.
        (values #f 'void)])]))

(define (lower-while lf e)
  (define test-e (rt-while-test e))
  (define body-e (rt-while-body e))
  (define loc (rt-while-loc e))
  (cond
    [(and (rt-bool? test-e) (not (rt-bool-value test-e)))
     (values #f 'void)]
    [(and (rt-bool? test-e) (rt-bool-value test-e))
     (define head-l (fresh-block-label! lf))
     (define body-l (fresh-block-label! lf))
     (terminate! lf (term-jump head-l loc))
     (begin-block! lf head-l)
     (terminate! lf (term-jump body-l loc))
     (begin-block! lf body-l)
     (define-values (_op bty) (lower-expr lf body-e))
     (unless (term-set? lf)
       (terminate! lf (term-jump head-l loc)))
     (values #f 'never)]
    [else
     (define head-l (fresh-block-label! lf))
     (define body-l (fresh-block-label! lf))
     (define end-l (fresh-block-label! lf))
     (terminate! lf (term-jump head-l loc))
     (begin-block! lf head-l)
     (define-values (test-op test-ty) (lower-expr lf test-e))
     (cond
       [(eq? test-ty 'never)
        (unless (term-set? lf) (terminate! lf (term-unreachable loc)))
        (values #f 'never)]
       [else
        (terminate! lf (term-branch 'bne test-op (lir-imm 0) body-l end-l loc))
        (begin-block! lf body-l)
        (define-values (_op bty) (lower-expr lf body-e))
        (unless (term-set? lf)
          (terminate! lf (term-jump head-l loc)))
        (begin-block! lf end-l)
        (values #f 'void)])]))

(define (lower-return lf e)
  (define loc (rt-return-loc e))
  (define v (rt-return-value e))
  (cond
    [(not v)
     (unless (eq? (lfunc-ret-type lf) 'void)
       (predicate-fail 'rt-lower "non-void function uses (return)"))
     (terminate! lf (term-ret #f loc))
     (values #f 'never)]
    [else
     (define ret-ty (lfunc-ret-type lf))
     (when (eq? ret-ty 'void)
       (predicate-fail 'rt-lower "void function returns a value"))
     ;; The returned expression is a tail position: it may itself lower to a
     ;; ret or a tailcall terminator.
     (lower-tail lf v)
     (unless (term-set? lf)
       (finish-tail-value! lf #f 'never loc))
     (values #f 'never)]))

;; ---------------------------------------------------------------------------
;; call-arg lowering

(define (type-width-align lf ty)
  (values (type-size* (lfunc-info lf) ty)
          (type-align* (lfunc-info lf) ty)))

(define (lower-call-args lf args param-types loc)
  (define n (vector-length args))
  (let loop ([i 0] [rev '()])
    (cond
      [(= i n)
       (values (list->vector (reverse rev)) #t)]
      [else
       (define arg (vector-ref args i))
       (define pty (vector-ref param-types i))
       (define-values (op ty) (lower-expr lf arg))
       (cond
         [(eq? ty 'never) (values #f #f)]
         [else
          (define carg
            (if (aggregate-type? pty)
                (let-values ([(size align) (type-width-align lf pty)])
                  (lir-call-arg-aggregate
                   (materialize-address! lf op loc pty)
                   pty size align i))
                (let-values ([(width align) (type-width-align lf pty)])
                  (lir-call-arg-raw op pty width align i))))
          (loop (add1 i) (cons carg rev))])])))

(define (lower-call lf e)
  (define loc (rt-call-loc e))
  (define callee (rt-call-callee e))
  (define fi (hash-ref (decl-info-funcs (lfunc-info lf)) callee #f))
  (unless fi (predicate-fail 'rt-lower (format "unknown function call target: ~a" callee)))
  (define sig (func-info-sig fi))
  (define params (rt-signature-param-types sig))
  (define-values (args ok?) (lower-call-args lf (rt-call-args e) params loc))
  (if (not ok?)
      (values #f 'never)
      (let ([ret (rt-signature-ret sig)]
            [label (func-info-label fi)])
        (cond
          [(aggregate-type? ret)
           (define result-slot (alloc-temp-slot-op! lf ret 'temp "callret" loc))
           (define sret-op (materialize-address! lf result-slot loc ret))
           (emit! lf (lir-call #f label args sret-op loc))
           (values result-slot ret)]
          [(eq? ret 'void)
           (emit! lf (lir-call #f label args #f loc))
           (values #f 'void)]
          [(eq? ret 'never)
           (emit! lf (lir-call #f label args #f loc))
           (unless (term-set? lf)
             (terminate! lf (term-unreachable loc)))
           (values #f 'never)]
          [else
           (define dst (new-vreg-op! lf ret))
           (emit! lf (lir-call dst label args #f loc))
           (values dst ret)]))))

(define (lower-call-ptr-parts lf e)
  (define loc (rt-call-ptr-loc e))
  (define-values (target-op target-ty)
    (lower-expr lf (rt-call-ptr-target e)))
  (cond
    [(eq? target-ty 'never)
     (values #f #f #f #f loc #f)]
    [else
     (unless (lambda-ptr-type? target-ty)
       (predicate-fail 'rt-lower "lambda-ptr-call target is not lambda-ptr"))
     (define params (lambda-ptr-type-params target-ty))
     (define ret (lambda-ptr-type-ret target-ty))
     (define-values (args ok?)
       (lower-call-args lf (rt-call-ptr-args e) params loc))
     (if (not ok?)
         (values #f #f #f #f loc #f)
         (values target-op (rt-signature params ret) args ret loc #t))]))

(define (lower-call-ptr lf e)
  (define-values (target-op sig args ret loc ok?)
    (lower-call-ptr-parts lf e))
  (cond
    [(not ok?)
     (unless (term-set? lf) (terminate! lf (term-unreachable loc)))
     (values #f 'never)]
    [else
     (cond
       [(aggregate-type? ret)
        (define result-slot (alloc-temp-slot-op! lf ret 'temp "callret" loc))
        (define sret-op (materialize-address! lf result-slot loc ret))
        (emit! lf (lir-call-ptr #f target-op sig args sret-op loc))
        (values result-slot ret)]
       [(memq ret '(void never))
        (emit! lf (lir-call-ptr #f target-op sig args #f loc))
        (when (eq? ret 'never)
          (unless (term-set? lf)
            (terminate! lf (term-unreachable loc))))
        (values #f ret)]
       [else
        (define dst (new-vreg-op! lf ret))
        (emit! lf (lir-call-ptr dst target-op sig args #f loc))
        (values dst ret)])]))

;; ---------------------------------------------------------------------------
;; primitives

(define (lower-expr-operands lf operands loc)
  (define n (vector-length operands))
  (let loop ([i 0] [rev '()])
    (cond
      [(= i n)
       (values (reverse rev) #t)]
      [else
       (define o (vector-ref operands i))
       (unless (rt-expr-operand? o)
         (predicate-fail 'rt-lower "primitive expected expression operand"))
       (define-values (op ty) (lower-expr lf (rt-expr-operand-expr o)))
       (cond
         [(eq? ty 'never) (values #f #f)]
         [else (loop (add1 i) (cons (cons op ty) rev))])])))

(define (emit-binop! lf op type a b loc [result-type #f])
  (define dst (new-vreg-op! lf (or result-type type)))
  (emit! lf (lir-binop op type dst a b loc))
  dst)

(define (lower-fold-chain lf op type pairs loc result-type)
  ;; fold-left: ((a op b) op c) ...
  (define first-pair (car pairs))
  (let loop ([acc-op (car first-pair)]
             [rest (cdr pairs)])
    (cond
      [(null? rest) acc-op]
      [else
       (define p (car rest))
       (define dst (emit-binop! lf op type acc-op (car p) loc result-type))
       (loop dst (cdr rest))])))

(define (lower-prim lf e)
  (define op (rt-prim-op e))
  (define ty (rt-prim-type e))
  (define operands (rt-prim-operands e))
  (define loc (rt-prim-loc e))
  (cond
    [(memq op '(+ - * / rem band bor bxor))
     (when (memq op '(/ rem))
       (for ([o (in-vector operands 1)]
             #:when (and (rt-expr-operand? o)
                         (let ([x (rt-expr-operand-expr o)])
                           (and (rt-int? x) (zero? (rt-int-value x))))))
         (parse-error 'rt-lower
                      (format "constant ~a by zero" op)
                      loc)))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (values (lower-fold-chain lf op (cdr (car pairs)) pairs loc #f)
                 (cdr (car pairs))))]
    [(memq op '(neg bnot))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let* ([p (car pairs)] [t (cdr p)]
                [dst (new-vreg-op! lf t)])
           (emit! lf (lir-unop op t dst (car p) loc))
           (values dst t)))]
    [(memq op '(shl shr sar))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let* ([p0 (car pairs)] [p1 (cadr pairs)] [t (cdr p0)]
                [dst (new-vreg-op! lf t)])
           (emit! lf (lir-binop op t dst (car p0) (car p1) loc))
           (values dst t)))]
    [(memq op '(= !=))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let* ([t (cdr (car pairs))]
                [cmp-op (if (eq? op '=) '= '!=)])
           (if (eq? op '=)
               (let loop ([rest pairs] [acc #f])
                 (if (null? (cdr rest))
                     (if acc (values acc 'bool)
                         ;; single operand trivially true
                         (values (emit-const-int! lf 1 loc) 'bool))
                     (let* ([p0 (car rest)] [p1 (cadr rest)]
                            [cmp (emit-binop! lf '= t (car p0) (car p1) loc 'bool)])
                       (loop (cdr rest)
                             (if acc
                                 (emit-binop! lf 'land 'bool acc cmp loc 'bool)
                                 cmp)))))
               (let* ([p0 (car pairs)] [p1 (cadr pairs)]
                      [cmp (emit-binop! lf '!= t (car p0) (car p1) loc 'bool)])
                 (values cmp 'bool)))))]
    [(memq op '(< <= > >=))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let* ([t (cdr (car pairs))])
           (let loop ([rest pairs] [acc #f])
             (if (null? (cdr rest))
                 (if acc (values acc 'bool)
                     (values (emit-const-int! lf 1 loc) 'bool))
                 (let* ([p0 (car rest)] [p1 (cadr rest)]
                        [cmp (emit-binop! lf op t (car p0) (car p1) loc 'bool)])
                   (loop (cdr rest)
                         (if acc
                             (emit-binop! lf 'land 'bool acc cmp loc 'bool)
                             cmp)))))))]
    [(memq op '(land lor))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (values (lower-fold-chain lf op 'bool pairs loc 'bool) 'bool))]
    [(eq? op 'lnot)
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let ([dst (new-vreg-op! lf 'bool)])
           (emit! lf (lir-unop 'lnot 'bool dst (car (car pairs)) loc))
           (values dst 'bool)))]
    [(eq? op 'ptr-null)
     (define dst (new-vreg-op! lf 'addr))
     (emit! lf (lir-const dst 0 loc))
     (values dst 'addr)]
    [(eq? op 'ptr-null?)
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (values (emit-binop! lf '= 'b64 (car (car pairs)) (lir-imm 0) loc 'bool)
                 'bool))]
    [(memq op '(ptr-add ptr-sub))
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (let* ([p0 (car pairs)] [p1 (cadr pairs)]
                [dst (emit-binop! lf (if (eq? op 'ptr-add) '+ '-) 'b64
                                  (car p0) (car p1) loc #f)])
           (values dst (cdr p0))))]
    [(eq? op 'ptr-diff)
     (define-values (pairs ok?) (lower-expr-operands lf operands loc))
     (if (not ok?)
         (values #f 'never)
         (values (emit-binop! lf '- 'b64 (car (car pairs)) (car (cadr pairs))
                              loc 's64)
                 's64))]
    [(memq op '(truncate zext sext bitcast))
     (define target (rt-type-operand-type (vector-ref operands 0)))
     (define src-op (vector-ref operands 1))
     (define-values (v ty) (lower-expr lf (rt-expr-operand-expr src-op)))
     (cond
       [(eq? ty 'never) (values #f 'never)]
       [else
        (define dst (new-vreg-op! lf target))
        (emit! lf (lir-cast op ty target dst v loc))
        (values dst target)])]
    [(memq op '(sizeof alignof))
     (define target (rt-type-operand-type (vector-ref operands 0)))
     (define val (cond
                   [(eq? op 'sizeof) (type-size* (lfunc-info lf) target)]
                   [else (type-align* (lfunc-info lf) target)]))
     (values (emit-const-int! lf val loc) 'b64)]
    [(eq? op 'array-bytes)
     (define target (rt-type-operand-type (vector-ref operands 0)))
     (values (emit-const-int! lf (type-size* (lfunc-info lf) target) loc) 'b64)]
    [(eq? op 'offsetof)
     (define fop (vector-ref operands 0))
     (define owner (rt-field-operand-owner-type fop))
     (define fid (rt-field-operand-field-id fop))
     (define tid (struct-type-id owner))
     (define sd (hash-ref (decl-info-structs (lfunc-info lf)) tid #f))
     (unless sd (predicate-fail 'rt-lower "offsetof unknown struct"))
     (define fd (for/first ([f (in-vector (struct-decl-fields sd))]
                            #:when (field-id=? (field-decl-id f) fid))
                  f))
     (unless fd (predicate-fail 'rt-lower "offsetof unknown field"))
     (values (emit-const-int! lf (field-decl-offset fd) loc) 'b64)]
    [(memq op '(load store))
     (define ty0 (rt-type-operand-type (vector-ref operands 0)))
     (define-values (ptr-op pty)
       (lower-expr lf (rt-expr-operand-expr (vector-ref operands 1))))
     (cond
       [(eq? pty 'never) (values #f 'never)]
       [else
        (define-values (off-op off-ty)
          (lower-expr lf (rt-expr-operand-expr (vector-ref operands 2))))
        (cond
          [(eq? off-ty 'never) (values #f 'never)]
          [else
           (define (addr-and-off!)
             (if (lir-imm? off-op)
                 (values ptr-op (lir-imm-value off-op))
                 (values (emit-binop! lf '+ 'b64 ptr-op off-op loc 'b64) 0)))
           (if (eq? op 'load)
               (let-values ([(addr off) (addr-and-off!)])
                 (define dst (new-vreg-op! lf ty0))
                 (emit! lf (lir-load ty0 dst addr off loc))
                 (values dst ty0))
               (let-values ([(val-op val-ty)
                             (lower-expr lf (rt-expr-operand-expr (vector-ref operands 3)))])
                 (cond
                   [(eq? val-ty 'never) (values #f 'never)]
                   [else
                    (let-values ([(addr off) (addr-and-off!)])
                      (emit! lf (lir-store ty0 val-op addr off loc))
                      (values #f 'void))])))])])]
    [else
     (predicate-fail 'rt-lower (format "unsupported primitive: ~a" op))]))

;; ---------------------------------------------------------------------------
;; aggregates

(define (struct-decl-for lf tid)
  (or (hash-ref (decl-info-structs (lfunc-info lf)) tid #f)
      (predicate-fail 'rt-lower "unknown struct type")))

(define (write-aggregate-field! lf slot-op offset ty op loc)
  (if (aggregate-type? ty)
      (let ([dst (addr-at-offset! lf slot-op offset loc)])
        (emit! lf (lir-copy-bytes dst op
                                  (type-size* (lfunc-info lf) ty) loc)))
      (emit! lf (lir-store ty op slot-op offset loc))))

(define (write-make-fields! lf sd tmp fields i)
  (cond
    [(= i (vector-length fields)) #t]
    [else
     (define fi (vector-ref fields i))
     (define-values (op fty) (lower-expr lf (rt-field-init-expr fi)))
     (cond
       [(eq? fty 'never) #f]
       [else
        (define fd (for/first ([f (in-vector (struct-decl-fields sd))]
                               #:when (field-id=? (field-decl-id f)
                                                 (rt-field-init-field-id fi)))
                     f))
        (unless fd (predicate-fail 'rt-lower "make: unknown field id"))
        (write-aggregate-field! lf tmp (field-decl-offset fd)
                                (field-decl-type fd) op
                                (rt-field-init-loc fi))
        (write-make-fields! lf sd tmp fields (add1 i))])]))

(define (lower-make lf e)
  (define tid (rt-make-type-id e))
  (define sd (struct-decl-for lf tid))
  (define ty (rt-make-type e))
  (define loc (rt-make-loc e))
  (define tmp (alloc-temp-slot-op! lf ty 'temp "make" loc))
  (define-values (size align) (type-size-align ty (layout-lookup (lfunc-info lf))))
  (emit! lf (lir-zero-bytes tmp size loc))
  (if (write-make-fields! lf sd tmp (rt-make-fields e) 0)
      (values tmp ty)
      (values #f 'never)))

(define (write-array-elems! lf elem-size tmp elems i loc)
  (cond
    [(= i (vector-length elems)) #t]
    [else
     (define-values (op ety*) (lower-expr lf (vector-ref elems i)))
     (cond
       [(eq? ety* 'never) #f]
       [else
        (write-aggregate-field! lf tmp (* i elem-size) ety* op loc)
        (write-array-elems! lf elem-size tmp elems (add1 i) loc)])]))

(define (lower-array-of lf e)
  (define ety (rt-array-of-elem-type e))
  (define ty (rt-array-of-type e))
  (define elems (rt-array-of-elems e))
  (define loc (rt-array-of-loc e))
  (define tmp (alloc-temp-slot-op! lf ty 'temp "array" loc))
  (define-values (size align) (type-size-align ty (layout-lookup (lfunc-info lf))))
  (define elem-size (type-size* (lfunc-info lf) ety))
  (emit! lf (lir-zero-bytes tmp size loc))
  (if (write-array-elems! lf elem-size tmp elems 0 loc)
      (values tmp ty)
      (values #f 'never)))

;; ---------------------------------------------------------------------------
;; inline asm

(define (lower-asm lf e)
  (define loc (rt-asm-loc e))
  (define bindings (rt-asm-bindings e))
  (define temp-vreg (make-hash))
  (define bindings-rev '())
  (define result-vreg #f)
  (define result-ty 'void)
  (define pre-instrs '())
  (define post-instrs '())
  (define (binding-vreg! b)
    (cond
      [(rt-asm-temp? b)
       (define v (new-vreg-op! lf (rt-asm-temp-type b)))
       (hash-set! temp-vreg (rt-asm-temp-asm-name b) v)
       (values v (rt-asm-temp-type b) #f)]
      [else
       (define ref
         (cond [(rt-asm-in? b) (rt-asm-in-ref b)]
               [(rt-asm-out? b) (rt-asm-out-ref b)]
               [else (rt-asm-inout-ref b)]))
       (define ty
         (cond [(rt-asm-in? b) (rt-asm-in-type b)]
               [(rt-asm-out? b) (rt-asm-out-type b)]
               [else (rt-asm-inout-type b)]))
       (cond
         [(exact-integer? ref)
          (define lc (hash-ref (lfunc-env lf) ref #f))
          (unless (and lc (eq? (local-loc-kind lc) 'vreg))
            (predicate-fail 'rt-lower "asm binding must be vreg-backed local"))
          (values (lir-vreg (local-loc-id lc)) ty #f)]
         [else
          ;; global binding: temp vreg + explicit load/store around asm
          (define gi (hash-ref (decl-info-globals (lfunc-info lf)) ref #f))
          (unless gi (predicate-fail 'rt-lower "asm binding unknown global"))
          (define v (new-vreg-op! lf (global-info-type gi)))
          (values v (global-info-type gi) gi)])]))
  ;; Pass 1: allocate bindings and collect global pre/post load/store
  (for ([b (in-vector bindings)])
    (define-values (v ty gi) (binding-vreg! b))
    ;; Determine direction
    (define in? (or (rt-asm-in? b) (rt-asm-inout? b)))
    (define out? (or (rt-asm-out? b) (rt-asm-inout? b)))
    (when (and gi in?)
      (set! pre-instrs
            (append pre-instrs
                    (list (lir-global-load v (global-info-label gi)
                                           (global-info-type gi) loc)))))
    (when (and gi out?)
      (set! post-instrs
            (append post-instrs
                    (list (lir-global-store (global-info-label gi) v
                                            (global-info-type gi) loc)))))
    (define asm-name
      (cond [(rt-asm-in? b) (rt-asm-in-asm-name b)]
            [(rt-asm-out? b) (rt-asm-out-asm-name b)]
            [(rt-asm-inout? b) (rt-asm-inout-asm-name b)]
            [else (rt-asm-temp-asm-name b)]))
    (define lb
      (cond
        [(rt-asm-in? b) (lir-asm-in v asm-name ty)]
        [(rt-asm-out? b) (lir-asm-out v asm-name ty)]
        [(rt-asm-inout? b) (lir-asm-inout v asm-name ty)]
        [else (lir-asm-temp v asm-name ty)]))
    (set! bindings-rev (cons lb bindings-rev))
    (when (and (not (rt-asm-in? b)) (not (rt-asm-temp? b)) (not result-vreg))
      (set! result-vreg v)
      (set! result-ty ty)))
  ;; Pre asm global loads
  (for ([ins (in-list pre-instrs)]) (emit! lf ins))
  ;; Fixed regs: map temp asm-name -> vreg
  (define fixed-vec
    (for/vector ([fr (in-vector (rt-asm-fixed-regs e))])
      (define nm (rt-asm-fixed-reg-asm-name fr))
      (define v (hash-ref temp-vreg nm #f))
      (unless v (predicate-fail 'rt-lower "fixed-reg refers to unknown temp"))
      (lir-asm-fixed v (rt-asm-fixed-reg-preg fr))))
  (define instr-vec
    (for/vector ([ins (in-vector (rt-asm-instrs e))])
      (lir-asm-instr (rt-asm-instr-op ins)
                     (rt-asm-instr-operands ins)
                     (rt-asm-instr-loc ins))))
  (define desc
    (lir-asm-descriptor (list->vector (reverse bindings-rev))
                        fixed-vec
                        (rt-asm-effects e)
                        instr-vec))
  (emit! lf (lir-asm desc loc))
  ;; Post asm global stores
  (for ([ins (in-list post-instrs)]) (emit! lf ins))
  (values result-vreg result-ty))

;; ---------------------------------------------------------------------------
;; function / program lowering

(define (rewrite-terminator-labels term remap)
  (define (map-label lbl)
    (or (hash-ref remap lbl #f) lbl))
  (cond
    [(term-jump? term)
     (term-jump (map-label (term-jump-target term)) (term-jump-loc term))]
    [(term-branch? term)
     (term-branch (term-branch-op term)
                  (term-branch-a term) (term-branch-b term)
                  (map-label (term-branch-true-label term))
                  (map-label (term-branch-false-label term))
                  (term-branch-loc term))]
    [else term]))

;; Prune blocks not reachable from the first (entry) block, then renumber
;; reachable block labels deterministically: entry, b0, b1, ...
(define (prune-and-renumber-blocks blocks)
  (cond
    [(zero? (vector-length blocks)) blocks]
    [else
     (define label->block (make-hash))
     (for ([b (in-vector blocks)])
       (hash-set! label->block (lir-block-label b) b))
     (define visited (make-hash))
     (define entry-label (lir-block-label (vector-ref blocks 0)))
     (let walk ([lbl entry-label])
       (unless (hash-has-key? visited lbl)
         (hash-set! visited lbl #t)
         (define b (hash-ref label->block lbl))
         (for ([s (in-list (terminator-successors (lir-block-term b)))])
           (walk s))))
     (define kept
       (for/vector ([b (in-vector blocks)]
                    #:when (hash-has-key? visited (lir-block-label b)))
         b))
     (define remap (make-hash))
     (for ([b (in-vector kept)] [i (in-naturals)])
       (define new-lbl
         (if (= i 0)
             'entry
             (string->symbol (format "b~a" (sub1 i)))))
       (hash-set! remap (lir-block-label b) new-lbl))
     (for/vector ([b (in-vector kept)] [i (in-naturals)])
       (define new-lbl (hash-ref remap (lir-block-label b)))
       (lir-block new-lbl
                  (lir-block-instrs b)
                  (rewrite-terminator-labels (lir-block-term b) remap)))]))

(define (lfunc->blocks lf loc)
  (prune-and-renumber-blocks
   (for/vector ([lbl (in-list (reverse (lfunc-order-rev lf)))])
     (define mb (hash-ref (lfunc-blocks lf) lbl))
     (lir-block lbl
                (list->vector (reverse (mblock-instrs mb)))
                (or (mblock-term mb) (term-unreachable loc))))))

;; ---------------------------------------------------------------------------
;; unused-plan-vreg compaction
;;
;; Storage plans allocate a vreg for every scalar local, including locals in
;; unreachable code (after return/never) or block defines without an executed
;; initializer.  After lowering/pruning, compact the vregs that actually occur
;; in reachable blocks to dense 0..n-1 IDs.  This keeps verify's "every vreg is
;; defined" invariant for valid programs without inventing definitions for
;; genuinely read-but-uninitialized locals.

(define (remap-vreg-o o mapping)
  (if (lir-vreg? o)
      (lir-vreg (hash-ref mapping (lir-vreg-id o)
                          (lambda ()
                            (rt-error 'rt-lower
                                      (format "unmapped vreg ~a during compaction"
                                              (lir-vreg-id o))
                                      (origin 'rt-lower 'compaction #f)))))
      o))

(define (remap-vreg-o/opt o mapping)
  (and o (remap-vreg-o o mapping)))

(define (remap-call-arg-lower a mapping)
  (cond
    [(lir-call-arg-raw? a)
     (lir-call-arg-raw (remap-vreg-o (lir-call-arg-raw-operand a) mapping)
                       (lir-call-arg-raw-type a)
                       (lir-call-arg-raw-width a)
                       (lir-call-arg-raw-align a)
                       (lir-call-arg-raw-index a))]
    [(lir-call-arg-aggregate? a)
     (lir-call-arg-aggregate
      (remap-vreg-o (lir-call-arg-aggregate-addr-operand a) mapping)
      (lir-call-arg-aggregate-type a)
      (lir-call-arg-aggregate-size a)
      (lir-call-arg-aggregate-align a)
      (lir-call-arg-aggregate-index a))]
    [else a]))

(define (remap-asm-desc-lower desc mapping)
  (define binds
    (for/vector ([b (in-vector (lir-asm-descriptor-bindings desc))])
      (cond
        [(lir-asm-in? b)
         (lir-asm-in (remap-vreg-o (lir-asm-in-vreg b) mapping)
                     (lir-asm-in-asm-name b) (lir-asm-in-type b))]
        [(lir-asm-out? b)
         (lir-asm-out (remap-vreg-o (lir-asm-out-vreg b) mapping)
                      (lir-asm-out-asm-name b) (lir-asm-out-type b))]
        [(lir-asm-inout? b)
         (lir-asm-inout (remap-vreg-o (lir-asm-inout-vreg b) mapping)
                        (lir-asm-inout-asm-name b) (lir-asm-inout-type b))]
        [(lir-asm-temp? b)
         (lir-asm-temp (remap-vreg-o (lir-asm-temp-vreg b) mapping)
                       (lir-asm-temp-asm-name b) (lir-asm-temp-type b))]
        [else b])))
  (define fixed
    (for/vector ([fr (in-vector (lir-asm-descriptor-fixed desc))])
      (lir-asm-fixed (remap-vreg-o (lir-asm-fixed-vreg fr) mapping)
                     (lir-asm-fixed-preg fr))))
  (lir-asm-descriptor binds fixed
                      (lir-asm-descriptor-effects desc)
                      (lir-asm-descriptor-instrs desc)))

(define (remap-lir-instr-lower inst mapping)
  (cond
    [(lir-param? inst)
     (lir-param (remap-vreg-o (lir-param-dst inst) mapping)
                (lir-param-index inst) (lir-param-loc inst))]
    [(lir-const? inst)
     (lir-const (remap-vreg-o (lir-const-dst inst) mapping)
                (lir-const-value inst) (lir-const-loc inst))]
    [(lir-mov? inst)
     (lir-mov (remap-vreg-o (lir-mov-dst inst) mapping)
              (remap-vreg-o (lir-mov-src inst) mapping)
              (lir-mov-loc inst))]
    [(lir-unop? inst)
     (lir-unop (lir-unop-op inst) (lir-unop-type inst)
               (remap-vreg-o (lir-unop-dst inst) mapping)
               (remap-vreg-o (lir-unop-src inst) mapping)
               (lir-unop-loc inst))]
    [(lir-binop? inst)
     (lir-binop (lir-binop-op inst) (lir-binop-type inst)
                (remap-vreg-o (lir-binop-dst inst) mapping)
                (remap-vreg-o (lir-binop-a inst) mapping)
                (remap-vreg-o (lir-binop-b inst) mapping)
                (lir-binop-loc inst))]
    [(lir-cast? inst)
     (lir-cast (lir-cast-op inst) (lir-cast-src-type inst)
               (lir-cast-dst-type inst)
               (remap-vreg-o (lir-cast-dst inst) mapping)
               (remap-vreg-o (lir-cast-src inst) mapping)
               (lir-cast-loc inst))]
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (remap-vreg-o (lir-load-dst inst) mapping)
               (remap-vreg-o (lir-load-addr inst) mapping)
               (lir-load-offset inst) (lir-load-loc inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (remap-vreg-o (lir-store-value inst) mapping)
                (remap-vreg-o (lir-store-addr inst) mapping)
                (lir-store-offset inst) (lir-store-loc inst))]
    [(lir-global-load? inst)
     (lir-global-load (remap-vreg-o (lir-global-load-dst inst) mapping)
                      (lir-global-load-global inst)
                      (lir-global-load-type inst)
                      (lir-global-load-loc inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-global inst)
                       (remap-vreg-o (lir-global-store-value inst) mapping)
                       (lir-global-store-type inst)
                       (lir-global-store-loc inst))]
    [(lir-addr-of? inst)
     (lir-addr-of (remap-vreg-o (lir-addr-of-dst inst) mapping)
                  (remap-vreg-o (lir-addr-of-target inst) mapping)
                  (lir-addr-of-loc inst))]
    [(lir-copy-bytes? inst)
     (lir-copy-bytes (remap-vreg-o (lir-copy-bytes-dst-addr inst) mapping)
                     (remap-vreg-o (lir-copy-bytes-src-addr inst) mapping)
                     (lir-copy-bytes-size inst)
                     (lir-copy-bytes-loc inst))]
    [(lir-zero-bytes? inst)
     (lir-zero-bytes (remap-vreg-o (lir-zero-bytes-dst-addr inst) mapping)
                     (lir-zero-bytes-size inst)
                     (lir-zero-bytes-loc inst))]
    [(lir-call? inst)
     (lir-call (remap-vreg-o/opt (lir-call-dst inst) mapping)
               (lir-call-callee inst)
               (for/vector ([a (in-vector (lir-call-args inst))])
                 (remap-call-arg-lower a mapping))
               (remap-vreg-o/opt (lir-call-sret inst) mapping)
               (lir-call-loc inst))]
    [(lir-call-ptr? inst)
     (lir-call-ptr (remap-vreg-o/opt (lir-call-ptr-dst inst) mapping)
                   (remap-vreg-o (lir-call-ptr-target inst) mapping)
                   (lir-call-ptr-sig inst)
                   (for/vector ([a (in-vector (lir-call-ptr-args inst))])
                     (remap-call-arg-lower a mapping))
                   (remap-vreg-o/opt (lir-call-ptr-sret inst) mapping)
                   (lir-call-ptr-loc inst))]
    [(lir-asm? inst)
     (lir-asm (remap-asm-desc-lower (lir-asm-desc inst) mapping)
              (lir-asm-loc inst))]
    [else inst]))

(define (remap-lir-term-lower term mapping)
  (cond
    [(term-branch? term)
     (term-branch (term-branch-op term)
                  (remap-vreg-o (term-branch-a term) mapping)
                  (remap-vreg-o (term-branch-b term) mapping)
                  (term-branch-true-label term)
                  (term-branch-false-label term)
                  (term-branch-loc term))]
    [(term-ret? term)
     (term-ret (remap-vreg-o/opt (term-ret-value term) mapping)
               (term-ret-loc term))]
    [(term-tailcall? term)
     (term-tailcall (term-tailcall-callee term)
                    (for/vector ([a (in-vector (term-tailcall-args term))])
                      (remap-call-arg-lower a mapping))
                    (remap-vreg-o/opt (term-tailcall-sret term) mapping)
                    (term-tailcall-loc term))]
    [(term-tailcall-ptr? term)
     (term-tailcall-ptr (remap-vreg-o (term-tailcall-ptr-target term) mapping)
                        (term-tailcall-ptr-sig term)
                        (for/vector
                         ([a (in-vector (term-tailcall-ptr-args term))])
                          (remap-call-arg-lower a mapping))
                        (remap-vreg-o/opt (term-tailcall-ptr-sret term) mapping)
                        (term-tailcall-ptr-loc term))]
    [else term]))

(define (compact-vregs blocks)
  (define used (make-hash))
  (for ([b (in-vector blocks)])
    (for ([inst (in-vector (lir-block-instrs b))])
      (define info (analyze-instr inst))
      (for ([v (in-list (inst-info-all-vregs info))])
        (hash-set! used v #t)))
    (define tinfo (analyze-term (lir-block-term b)))
    (for ([v (in-list (inst-info-all-vregs tinfo))])
      (hash-set! used v #t)))
  (define old-ids (sort (hash-keys used) <))
  (define mapping (make-hash))
  (for ([id (in-list old-ids)] [i (in-naturals)])
    (hash-set! mapping id i))
  (define new-blocks
    (for/vector ([b (in-vector blocks)])
      (lir-block (lir-block-label b)
                 (for/vector ([inst (in-vector (lir-block-instrs b))])
                   (remap-lir-instr-lower inst mapping))
                 (remap-lir-term-lower (lir-block-term b) mapping))))
  (values new-blocks (length old-ids)))

(define (lower-one-function info f plan name)
  (define body (rt-function-body f))
  (define ret (rt-function-ret f))
  (define params (rt-function-params f))
  (define loc (rt-function-loc f))
  (define lf (new-lfunc info name (vector-length params) ret
                       (storage-plan-function-sret? plan) plan #t loc))
  (lower-tail lf body)
  (unless (term-set? lf)
    (terminate! lf (term-unreachable loc)))
  (define raw-blocks (lfunc->blocks lf loc))
  (define-values (blocks nvregs) (compact-vregs raw-blocks))
  (lir-function name
                (vector-length params)
                ret
                nvregs
                (list->vector (reverse (lfunc-slots-rev lf)))
                (storage-plan-function-sret? plan)
                blocks
                loc))

(define (int->little-endian-bytes value size)
  (for/list ([i (in-range size)])
    (bitwise-and (arithmetic-shift value (- (* 8 i))) #xFF)))

(define (splice-bytes! dst offset src)
  (bytes-copy! dst offset src)
  dst)

(define (global-const-bytes e ty info)
  ;; Return a deterministic little-endian byte image for a side-effect-free
  ;; constant initializer, or #f when runtime initialization is required.
  (define (const-bytes e t)
    (cond
      [(rt-int? e)
       (define size (type-size* info t))
       (define norm (rt-normalize-int t (rt-int-value e)))
       (list->bytes (int->little-endian-bytes norm size))]
      [(rt-bool? e)
       (if (rt-bool-value e) (bytes 1) (bytes 0))]
      [(rt-zero? e)
       (and (aggregate-type? t)
            (make-bytes (type-size* info t) 0))]
      [(rt-make? e)
       (define sd (hash-ref (decl-info-structs info) (rt-make-type-id e) #f))
       (and sd
            (let ([out (make-bytes (type-size* info t) 0)])
              (define ok?
                (for/and ([fi (in-vector (rt-make-fields e))])
                  (define fd
                    (for/first ([f (in-vector (struct-decl-fields sd))]
                                #:when (field-id=? (field-decl-id f)
                                                  (rt-field-init-field-id fi)))
                      f))
                  (and fd
                       (let ([bs (const-bytes (rt-field-init-expr fi)
                                              (field-decl-type fd))])
                         (and bs
                              (begin
                                (splice-bytes! out (field-decl-offset fd) bs)
                                #t))))))
              (and ok? out)))]
      [(rt-array-of? e)
       (define ety (array-type-elem e))
       (define count (array-type-count t))
       (define elems (rt-array-of-elems e))
       (and (= count (vector-length elems))
            (let* ([stride (type-size* info ety)]
                   [out (make-bytes (type-size* info t) 0)])
              (define ok?
                (for/and ([x (in-vector elems)] [i (in-naturals)])
                  (define bs (const-bytes x ety))
                  (and bs
                       (begin
                         (splice-bytes! out (* i stride) bs)
                         #t))))
              (and ok? out)))]
      [(rt-void? e) (bytes)]
      [else #f]))
  (const-bytes e ty))

(define (all-zero-bytes? bs)
  (for/and ([b (in-bytes bs)]) (zero? b)))

;; Classify globals in module-init/source order.  A constant may be
;; materialized into .data only while no earlier runtime initializer exists:
;; an earlier runtime init (or call inside it) may read a later global before
;; its source init point, so after the first runtime init all later globals must
;; remain runtime-initialized (bss + helper) to preserve observable order.
(define (classify-program-globals typed info)
  (define runtime-seen? #f)
  (define plans '()) ; list of (list module g lir-global helper?)
  (for ([m (in-vector (rt-program-modules typed))])
    (for ([g (in-vector (rt-module-globals m))])
      (define ty (rt-global-type g))
      (define-values (size align) (type-size-align ty (layout-lookup info)))
      (define ik (rt-global-init-kind g))
      (define init (rt-global-init g))
      (define const-bs (and init (global-const-bytes init ty info)))
      (define-values (section lik init0 helper?)
        (cond
          [(or (not init)
               (eq? ik init-kind-loader-zero)
               (and const-bs (all-zero-bytes? const-bs)))
           (values 'bss 'loader-zero 'zero #f)]
          [(and (not runtime-seen?) const-bs)
           (values 'data 'static-bytes
                   (cons 'bytes (for/list ([b (in-bytes const-bs)]) b))
                   #f)]
          [else
           (set! runtime-seen? #t)
           (values 'bss 'runtime-init 'runtime #t)]))
      (define gi (hash-ref (decl-info-globals info)
                           (rt-global-binding-id g) #f))
      (define label
        (if gi
            (global-info-label gi)
            (format "rt_global_~a" (binding-id->symbol (rt-global-binding-id g)))))
      (define lg (lir-global label ty size align section lik init0
                            (rt-global-loc g)))
      (set! plans (cons (list m g lg helper?) plans))))
  (reverse plans))

(define (build-global-vector typed info)
  (list->vector
   (for/list ([plan (in-list (classify-program-globals typed info))])
     (caddr plan))))

(define (synthetic-function id ret body loc)
  (rt-function id id id #() ret body loc))

(define (global-init-body g loc)
  ;; Evaluate the global init expression and write it to the global place.
  (define ty (rt-global-type g))
  (define init (rt-global-init g))
  (define bid (rt-global-binding-id g))
  (define name (rt-global-source-name g))
  (define place (rt-place-var bid name ty loc))
  (define set (rt-set place init ty loc))
  (rt-block (vector set (rt-void loc)) 'void loc))

(define (lower-module-init info module typed-module helper-labels loc)
  ;; Module init function calls per-global init helpers in source order.
  (define plan
    (storage-plan-function #f 0 'void #f #() #() #() '()))
  (define lf (new-lfunc info (rt-module-init-label typed-module) 0 'void #f plan #f loc))
  (for ([entry (in-list helper-labels)])
    (define lbl (car entry))
    (define hloc (cdr entry))
    (emit! lf (lir-call #f lbl #() #f hloc)))
  (terminate! lf (term-ret #f loc))
  (lir-function (rt-module-init-label typed-module)
                0 'void
                (lfunc-next-vreg lf)
                (list->vector (reverse (lfunc-slots-rev lf)))
                #f
                (lfunc->blocks lf loc)
                loc))

(define (lower-start info module-init-labels loc)
  (define plan (storage-plan-function #f 0 'void #f #() #() #() '()))
  (define entry-label (decl-info-entry-label info))
  (define entry-sig (decl-info-entry-sig info))
  (define entry-loc (or (decl-info-entry-loc info) loc))
  (define entry-ret (rt-signature-ret entry-sig))
  (define start-ret
    (cond
      [(aggregate-type? entry-ret) 'void]
      [(eq? entry-ret 'never) 'never]
      [else entry-ret]))
  (define lf (new-lfunc info "%rt-start" 0 start-ret #f plan #f entry-loc))
  (for ([entry (in-list module-init-labels)])
    (define lbl (car entry))
    (define mloc (cdr entry))
    (emit! lf (lir-call #f lbl #() #f mloc)))
  (cond
    [(eq? entry-ret 'void)
     (emit! lf (lir-call #f entry-label #() #f entry-loc))
     (terminate! lf (term-ret #f entry-loc))]
    [(aggregate-type? entry-ret)
     (define tmp (alloc-temp-slot-op! lf entry-ret 'temp "entryret" entry-loc))
     (define sret-op (materialize-address! lf tmp entry-loc entry-ret))
     (emit! lf (lir-call #f entry-label #() sret-op entry-loc))
     (terminate! lf (term-ret #f entry-loc))]
    [(eq? entry-ret 'never)
     (emit! lf (lir-call #f entry-label #() #f entry-loc))
     (terminate! lf (term-unreachable entry-loc))]
    [else
     (define dst (new-vreg-op! lf entry-ret))
     (emit! lf (lir-call dst entry-label #() #f entry-loc))
     (terminate! lf (term-ret dst entry-loc))])
  (lir-function "%rt-start"
                0 start-ret
                (lfunc-next-vreg lf)
                (list->vector (reverse (lfunc-slots-rev lf)))
                #f
                (lfunc->blocks lf entry-loc)
                entry-loc))

(define (lower-rt-program/impl typed declared storage)
  (define info (collect-decl-info declared))
  (define functions '())
  ;; module lookup declared by path
  (define declared-by-path (make-hash))
  (for ([dm (in-vector (declared-program-modules declared))])
    (hash-set! declared-by-path (module-path-key (declared-module-path dm)) dm))
  ;; 1. Lower original functions
  (for ([m (in-vector (rt-program-modules typed))])
    (for ([f (in-vector (rt-module-functions m))])
      (define plan (storage-plan-for storage (rt-function-id f)))
      (unless plan
        (predicate-fail 'rt-lower
                        (format "missing storage plan for function ~a"
                                (rt-function-source-name f))))
      (define fi (hash-ref (decl-info-funcs info) (rt-function-id f) #f))
      (unless fi
        (predicate-fail 'rt-lower
                        (format "missing declaration for function ~a"
                                (rt-function-source-name f))))
      (set! functions
            (cons (lower-one-function info f plan (func-info-label fi))
                  functions))))
  ;; 2. Lower per-global init helpers, module init funcs, %rt-start
  (define global-plans (classify-program-globals typed info))
  ;; Map global id -> helper-needed? from classification (preserves order).
  (define global-helper? (make-hash))
  (for ([plan (in-list global-plans)])
    (hash-set! global-helper? (rt-global-id (cadr plan)) (cadddr plan)))
  (define module-init-labels '())
  (for ([m (in-vector (rt-program-modules typed))])
    (define dm (hash-ref declared-by-path (module-path-key (rt-module-path m)) #f))
    (define gloc (and dm (declared-module-loc dm)))
    (define helper-labels '())
    (define idx 0)
    (for ([g (in-vector (rt-module-globals m))])
      (when (hash-ref global-helper? (rt-global-id g) #f)
        (define helper-label
          (format "~a__ginit_~a" (rt-module-init-label m) idx))
        (set! helper-labels (append helper-labels
                                    (list (cons helper-label (rt-global-loc g)))))
        (define loc (rt-global-loc g))
        (define f (synthetic-function (string->symbol helper-label) 'void
                                      (global-init-body g loc) loc))
        (define plan (compute-storage-plan-function f))
        (set! functions
              (cons (lower-one-function info f plan helper-label) functions)))
      (set! idx (add1 idx)))
    (define init-lbl (rt-module-init-label m))
    (set! module-init-labels
          (append module-init-labels (list (cons init-lbl gloc))))
    (set! functions
          (cons (lower-module-init info m m helper-labels gloc) functions)))
  (set! functions
        (cons (lower-start info module-init-labels
                           (or (decl-info-entry-loc info)
                               (and (pair? (declared-program-modules declared))
                                    (declared-module-loc
                                     (vector-ref (declared-program-modules declared) 0)))
                               (origin 'rt-lower 'start #f)))
              functions))
  ;; Functions were accumulated reverse order; keep deterministic reverse.
  (define globals
    (list->vector (for/list ([plan (in-list global-plans)]) (caddr plan))))
  (lir-program "%rt-start" (list->vector (reverse functions)) globals))

(define (lower-rt-program typed declared storage)
  (run-rt-pass (lambda () (lower-rt-program/impl typed declared storage))))
