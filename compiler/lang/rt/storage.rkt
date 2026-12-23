#lang racket/base

;; rt storage-plan pass: optimized typed AST -> per-function storage plans.
;;
;; Classification:
;;   - aggregate values -> frame slots;
;;   - address-taken scalar locals/params -> frame slots;
;;   - non-address-taken scalar locals -> vregs;
;;   - scalar params -> param slot + entry-load vreg;
;;   - aggregate params -> param slots (by-value);
;;   - aggregate return -> hidden sret slot (kind=sret);
;;   - asm in/out/inout accepts vreg-backed scalars only (global refs handled by
;;     lower as temp vregs + global-load/store).

(provide (struct-out plan-vreg)
         (struct-out plan-slot)
         (struct-out plan-param)
         (struct-out storage-plan-function)
         (struct-out storage-program)
         compute-storage-plan
         compute-storage-plan-function
         storage-plan-for)

(require racket/list
         racket/set
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "types.rkt"
         "ast.rkt"
         "declarations.rkt"
         "diagnostic.rkt")

(struct plan-vreg (id ref type kind name loc) #:transparent)
;; kind = param | local | aggregate | sret
(struct plan-slot (id ref kind type name loc) #:transparent)
(struct plan-param (index ref slot-id type loc) #:transparent)

(struct storage-plan-function
  (function-id nparams ret sret? vregs slots params address-taken)
  #:transparent)

(struct storage-program (plans) #:transparent)

(define (storage-plan-for sp fid)
  (hash-ref (storage-program-plans sp) fid #f))

;; ---------------------------------------------------------------------------
;; local collection

(struct local-info (id name type param? index loc) #:transparent)

(define (aggregate-type? t) (rt-aggregate-type? t))

(define (collect-locals! locals e)
  (cond
    [(rt-let? e)
     (for ([b (in-vector (rt-let-bindings e))])
       (hash-set! locals (rt-let-binding-id b)
                  (local-info (rt-let-binding-id b)
                              (rt-let-binding-name b)
                              (rt-let-binding-type b)
                              #f #f (rt-let-binding-loc b)))
       (collect-locals! locals (rt-let-binding-init b)))
     (collect-locals! locals (rt-let-body e))]
    [(rt-define-var? e)
     (hash-set! locals (rt-define-var-id e)
                (local-info (rt-define-var-id e)
                            (rt-define-var-name e)
                            (rt-define-var-type e)
                            #f #f (rt-define-var-loc e)))
     (when (rt-define-var-init e)
       (collect-locals! locals (rt-define-var-init e)))]
    [(rt-int? e) (void)]
    [(rt-bool? e) (void)]
    [(rt-void? e) (void)]
    [(rt-var? e) (void)]
    [(rt-set? e)
     (collect-locals-place! locals (rt-set-place e))
     (collect-locals! locals (rt-set-rhs e))]
    [(rt-if? e)
     (collect-locals! locals (rt-if-test e))
     (collect-locals! locals (rt-if-then e))
     (collect-locals! locals (rt-if-else e))]
    [(rt-when? e)
     (collect-locals! locals (rt-when-test e))
     (collect-locals! locals (rt-when-body e))]
    [(rt-while? e)
     (collect-locals! locals (rt-while-test e))
     (collect-locals! locals (rt-while-body e))]
    [(rt-block? e)
     (for ([x (in-vector (rt-block-exprs e))]) (collect-locals! locals x))]
    [(rt-return? e)
     (when (rt-return-value e) (collect-locals! locals (rt-return-value e)))]
    [(rt-call? e)
     (for ([a (in-vector (rt-call-args e))]) (collect-locals! locals a))]
    [(rt-call-ptr? e)
     (collect-locals! locals (rt-call-ptr-target e))
     (for ([a (in-vector (rt-call-ptr-args e))]) (collect-locals! locals a))]
    [(rt-lambda-ptr-ref? e) (void)]
    [(rt-prim? e)
     (for ([o (in-vector (rt-prim-operands e))])
       (when (rt-expr-operand? o)
         (collect-locals! locals (rt-expr-operand-expr o))))]
    [(rt-read? e) (collect-locals-place! locals (rt-read-place e))]
    [(rt-addr-of? e) (collect-locals-place! locals (rt-addr-of-place e))]
    [(rt-make? e)
     (for ([f (in-vector (rt-make-fields e))])
       (collect-locals! locals (rt-field-init-expr f)))]
    [(rt-zero? e) (void)]
    [(rt-array-of? e)
     (for ([x (in-vector (rt-array-of-elems e))]) (collect-locals! locals x))]
    [(rt-asm? e) (void)]
    [else (void)]))

(define (collect-locals-place! locals p)
  (cond
    [(rt-place-field? p) (collect-locals-place! locals (rt-place-field-base p))]
    [(rt-place-index? p)
     (collect-locals-place! locals (rt-place-index-base p))
     (collect-locals! locals (rt-place-index-index p))]
    [(rt-place-deref? p)
     (collect-locals! locals (rt-place-deref-ptr-expr p))]
    [else (void)]))

;; ---------------------------------------------------------------------------
;; address-taken analysis

(define (root-local-id-of-place p)
  (cond
    [(rt-place-var? p)
     (define ref (rt-place-var-ref p))
     (and (exact-integer? ref) ref)]
    [(rt-place-field? p) (root-local-id-of-place (rt-place-field-base p))]
    [(rt-place-index? p) (root-local-id-of-place (rt-place-index-base p))]
    [else #f]))

(define (collect-address-taken! taken e)
  (cond
    [(rt-addr-of? e)
     (define id (root-local-id-of-place (rt-addr-of-place e)))
     (when id (hash-set! taken id #t))
     (walk-addr-place! taken (rt-addr-of-place e))]
    [(rt-let? e)
     (for ([b (in-vector (rt-let-bindings e))])
       (collect-address-taken! taken (rt-let-binding-init b)))
     (collect-address-taken! taken (rt-let-body e))]
    [(rt-define-var? e)
     (when (rt-define-var-init e)
       (collect-address-taken! taken (rt-define-var-init e)))]
    [(rt-set? e)
     (walk-addr-place! taken (rt-set-place e))
     (collect-address-taken! taken (rt-set-rhs e))]
    [(rt-if? e)
     (collect-address-taken! taken (rt-if-test e))
     (collect-address-taken! taken (rt-if-then e))
     (collect-address-taken! taken (rt-if-else e))]
    [(rt-when? e)
     (collect-address-taken! taken (rt-when-test e))
     (collect-address-taken! taken (rt-when-body e))]
    [(rt-while? e)
     (collect-address-taken! taken (rt-while-test e))
     (collect-address-taken! taken (rt-while-body e))]
    [(rt-block? e)
     (for ([x (in-vector (rt-block-exprs e))]) (collect-address-taken! taken x))]
    [(rt-return? e)
     (when (rt-return-value e) (collect-address-taken! taken (rt-return-value e)))]
    [(rt-call? e)
     (for ([a (in-vector (rt-call-args e))]) (collect-address-taken! taken a))]
    [(rt-call-ptr? e)
     (collect-address-taken! taken (rt-call-ptr-target e))
     (for ([a (in-vector (rt-call-ptr-args e))]) (collect-address-taken! taken a))]
    [(rt-prim? e)
     (for ([o (in-vector (rt-prim-operands e))])
       (when (rt-expr-operand? o)
         (collect-address-taken! taken (rt-expr-operand-expr o))))]
    [(rt-read? e) (walk-addr-place! taken (rt-read-place e))]
    [(rt-make? e)
     (for ([f (in-vector (rt-make-fields e))])
       (collect-address-taken! taken (rt-field-init-expr f)))]
    [(rt-array-of? e)
     (for ([x (in-vector (rt-array-of-elems e))]) (collect-address-taken! taken x))]
    [else (void)]))

(define (walk-addr-place! taken p)
  (cond
    [(rt-place-field? p) (walk-addr-place! taken (rt-place-field-base p))]
    [(rt-place-index? p)
     (walk-addr-place! taken (rt-place-index-base p))
     (collect-address-taken! taken (rt-place-index-index p))]
    [(rt-place-deref? p)
     (collect-address-taken! taken (rt-place-deref-ptr-expr p))]
    [else (void)]))

;; ---------------------------------------------------------------------------
;; asm binding validation at plan level

(define (check-asm-bindings! who vreg-refs slots-refs e)
  (cond
    [(rt-asm? e)
     (for ([b (in-vector (rt-asm-bindings e))])
       (define ref
         (cond [(rt-asm-in? b) (rt-asm-in-ref b)]
               [(rt-asm-out? b) (rt-asm-out-ref b)]
               [(rt-asm-inout? b) (rt-asm-inout-ref b)]
               [else #f]))
       (define ty
         (cond [(rt-asm-in? b) (rt-asm-in-type b)]
               [(rt-asm-out? b) (rt-asm-out-type b)]
               [(rt-asm-inout? b) (rt-asm-inout-type b)]
               [else #f]))
       (when ref
         (unless (scalar-vreg-type? ty)
           (parse-error who "asm binding type must be register-representable scalar" b))
         (when (and (exact-integer? ref)
                    (not (hash-has-key? vreg-refs ref))
                    (hash-has-key? slots-refs ref))
           (parse-error who
                        "asm in/out/inout cannot bind slot/aggregate/address-taken variable"
                        b))))
     (void)]
    [(rt-let? e)
     (for ([b (in-vector (rt-let-bindings e))])
       (check-asm-bindings! who vreg-refs slots-refs (rt-let-binding-init b)))
     (check-asm-bindings! who vreg-refs slots-refs (rt-let-body e))]
    [(rt-define-var? e)
     (when (rt-define-var-init e)
       (check-asm-bindings! who vreg-refs slots-refs (rt-define-var-init e)))]
    [(rt-set? e)
     (check-asm-place! who vreg-refs slots-refs (rt-set-place e))
     (check-asm-bindings! who vreg-refs slots-refs (rt-set-rhs e))]
    [(rt-if? e)
     (check-asm-bindings! who vreg-refs slots-refs (rt-if-test e))
     (check-asm-bindings! who vreg-refs slots-refs (rt-if-then e))
     (check-asm-bindings! who vreg-refs slots-refs (rt-if-else e))]
    [(rt-when? e)
     (check-asm-bindings! who vreg-refs slots-refs (rt-when-test e))
     (check-asm-bindings! who vreg-refs slots-refs (rt-when-body e))]
    [(rt-while? e)
     (check-asm-bindings! who vreg-refs slots-refs (rt-while-test e))
     (check-asm-bindings! who vreg-refs slots-refs (rt-while-body e))]
    [(rt-block? e)
     (for ([x (in-vector (rt-block-exprs e))])
       (check-asm-bindings! who vreg-refs slots-refs x))]
    [(rt-return? e)
     (when (rt-return-value e)
       (check-asm-bindings! who vreg-refs slots-refs (rt-return-value e)))]
    [(rt-call? e)
     (for ([a (in-vector (rt-call-args e))])
       (check-asm-bindings! who vreg-refs slots-refs a))]
    [(rt-call-ptr? e)
     (check-asm-bindings! who vreg-refs slots-refs (rt-call-ptr-target e))
     (for ([a (in-vector (rt-call-ptr-args e))])
       (check-asm-bindings! who vreg-refs slots-refs a))]
    [(rt-prim? e)
     (for ([o (in-vector (rt-prim-operands e))])
       (when (rt-expr-operand? o)
         (check-asm-bindings! who vreg-refs slots-refs (rt-expr-operand-expr o))))]
    [(rt-read? e) (check-asm-place! who vreg-refs slots-refs (rt-read-place e))]
    [(rt-addr-of? e) (check-asm-place! who vreg-refs slots-refs (rt-addr-of-place e))]
    [(rt-make? e)
     (for ([f (in-vector (rt-make-fields e))])
       (check-asm-bindings! who vreg-refs slots-refs (rt-field-init-expr f)))]
    [(rt-array-of? e)
     (for ([x (in-vector (rt-array-of-elems e))])
       (check-asm-bindings! who vreg-refs slots-refs x))]
    [else (void)]))

(define (check-asm-place! who vreg-refs slots-refs p)
  (cond
    [(rt-place-field? p) (check-asm-place! who vreg-refs slots-refs (rt-place-field-base p))]
    [(rt-place-index? p)
     (check-asm-place! who vreg-refs slots-refs (rt-place-index-base p))
     (check-asm-bindings! who vreg-refs slots-refs (rt-place-index-index p))]
    [(rt-place-deref? p)
     (check-asm-bindings! who vreg-refs slots-refs (rt-place-deref-ptr-expr p))]
    [else (void)]))

(define (scalar-vreg-type? t)
  (and (rt-scalar-type? t)
       (not (memq t '(void never)))))

;; ---------------------------------------------------------------------------
;; per-function plan

(define (plan-function who f)
  (define ret (rt-function-ret f))
  (define params (rt-function-params f))
  (define locals (make-hash))
  ;; params are local ids 0..n-1
  (for ([p (in-vector params)])
    (hash-set! locals (rt-param-id p)
               (local-info (rt-param-id p)
                           (rt-param-name p)
                           (rt-param-type p)
                           #t (rt-param-index p) (rt-param-loc p))))
  (collect-locals! locals (rt-function-body f))
  (define taken (make-hash))
  (collect-address-taken! taken (rt-function-body f))

  (define vreg-hash (make-hash)) ; ref -> plan-vreg
  (define slot-hash (make-hash)) ; ref -> plan-slot
  (define vregs-rev '())
  (define slots-rev '())
  (define next-vreg 0)
  (define next-slot 0)
  (define func-loc (rt-function-loc f))
  (define (alloc-vreg! ref name type kind loc)
    (define v (plan-vreg next-vreg ref type kind name (or loc func-loc)))
    (set! next-vreg (add1 next-vreg))
    (set! vregs-rev (cons v vregs-rev))
    (hash-set! vreg-hash ref v)
    v)
  (define (alloc-slot! ref name kind type loc)
    (define s (plan-slot next-slot ref kind type name (or loc func-loc)))
    (set! next-slot (add1 next-slot))
    (set! slots-rev (cons s slots-rev))
    (when ref (hash-set! slot-hash ref s))
    s)

  ;; 1. ABI param slots in source order
  (define param-records
    (for/vector ([p (in-vector params)])
      (define ty (rt-param-type p))
      (define slot (alloc-slot! (rt-param-id p) (rt-param-name p) 'param ty
                               (rt-param-loc p)))
      (plan-param (rt-param-index p) (rt-param-id p) (plan-slot-id slot) ty
                  (rt-param-loc p))))
  ;; 2. hidden sret slot for aggregate return
  (define sret? (aggregate-type? ret))
  (when sret?
    (alloc-slot! #f "sret" 'sret (ptr-type ret) func-loc))
  ;; 3. non-param locals / param vregs in dense local-id order
  (define all-locals
    (sort (hash-values locals) < #:key local-info-id))
  (for ([li (in-list all-locals)])
    (define id (local-info-id li))
    (define ty (local-info-type li))
    (when (memq ty '(void never))
      (parse-error who
                   (format "cannot allocate storage for void/never local: ~a"
                           (local-info-name li))
                   f))
    (define address-taken? (hash-has-key? taken id))
    (cond
      [(aggregate-type? ty)
       ;; param aggregate already has param slot; local aggregate gets slot
       (unless (local-info-param? li)
         (alloc-slot! id (local-info-name li) 'aggregate ty
                      (local-info-loc li)))]
      [address-taken?
       ;; param already has param slot; scalar local gets local slot
       (unless (local-info-param? li)
         (alloc-slot! id (local-info-name li) 'local ty
                      (local-info-loc li)))]
      [(local-info-param? li)
       ;; scalar param: keep param slot and add entry-load vreg
       (alloc-vreg! id (local-info-name li) ty 'param
                    (local-info-loc li))]
      [else
       (alloc-vreg! id (local-info-name li) ty 'local
                    (local-info-loc li))]))

  ;; Validate asm bindings against vreg/slot plan
  (check-asm-bindings! who vreg-hash slot-hash (rt-function-body f))

  (define taken-list
    (sort (for/list ([id (in-hash-keys taken)]) id) <))
  (storage-plan-function
   (rt-function-id f)
   (vector-length params)
   ret
   sret?
   (list->vector (reverse vregs-rev))
   (list->vector (reverse slots-rev))
   param-records
   taken-list))

;; ---------------------------------------------------------------------------
;; program pass

(define (compute-storage-plan-function f)
  (plan-function 'rt-storage f))

(define (compute-storage-plan/impl typed)
  (define plans (make-hash))
  (for ([m (in-vector (rt-program-modules typed))])
    (for ([f (in-vector (rt-module-functions m))])
      (hash-set! plans (rt-function-id f)
                 (plan-function 'rt-storage f))))
  (storage-program plans))

(define (compute-storage-plan typed [declared #f])
  (run-rt-pass (lambda () (compute-storage-plan/impl typed))))
