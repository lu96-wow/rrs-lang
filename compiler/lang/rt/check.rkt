#lang racket/base

;; rt static type checker: raw AST (+ declarations) -> typed AST.
;;
;; Rules:
;;   - concrete types never convert implicitly;
;;   - integer literals start as fresh integer type variables, unify by context,
;;     default to s64, and are range checked at finalize;
;;   - field names resolve to field-id only here, using the base/owner struct
;;     type; place/call/aggregate/asm rules follow design/rt-syntax.md.

(provide check-rt-program
         check-rt-program/typed
         check-rt-module)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "types.rkt"
         "declarations.rkt"
         "raw-ast.rkt"
         "ast.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; checking context

(struct check-ctx
  (who ret env globals funcs structs st)
  #:transparent)

(define (ctx-with ctx #:env [env (check-ctx-env ctx)]
                  #:st [st (check-ctx-st ctx)]
                  #:ret [ret (check-ctx-ret ctx)])
  (struct-copy check-ctx ctx [env env] [st st] [ret ret]))

(define (struct-lookup ctx tid)
  (or (hash-ref (check-ctx-structs ctx) tid #f)
      (type-error (format "unknown struct type-id: ~a" tid) #f)))

(define (lookup-local-type ctx id form)
  (or (hash-ref (check-ctx-env ctx) id #f)
      (type-error (format "unbound local id: ~a" id) form)))

(define (lookup-global-type ctx bid form)
  (or (hash-ref (check-ctx-globals ctx) bid #f)
      (type-error (format "unbound global: ~a" (binding-id->symbol bid)) form)))

(define (lookup-function-sig ctx bid form)
  (or (hash-ref (check-ctx-funcs ctx) bid #f)
      (type-error (format "unknown function: ~a" (binding-id->symbol bid)) form)))

(define (scalar-raw-type? t)
  (and (rt-scalar-type? t)
       (not (memq t '(void never)))))

(define (ensure-storable-type! t what form)
  (unless (rt-storable-type? t)
    (type-error (format "~a type cannot store a value: ~a"
                        what (rt-type-display t))
                form))
  t)

(define (type-byte-size ctx t)
  (type-size t (lambda (tid)
                 (define d (struct-lookup ctx tid))
                 (cons (struct-decl-size d) (struct-decl-align d)))))

(define (type-align-bytes ctx t)
  (type-align t (lambda (tid)
                  (define d (struct-lookup ctx tid))
                  (cons (struct-decl-size d) (struct-decl-align d)))))

;; ---------------------------------------------------------------------------
;; finalize ivars and literal ranges

(define (finalize-place ctx place st)
  (cond
    [(rt-place-var? place)
     (rt-place-var (rt-place-var-ref place)
                   (rt-place-var-name place)
                   (finalize-type st (rt-place-var-type place))
                   (rt-place-var-loc place))]
    [(rt-place-field? place)
     (rt-place-field (finalize-place ctx (rt-place-field-base place) st)
                     (rt-place-field-field-id place)
                     (rt-place-field-name place)
                     (finalize-type st (rt-place-field-type place))
                     (rt-place-field-loc place))]
    [(rt-place-index? place)
     (rt-place-index (finalize-place ctx (rt-place-index-base place) st)
                     (finalize-expr ctx (rt-place-index-index place) st)
                     (finalize-type st (rt-place-index-elem-type place))
                     (rt-place-index-loc place))]
    [(rt-place-deref? place)
     (rt-place-deref (finalize-expr ctx (rt-place-deref-ptr-expr place) st)
                     (rt-place-deref-raw? place)
                     (finalize-type st (rt-place-deref-type place))
                     (rt-place-deref-loc place))]
    [else place]))

(define (finalize-operand ctx op st)
  (cond
    [(rt-expr-operand? op)
     (rt-expr-operand (finalize-expr ctx (rt-expr-operand-expr op) st))]
    [(rt-type-operand? op)
     (rt-type-operand (finalize-type st (rt-type-operand-type op)))]
    [(rt-field-operand? op)
     (rt-field-operand (rt-field-operand-field-id op)
                       (finalize-type st (rt-field-operand-owner-type op))
                       (rt-field-operand-name op))]
    [else op]))

(define (finalize-expr ctx e st)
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
     (rt-int (rt-int-value e) ty (rt-int-loc e))]
    [(rt-bool? e) e]
    [(rt-void? e) e]
    [(rt-var? e)
     (rt-var (rt-var-ref e) (rt-var-name e)
             (finalize-type st (rt-var-type e)) (rt-var-loc e))]
    [(rt-define-var? e)
     (rt-define-var (rt-define-var-id e) (rt-define-var-name e)
                    (finalize-type st (rt-define-var-type e))
                    (and (rt-define-var-init e)
                         (finalize-expr ctx (rt-define-var-init e) st))
                    (rt-define-var-loc e))]
    [(rt-set? e)
     (rt-set (finalize-place ctx (rt-set-place e) st)
             (finalize-expr ctx (rt-set-rhs e) st)
             (finalize-type st (rt-set-place-type e))
             (rt-set-loc e))]
    [(rt-if? e)
     (rt-if (finalize-expr ctx (rt-if-test e) st)
            (finalize-expr ctx (rt-if-then e) st)
            (finalize-expr ctx (rt-if-else e) st)
            (finalize-type st (rt-if-type e))
            (rt-if-loc e))]
    [(rt-when? e)
     (rt-when (finalize-expr ctx (rt-when-test e) st)
              (finalize-expr ctx (rt-when-body e) st)
              (rt-when-loc e))]
    [(rt-while? e)
     (rt-while (finalize-expr ctx (rt-while-test e) st)
               (finalize-expr ctx (rt-while-body e) st)
               (finalize-type st (rt-while-type e))
               (rt-while-loc e))]
    [(rt-block? e)
     (rt-block (for/vector ([x (in-vector (rt-block-exprs e))])
                 (finalize-expr ctx x st))
               (finalize-type st (rt-block-type e))
               (rt-block-loc e))]
    [(rt-let? e)
     (rt-let (for/vector ([b (in-vector (rt-let-bindings e))])
               (rt-let-binding (rt-let-binding-id b)
                               (rt-let-binding-name b)
                               (finalize-type st (rt-let-binding-type b))
                               (finalize-expr ctx (rt-let-binding-init b) st)
                               (rt-let-binding-loc b)))
             (finalize-expr ctx (rt-let-body e) st)
             (finalize-type st (rt-let-type e))
             (rt-let-loc e))]
    [(rt-return? e)
     (rt-return (and (rt-return-value e)
                     (finalize-expr ctx (rt-return-value e) st))
                (rt-return-loc e))]
    [(rt-call? e)
     (rt-call (rt-call-callee e)
              (for/vector ([a (in-vector (rt-call-args e))])
                (finalize-expr ctx a st))
              (finalize-type st (rt-call-ret e))
              (rt-call-loc e))]
    [(rt-call-ptr? e)
     (rt-call-ptr (finalize-expr ctx (rt-call-ptr-target e) st)
                  (for/vector ([a (in-vector (rt-call-ptr-args e))])
                    (finalize-expr ctx a st))
                  (finalize-type st (rt-call-ptr-ret e))
                  (rt-call-ptr-loc e))]
    [(rt-lambda-ptr-ref? e)
     (rt-lambda-ptr-ref (rt-lambda-ptr-ref-function-id e)
                        (finalize-type st (rt-lambda-ptr-ref-type e))
                        (rt-lambda-ptr-ref-loc e))]
    [(rt-prim? e)
     (rt-prim (rt-prim-op e)
              (finalize-type st (rt-prim-type e))
              (for/vector ([o (in-vector (rt-prim-operands e))])
                (finalize-operand ctx o st))
              (rt-prim-loc e))]
    [(rt-read? e)
     (rt-read (finalize-place ctx (rt-read-place e) st)
              (finalize-type st (rt-read-type e))
              (rt-read-loc e))]
    [(rt-addr-of? e)
     (rt-addr-of (finalize-place ctx (rt-addr-of-place e) st)
                 (finalize-type st (rt-addr-of-type e))
                 (rt-addr-of-loc e))]
    [(rt-make? e)
     (rt-make (rt-make-type-id e)
              (for/vector ([f (in-vector (rt-make-fields e))])
                (rt-field-init (rt-field-init-field-id f)
                               (rt-field-init-name f)
                               (finalize-expr ctx (rt-field-init-expr f) st)
                               (rt-field-init-loc f)))
              (finalize-type st (rt-make-type e))
              (rt-make-loc e))]
    [(rt-zero? e)
     (rt-zero (finalize-type st (rt-zero-type e)) (rt-zero-loc e))]
    [(rt-array-of? e)
     (rt-array-of (finalize-type st (rt-array-of-elem-type e))
                  (for/vector ([x (in-vector (rt-array-of-elems e))])
                    (finalize-expr ctx x st))
                  (finalize-type st (rt-array-of-type e))
                  (rt-array-of-loc e))]
    [(rt-asm? e)
     (define (fin-b b)
       (cond
         [(rt-asm-in? b)
          (rt-asm-in (rt-asm-in-ref b) (rt-asm-in-name b)
                     (finalize-type st (rt-asm-in-type b))
                     (rt-asm-in-asm-name b) (rt-asm-in-loc b))]
         [(rt-asm-out? b)
          (rt-asm-out (rt-asm-out-ref b) (rt-asm-out-name b)
                      (finalize-type st (rt-asm-out-type b))
                      (rt-asm-out-asm-name b) (rt-asm-out-loc b))]
         [(rt-asm-inout? b)
          (rt-asm-inout (rt-asm-inout-ref b) (rt-asm-inout-name b)
                        (finalize-type st (rt-asm-inout-type b))
                        (rt-asm-inout-asm-name b) (rt-asm-inout-loc b))]
         [(rt-asm-temp? b)
          (rt-asm-temp (rt-asm-temp-name b)
                       (finalize-type st (rt-asm-temp-type b))
                       (rt-asm-temp-asm-name b) (rt-asm-temp-loc b))]
         [else b]))
     (rt-asm (for/vector ([b (in-vector (rt-asm-bindings e))]) (fin-b b))
             (rt-asm-fixed-regs e) (rt-asm-effects e)
             (rt-asm-instrs e) (rt-asm-loc e))]
    [else e]))

;; ---------------------------------------------------------------------------
;; places

(define (check-place ctx place)
  (define st (check-ctx-st ctx))
  (cond
    [(raw-place-var? place)
     (define ref (raw-place-var-ref place))
     (define ty
       (if (exact-integer? ref)
           (lookup-local-type ctx ref place)
           (lookup-global-type ctx ref place)))
     (values (rt-place-var ref (raw-place-var-name place) ty
                           (raw-place-var-loc place))
             ty)]
    [(raw-place-field? place)
     (define-values (base base-ty) (check-place ctx (raw-place-field-base place)))
     (unless (struct-type? base-ty)
       (type-error "field-ref base must be a struct place" place))
     (define sd (struct-lookup ctx (struct-type-id base-ty)))
     (define fname (raw-place-field-field-name place))
     (define fd
       (for/first ([f (in-vector (struct-decl-fields sd))]
                   #:when (eq? (field-decl-name f) fname))
         f))
     (unless fd
       (type-error (format "struct ~a has no field ~a"
                           (struct-decl-name sd) fname)
                   place))
     (define ty (field-decl-type fd))
     (values (rt-place-field base (field-decl-id fd) fname ty
                             (raw-place-field-loc place))
             ty)]
    [(raw-place-index? place)
     (define-values (base base-ty) (check-place ctx (raw-place-index-base place)))
     (unless (array-type? base-ty)
       (type-error "index-ref base must be an array place" place))
     (define-values (idx typed-idx)
       (check-expr ctx (raw-place-index-index place)))
     (void (ensure-compat! st typed-idx 'b64 "array index" place))
     (define ty (array-type-elem base-ty))
     (values (rt-place-index base idx ty (raw-place-index-loc place))
             ty)]
    [(raw-place-deref? place)
     (define-values (pexpr pty)
       (check-expr ctx (raw-place-deref-ptr-expr place)))
     (if (raw-place-deref-raw? place)
         (let ([ty (raw-place-deref-explicit-type place)])
           (unless (rt-pointer-like-type? pty)
             (type-error "deref raw pointer must be addr or (ptr τ)" place))
           (unless ty
             (type-error "deref raw requires explicit type" place))
           (ensure-storable-type! ty "deref raw place" place)
           (values (rt-place-deref pexpr #t ty (raw-place-deref-loc place)) ty))
         (let ([ty (and (ptr-type? pty) (ptr-type-elem pty))])
           (unless ty
             (type-error "deref expects (ptr τ)" place))
           ;; (ptr void) is a legal pointer type, but void has no storable
           ;; value: a deref place of type void cannot be read or written.
           (ensure-storable-type! ty "deref place" place)
           (values (rt-place-deref pexpr #f ty (raw-place-deref-loc place)) ty)))]
    [else (type-error "invalid place" place)]))

;; ---------------------------------------------------------------------------
;; operands / primitives

(define (check-expr-operand ctx op)
  (unless (raw-expr-operand? op)
    (type-error "expected expression operand" op))
  (define-values (typed ty) (check-expr ctx (raw-expr-operand-expr op)))
  (values (rt-expr-operand typed) ty))

(define (check-type-operand ctx op)
  (unless (raw-type-operand? op)
    (type-error "expected type operand" op))
  (raw-type-operand-type op))

(define (resolve-field-operand ctx op)
  (unless (raw-field-operand? op)
    (type-error "expected field operand" op))
  (define owner (raw-field-operand-owner-type op))
  (unless (struct-type? owner)
    (type-error "offsetof owner must be a struct type" op))
  (define sd (struct-lookup ctx (struct-type-id owner)))
  (define fname (raw-field-operand-name op))
  (define fd
    (for/first ([f (in-vector (struct-decl-fields sd))]
                #:when (eq? (field-decl-name f) fname))
      f))
  (unless fd
    (type-error (format "struct ~a has no field ~a" (struct-decl-name sd) fname)
                op))
  (rt-field-operand (field-decl-id fd) owner fname))

(define (expr-operands-all ctx ops)
  (define n (vector-length ops))
  (define typed (make-vector n #f))
  (define types (make-vector n #f))
  (for ([i (in-range n)])
    (define-values (o ty) (check-expr-operand ctx (vector-ref ops i)))
    (vector-set! typed i o)
    (vector-set! types i ty))
  (values typed types))

(define (all-int-unify ctx op types form)
  (define st (check-ctx-st ctx))
  (define first-t (vector-ref types 0))
  (unless (rt-int-ish? (deref st first-t))
    (type-error (format "~a expects integer operands" op) form))
  (for ([i (in-range 1 (vector-length types))])
    (unify-int! st first-t (vector-ref types i) op form))
  (deref st first-t))

(define (all-bool ctx types op form)
  (define st (check-ctx-st ctx))
  (for ([t (in-vector types)])
    (void (ensure-compat! st t 'bool op form))))

(define (check-prim ctx op raw-ops form)
  (define st (check-ctx-st ctx))
  (define loc (raw-prim-loc form))
  (define n (vector-length raw-ops))
  (cond
    [(memq op '(+ - * / rem band bor bxor))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define t (all-int-unify ctx op types form))
     (values (rt-prim op t typed loc) t)]
    [(memq op '(neg bnot))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define t (all-int-unify ctx op types form))
     (values (rt-prim op t typed loc) t)]
    [(memq op '(shl shr sar))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define t (all-int-unify ctx op types form))
     (values (rt-prim op t typed loc) t)]
    [(eq? op '=)
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (void (all-int-unify ctx op types form))
     (values (rt-prim op 'bool typed loc) 'bool)]
    [(memq op '(!= < <= > >=))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (void (all-int-unify ctx op types form))
     (values (rt-prim op 'bool typed loc) 'bool)]
    [(memq op '(land lor))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (all-bool ctx types op form)
     (values (rt-prim op 'bool typed loc) 'bool)]
    [(eq? op 'lnot)
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (all-bool ctx types op form)
     (values (rt-prim op 'bool typed loc) 'bool)]
    [(eq? op 'ptr-null)
     (values (rt-prim op 'addr (vector) loc) 'addr)]
    [(eq? op 'ptr-null?)
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define t (vector-ref types 0))
     (unless (rt-pointer-like-type? t)
       (type-error "ptr-null? expects addr or (ptr τ)" form))
     (values (rt-prim op 'bool typed loc) 'bool)]
    [(memq op '(ptr-add ptr-sub))
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define pty (vector-ref types 0))
     (unless (rt-pointer-like-type? pty)
       (type-error (format "~a expects addr or (ptr τ)" op) form))
     (void (ensure-compat! st (vector-ref types 1) 'b64 op form))
     (values (rt-prim op pty typed loc) pty)]
    [(eq? op 'ptr-diff)
     (define-values (typed types) (expr-operands-all ctx raw-ops))
     (define t0 (vector-ref types 0))
     (define t1 (vector-ref types 1))
     (unless (and (rt-pointer-like-type? t0)
                  (rt-type=? t0 t1))
       (type-error "ptr-diff expects identical addr or ptr types" form))
     (values (rt-prim op 's64 typed loc) 's64)]
    [(memq op '(truncate zext sext bitcast))
     (unless (= n 2) (type-error (format "~a expects two operands" op) form))
     (define target (check-type-operand ctx (vector-ref raw-ops 0)))
     (define-values (eop src0) (check-expr-operand ctx (vector-ref raw-ops 1)))
     (define src (deref st src0))
     ;; Unconstrained literal source defaults to s64 for conversion checking.
     (when (ivar? src)
       (void (ensure-compat! st src 's64 op form))
       (set! src (deref st src)))
     (define typed (vector (rt-type-operand target) eop))
     (cond
       [(eq? op 'truncate)
        (unless (and (rt-int-type? src) (rt-int-type? target)
                     (<= (rt-int-width target) (rt-int-width src)))
          (type-error "truncate requires integer types with target width <= source width"
                      form))]
       [(eq? op 'zext)
        (unless (and (or (eq? src 'bool) (rt-unsigned-int-type? src))
                     (rt-int-type? target)
                     (> (rt-int-width target)
                        (if (eq? src 'bool) 8 (rt-int-width src))))
          (type-error "zext requires b*/bool source and wider integer target" form))]
       [(eq? op 'sext)
        (unless (and (rt-signed-int-type? src)
                     (rt-int-type? target)
                     (> (rt-int-width target) (rt-int-width src)))
          (type-error "sext requires s* source and wider integer target" form))]
       [else ; bitcast
        (define ssize (type-byte-size ctx src))
        (define tsize (type-byte-size ctx target))
        (unless (= ssize tsize)
          (type-error "bitcast requires source and target of equal byte size" form))
        (define scalar-ok?
          (and (scalar-raw-type? src) (scalar-raw-type? target)
               (not (rt-aggregate-type? src)) (not (rt-aggregate-type? target))))
        (unless scalar-ok?
          (type-error "bitcast requires scalar/raw types" form))
        (cond
          [(and (eq? src 'bool) (eq? target 'b8)) (void)]
          [(and (eq? src 'b8) (eq? target 'bool))
           (type-error "bitcast b8 -> bool is disallowed; use (!= x 0)" form)]
          [(and (rt-int-type? src) (rt-int-type? target)) (void)]
          [(and (or (rt-int-type? src) (eq? src 'addr)
                    (ptr-type? src) (lambda-ptr-type? src))
                (or (rt-int-type? target) (eq? target 'addr)
                    (ptr-type? target) (lambda-ptr-type? target)))
           (unless (= ssize 8)
             (type-error "pointer/64-bit bitcast requires 8-byte types" form))]
          [else (type-error "unsupported bitcast type combination" form)])])
     (values (rt-prim op target typed loc) target)]
    [(memq op '(sizeof alignof))
     (define ty (check-type-operand ctx (vector-ref raw-ops 0)))
     (let-values ([(_sz _al)
                   (type-size-align ty (lambda (tid)
                                         (define d (struct-lookup ctx tid))
                                         (cons (struct-decl-size d)
                                               (struct-decl-align d))))])
       (void))
     (values (rt-prim op 'b64 (vector (rt-type-operand ty)) loc) 'b64)]
    [(eq? op 'array-bytes)
     (define ty (check-type-operand ctx (vector-ref raw-ops 0)))
     (unless (array-type? ty)
       (type-error "array-bytes expects an array type" form))
     (void (type-size ty (lambda (tid)
                           (define d (struct-lookup ctx tid))
                           (cons (struct-decl-size d) (struct-decl-align d)))))
     (values (rt-prim op 'b64 (vector (rt-type-operand ty)) loc) 'b64)]
    [(eq? op 'offsetof)
     (define fop (resolve-field-operand ctx (vector-ref raw-ops 0)))
     (values (rt-prim op 'b64 (vector fop) loc) 'b64)]
    [(memq op '(load store))
     (define ty (check-type-operand ctx (vector-ref raw-ops 0)))
     (unless (scalar-raw-type? ty)
       (type-error (format "~a type must be scalar/raw" op) form))
     (define-values (p-op pty) (check-expr-operand ctx (vector-ref raw-ops 1)))
     (define-values (off-op off-ty) (check-expr-operand ctx (vector-ref raw-ops 2)))
     (void (ensure-compat! st off-ty 'b64 op form))
     (cond
       [(ptr-type? pty)
        (unless (rt-type=? ty (ptr-type-elem pty))
          (type-error "load/store pointer pointee type must equal explicit type" form))]
       [(eq? pty 'addr) (void)]
       [else
        (type-error "load/store pointer must be addr or (ptr τ)" form)])
     (if (eq? op 'load)
         (let ([typed (vector (rt-type-operand ty) p-op off-op)])
           (values (rt-prim op ty typed loc) ty))
         (let-values ([(v-op vty)
                       (check-expr-operand ctx (vector-ref raw-ops 3))])
           (void (ensure-compat! st vty ty op form))
           (let ([typed (vector (rt-type-operand ty) p-op off-op v-op)])
             (values (rt-prim op 'void typed loc) 'void))))]
    [else
     (type-error (format "unsupported primitive: ~a" op) form)]))

;; ---------------------------------------------------------------------------
;; expressions

(define (check-block ctx raw-block)
  ;; Add direct define-var bindings to env first (block letrec prebinding).
  (define base-env (check-ctx-env ctx))
  (define env* (make-hash (hash->list base-env)))
  (for ([child (in-vector (raw-block-exprs raw-block))]
        #:when (raw-define-var? child))
    (hash-set! env* (raw-define-var-id child) (raw-define-var-type child)))
  (define ctx* (ctx-with ctx #:env env*))
  (define n (vector-length (raw-block-exprs raw-block)))
  (define typed (make-vector n #f))
  (define last-type 'void)
  (define terminated? #f)
  (for ([i (in-range n)])
    (define child (vector-ref (raw-block-exprs raw-block) i))
    (cond
      [(raw-define-var? child)
       (define-values (node init-type)
         (check-define-var ctx* child))
       (vector-set! typed i node)
       (when (eq? init-type 'never) (set! terminated? #t))
       (set! last-type 'void)]
      [else
       (define-values (node ty) (check-expr ctx* child))
       (vector-set! typed i node)
       (when (eq? ty 'never) (set! terminated? #t))
       (set! last-type ty)]))
  (define block-type
    (cond
      [terminated? 'never]
      [(zero? n) 'void]
      [else last-type]))
  (values (rt-block typed block-type (raw-block-loc raw-block)) block-type))

(define (check-define-var ctx dv)
  (define declared-ty
    (ensure-storable-type! (raw-define-var-type dv) "define-var" dv))
  (define init-stx (raw-define-var-init dv))
  (cond
    [(not init-stx)
     (values (rt-define-var (raw-define-var-id dv) (raw-define-var-name dv)
                            declared-ty #f (raw-define-var-loc dv))
             #f)]
    [else
     (define-values (init init-ty) (check-expr ctx init-stx))
     (void (ensure-compat! (check-ctx-st ctx) init-ty declared-ty
                           (format "define-var ~a" (raw-define-var-name dv))
                           init-stx))
     (values (rt-define-var (raw-define-var-id dv) (raw-define-var-name dv)
                            declared-ty init (raw-define-var-loc dv))
             init-ty)]))

(define (check-expr ctx e)
  (define st (check-ctx-st ctx))
  (cond
    [(raw-int? e)
     (define t (fresh-ivar! st))
     (values (rt-int (raw-int-value e) t (raw-int-loc e)) t)]
    [(raw-bool? e)
     (values (rt-bool (raw-bool-value e) (raw-bool-loc e)) 'bool)]
    [(raw-void? e)
     (values (rt-void (raw-void-loc e)) 'void)]
    [(raw-var? e)
     (define ref (raw-var-ref e))
     (define ty
       (if (exact-integer? ref)
           (lookup-local-type ctx ref e)
           (lookup-global-type ctx ref e)))
     (values (rt-var ref (raw-var-name e) ty (raw-var-loc e)) ty)]
    [(raw-define-var? e)
     (define-values (node ty) (check-define-var ctx e))
     (values node 'void)]
    [(raw-set? e)
     (define-values (place place-ty) (check-place ctx (raw-set-place e)))
     (define-values (rhs rhs-ty) (check-expr ctx (raw-set-rhs e)))
     (void (ensure-compat! st rhs-ty place-ty "set!" e))
     (values (rt-set place rhs place-ty (raw-set-loc e))
             (if (eq? rhs-ty 'never) 'never 'void))]
    [(raw-if? e)
     (define-values (t tty) (check-expr ctx (raw-if-test e)))
     (void (ensure-compat! st tty 'bool "if test" e))
     (define-values (th thty) (check-expr ctx (raw-if-then e)))
     (define-values (el elty) (check-expr ctx (raw-if-else e)))
     (define joined (join-branch-types! st thty elty e))
     (define result-ty (if (eq? tty 'never) 'never joined))
     (values (rt-if t th el result-ty (raw-if-loc e)) result-ty)]
    [(raw-when? e)
     (define-values (t tty) (check-expr ctx (raw-when-test e)))
     (void (ensure-compat! st tty 'bool "when test" e))
     (define-values (body bty) (check-expr ctx (raw-when-body e)))
     (define result-ty
       (cond
         [(eq? tty 'never) 'never]
         [(and (raw-bool? (raw-when-test e))
               (raw-bool-value (raw-when-test e))
               (eq? bty 'never))
          'never]
         [else 'void]))
     (values (rt-when t body (raw-when-loc e)) result-ty)]
    [(raw-while? e)
     (define-values (t tty) (check-expr ctx (raw-while-test e)))
     (void (ensure-compat! st tty 'bool "while test" e))
     (define-values (body _bty) (check-expr ctx (raw-while-body e)))
     (define result-ty
       (cond
         [(eq? tty 'never) 'never]
         [(and (raw-bool? (raw-while-test e)) (raw-bool-value (raw-while-test e)))
          'never]
         [else 'void]))
     (values (rt-while t body result-ty (raw-while-loc e)) result-ty)]
    [(raw-block? e) (check-block ctx e)]
    [(raw-let? e)
     (define env (make-hash (hash->list (check-ctx-env ctx))))
     (define terminated? #f)
     (define typed-bindings
       (for/vector ([b (in-vector (raw-let-bindings e))])
         (define ctx-before (ctx-with ctx #:env env))
         (define-values (init init-ty)
           (check-expr ctx-before (raw-let-binding-init b)))
         (define bty
           (ensure-storable-type! (raw-let-binding-type b) "let binding" b))
         (void (ensure-compat! st init-ty bty
                               (format "let binding ~a" (raw-let-binding-name b))
                               b))
         (when (eq? init-ty 'never) (set! terminated? #t))
         (hash-set! env (raw-let-binding-id b) bty)
         (rt-let-binding (raw-let-binding-id b) (raw-let-binding-name b)
                         bty init (raw-let-binding-loc b))))
     (define ctx-body (ctx-with ctx #:env env))
     (define-values (body body-ty) (check-expr ctx-body (raw-let-body e)))
     (define result-ty (if terminated? 'never body-ty))
     (values (rt-let typed-bindings body result-ty (raw-let-loc e)) result-ty)]
    [(raw-return? e)
     (define ret (check-ctx-ret ctx))
     (cond
       [(not (raw-return-value e))
        (unless (eq? ret 'void)
          (type-error "(return) requires void function return type" e))
        (values (rt-return #f (raw-return-loc e)) 'never)]
       [else
        (when (eq? ret 'void)
          (type-error "void function cannot use (return value)" e))
        (define-values (v vty) (check-expr ctx (raw-return-value e)))
        (void (ensure-compat! st vty ret "return" e))
        (values (rt-return v (raw-return-loc e)) 'never)])]
    [(raw-call? e)
     (define sig (lookup-function-sig ctx (raw-call-callee e) e))
     (define params (rt-signature-param-types sig))
     (define args (raw-call-args e))
     (unless (= (vector-length params) (vector-length args))
       (type-error "call argument count mismatch" e))
     (define typed-args
       (for/vector ([a (in-vector args)] [p (in-vector params)])
         (define-values (ta aty) (check-expr ctx a))
         (void (ensure-compat! st aty p "call argument" e))
         ta))
     (define ret (rt-signature-ret sig))
     (values (rt-call (raw-call-callee e) typed-args ret (raw-call-loc e)) ret)]
    [(raw-call-ptr? e)
     (define-values (target tty) (check-expr ctx (raw-call-ptr-target e)))
     (cond
       [(eq? tty 'never)
        (define args (raw-call-ptr-args e))
        (for ([a (in-vector args)]) (check-expr ctx a))
        (values (rt-call-ptr target (vector) 'never (raw-call-ptr-loc e)) 'never)]
       [else
        (unless (lambda-ptr-type? tty)
          (type-error "lambda-ptr-call target must have lambda-ptr type" e))
        (define params (lambda-ptr-type-params tty))
        (define args (raw-call-ptr-args e))
        (unless (= (vector-length params) (vector-length args))
          (type-error "lambda-ptr-call argument count mismatch" e))
        (define typed-args
          (for/vector ([a (in-vector args)] [p (in-vector params)])
            (define-values (ta aty) (check-expr ctx a))
            (void (ensure-compat! st aty p "lambda-ptr argument" e))
            ta))
        (define ret (lambda-ptr-type-ret tty))
        (values (rt-call-ptr target typed-args ret (raw-call-ptr-loc e)) ret)])]
    [(raw-lambda-ptr-ref? e)
     (define sig (lookup-function-sig ctx (raw-lambda-ptr-ref-function-id e) e))
     (define ty (lambda-ptr-type (rt-signature-param-types sig)
                                 (rt-signature-ret sig)))
     (values (rt-lambda-ptr-ref (raw-lambda-ptr-ref-function-id e)
                                ty (raw-lambda-ptr-ref-loc e))
             ty)]
    [(raw-prim? e)
     (check-prim ctx (raw-prim-op e) (raw-prim-operands e) e)]
    [(raw-read? e)
     (define-values (place ty) (check-place ctx (raw-read-place e)))
     (values (rt-read place ty (raw-read-loc e)) ty)]
    [(raw-addr-of? e)
     (define-values (place ty) (check-place ctx (raw-addr-of-place e)))
     (define pty (ptr-type ty))
     (values (rt-addr-of place pty (raw-addr-of-loc e)) pty)]
    [(raw-make? e)
     (define tid (raw-make-type-id e))
     (define sd (struct-lookup ctx tid))
     (define fields (raw-make-fields e))
     (define seen (make-hash))
     (define typed-fields
       (for/vector ([f (in-vector fields)])
         (define fname (raw-field-init-name f))
         (define fd
           (for/first ([x (in-vector (struct-decl-fields sd))]
                       #:when (eq? (field-decl-name x) fname))
             x))
         (unless fd
           (type-error (format "struct ~a has no field ~a"
                               (struct-decl-name sd) fname) f))
         (when (hash-has-key? seen fname)
           (type-error (format "duplicate make field: ~a" fname) f))
         (hash-set! seen fname #t)
         (define-values (ex ety) (check-expr ctx (raw-field-init-expr f)))
         (void (ensure-compat! st ety (field-decl-type fd)
                               (format "make field ~a" fname) f))
         (rt-field-init (field-decl-id fd) fname ex (raw-field-init-loc f))))
     (for ([fd (in-vector (struct-decl-fields sd))])
       (unless (hash-has-key? seen (field-decl-name fd))
         (type-error (format "make missing field: ~a" (field-decl-name fd)) e)))
     (define ty (struct-type tid))
     (values (rt-make tid typed-fields ty (raw-make-loc e)) ty)]
    [(raw-zero? e)
     (define ty (raw-zero-type e))
     (unless (rt-aggregate-type? ty)
       (type-error "make-zero requires struct or array type" e))
     (values (rt-zero ty (raw-zero-loc e)) ty)]
    [(raw-array-of? e)
     (define ety
       (ensure-storable-type! (raw-array-of-elem-type e) "array-of element" e))
     (define elems (raw-array-of-elems e))
     (when (zero? (vector-length elems))
       (type-error "array-of requires at least one element" e))
     (define typed-elems
       (for/vector ([x (in-vector elems)])
         (define-values (tx xty) (check-expr ctx x))
         (void (ensure-compat! st xty ety "array-of element" e))
         tx))
     (define ty (array-type ety (vector-length elems)))
     (values (rt-array-of ety typed-elems ty (raw-array-of-loc e)) ty)]
    [(raw-asm? e)
     (define bindings (raw-asm-bindings e))
     (define seen-names (make-hash))
     (define temp-names (make-hash))
     (define typed-bindings
       (for/vector ([b (in-vector bindings)])
         (cond
           [(raw-asm-temp? b)
            (define nm (raw-asm-temp-asm-name b))
            (when (hash-has-key? seen-names nm)
              (type-error (format "duplicate asm binding name: ~a" nm) b))
            (hash-set! seen-names nm #t)
            (hash-set! temp-names nm #t)
            (define ty (raw-asm-temp-type b))
            (unless (scalar-raw-type? ty)
              (type-error "asm temp type must be register-representable scalar" b))
            (rt-asm-temp (raw-asm-temp-name b) ty nm (raw-asm-temp-loc b))]
           [else
            (define nm
              (cond [(raw-asm-in? b) (raw-asm-in-asm-name b)]
                    [(raw-asm-out? b) (raw-asm-out-asm-name b)]
                    [(raw-asm-inout? b) (raw-asm-inout-asm-name b)]))
            (when (hash-has-key? seen-names nm)
              (type-error (format "duplicate asm binding name: ~a" nm) b))
            (hash-set! seen-names nm #t)
            (define ty
              (cond [(raw-asm-in? b) (raw-asm-in-type b)]
                    [(raw-asm-out? b) (raw-asm-out-type b)]
                    [(raw-asm-inout? b) (raw-asm-inout-type b)]))
            (unless (scalar-raw-type? ty)
              (type-error "asm binding variable type must be scalar" b))
            (cond
              [(raw-asm-in? b)
               (rt-asm-in (raw-asm-in-ref b) (raw-asm-in-name b) ty nm
                          (raw-asm-in-loc b))]
              [(raw-asm-out? b)
               (rt-asm-out (raw-asm-out-ref b) (raw-asm-out-name b) ty nm
                           (raw-asm-out-loc b))]
              [else
               (rt-asm-inout (raw-asm-inout-ref b) (raw-asm-inout-name b) ty nm
                             (raw-asm-inout-loc b))])])))
     (define fixed (raw-asm-fixed-regs e))
     (define fixed-names (make-hash))
     (define fixed-pregs (make-hash))
     (define fixed-canonical
       (for/vector ([fr (in-vector fixed)])
         (define nm (raw-asm-fixed-reg-asm-name fr))
         (unless (hash-has-key? temp-names nm)
           (type-error "fixed-reg may only pin an asm temp" fr))
         (when (hash-has-key? fixed-names nm)
           (type-error (format "duplicate fixed-reg for temp: ~a" nm) fr))
         (hash-set! fixed-names nm #t)
         (define preg (raw-asm-fixed-reg-preg fr))
         (unless (and (symbol? preg) (riscv64-register-name? preg))
           (type-error (format "fixed-reg preg must be a GPR x1..x31, got ~a"
                               preg)
                       fr))
         (define num (riscv64-register-number preg))
         (when (zero? num)
           (type-error "fixed-reg cannot pin x0/zero" fr))
         (define canon (riscv64-abi-name num))
         (when (hash-has-key? fixed-pregs canon)
           (type-error (format "duplicate fixed-reg physical register: ~a"
                               canon)
                       fr))
         (hash-set! fixed-pregs canon #t)
         (rt-asm-fixed-reg (raw-asm-fixed-reg-asm-name fr)
                           canon
                           (raw-asm-fixed-reg-loc fr))))
     (define result-ty
       (or (for/first ([b (in-vector typed-bindings)]
                       #:when (or (rt-asm-out? b) (rt-asm-inout? b)))
             (if (rt-asm-out? b)
                 (rt-asm-out-type b)
                 (rt-asm-inout-type b)))
           'void))
     (define typed-asm
       (rt-asm typed-bindings
               fixed-canonical
               (raw-asm-effects e)
               (for/vector ([ins (in-vector (raw-asm-instrs e))])
                 (rt-asm-instr (raw-asm-instr-op ins)
                               (raw-asm-instr-operands ins)
                               (raw-asm-instr-loc ins)))
               (raw-asm-loc e)))
     (values typed-asm result-ty)]
    [else (type-error "unsupported raw AST expression" e)]))

;; ---------------------------------------------------------------------------
;; program checking

(define (collect-declarations declared)
  (define structs (make-hash))
  (define globals (make-hash))
  (define funcs (make-hash))
  (for ([dm (in-vector (declared-program-modules declared))])
    (for ([g (in-vector (declared-module-globals dm))])
      (hash-set! globals (global-decl-id g) (global-decl-type g)))
    (for ([f (in-vector (declared-module-functions dm))])
      (hash-set! funcs (function-decl-id f)
                 (rt-signature
                  (for/vector ([p (in-vector (function-decl-params f))])
                    (param-decl-type p))
                  (function-decl-ret f))))
    (for ([(tid sd) (in-hash (declared-module-structs dm))])
      (hash-set! structs tid sd)))
  (values structs globals funcs))

(define (check-raw-function ctx f)
  (define ret (raw-function-ret f))
  (unless (rt-return-type? ret)
    (type-error (format "invalid function return type: ~a"
                        (rt-type-display ret))
                f))
  (define env (make-hash))
  (for ([p (in-vector (raw-function-params f))])
    (when (hash-has-key? env (raw-param-id p))
      (type-error (format "duplicate rt parameter id: ~a" (raw-param-id p)) f))
    (ensure-storable-type! (raw-param-type p) "parameter" p)
    (hash-set! env (raw-param-id p) (raw-param-type p)))
  (define fctx (struct-copy check-ctx ctx [ret ret] [env env]
                            [st (make-tc-state)]))
  (define body-raw (raw-function-body f))
  (define-values (body body-ty) (check-expr fctx body-raw))
  (void (ensure-compat! (check-ctx-st fctx) body-ty ret
                        (format "function ~a body" (raw-function-source-name f))
                        f))
  (rt-function (raw-function-id f)
               (raw-function-source-name f)
               (raw-function-binding-id f)
               (for/vector ([p (in-vector (raw-function-params f))])
                 (rt-param (raw-param-index p) (raw-param-id p)
                           (raw-param-name p) (raw-param-type p)
                           (raw-param-loc p)))
               ret
               (finalize-expr fctx body (check-ctx-st fctx))
               (raw-function-loc f)))

(define (check-raw-global ctx g)
  (define ty
    (ensure-storable-type! (raw-global-type g) "global" g))
  (define init0 (raw-global-init g))
  (cond
    [(not init0)
     (rt-global (raw-global-id g) (raw-global-source-name g)
                (raw-global-binding-id g) ty #f (raw-global-init-kind g)
                (raw-global-loc g))]
    [else
     (define gctx (struct-copy check-ctx ctx [ret #f] [env (make-hash)]
                               [st (make-tc-state)]))
     (define-values (init init-ty) (check-expr gctx init0))
     (void (ensure-compat! (check-ctx-st gctx) init-ty ty
                           (format "global ~a" (raw-global-source-name g)) g))
     (rt-global (raw-global-id g) (raw-global-source-name g)
                (raw-global-binding-id g) ty
                (finalize-expr gctx init (check-ctx-st gctx))
                (raw-global-init-kind g)
                (raw-global-loc g))]))

(define (check-rt-program/typed raw declared)
  (define-values (structs globals funcs) (collect-declarations declared))
  (define base-ctx
    (check-ctx 'rt-check #f (make-hash) globals funcs structs (make-tc-state)))
  (define typed-modules
    (for/vector ([rm (in-vector (raw-program-modules raw))])
      (define typed-globals
        (for/vector ([g (in-vector (raw-module-globals rm))])
          (check-raw-global base-ctx g)))
      (define typed-funcs
        (for/vector ([f (in-vector (raw-module-functions rm))])
          (check-raw-function base-ctx f)))
      (rt-module (raw-module-path rm)
                 (raw-module-init-label rm)
                 typed-globals
                 typed-funcs
                 (raw-module-exports rm)
                 (raw-module-dependencies rm))))
  (rt-program (raw-program-entry-module raw)
              (raw-program-entry-function raw)
              typed-modules))

(define (check-rt-program raw declared)
  (run-rt-pass (lambda () (check-rt-program/typed raw declared))))

(define (check-rt-module raw declared)
  (check-rt-program raw declared))
