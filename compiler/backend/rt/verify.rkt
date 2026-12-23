#lang racket/base

;; LIR structural/type/operand verification (pre-assignment).
;;
;; Returns (values lir '()) on success or (values #f diagnostics) on the first
;; invariant violation.  Final/located LIR has a separate check once assignment
;; and materialization exist.

(provide verify-lir-program
         verify-located-program)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "analyzer.rkt"
         "assign.rkt")

(define current-verify-loc (make-parameter #f))

(define (verify-loc* loc)
  (or loc (origin 'rt-verify 'unknown #f)))

(define (vfail fmt . args)
  (rt-error 'rt-verify (apply format fmt args)
            (verify-loc* (current-verify-loc))))

(define (expect pred who v)
  (unless (pred v)
    (vfail "~a: invalid value ~s" who v))
  v)

(define (concrete-type? t)
  (cond
    [(ivar? t) #f]
    [(symbol? t) (and (memq t rt-primitive-type-names) #t)]
    [(ptr-type? t) (concrete-type? (ptr-type-elem t))]
    [(array-type? t)
     (and (concrete-type? (array-type-elem t))
          (exact-integer? (array-type-count t))
          (> (array-type-count t) 0))]
    [(lambda-ptr-type? t)
     (and (vector? (lambda-ptr-type-params t))
          (for/and ([p (in-vector (lambda-ptr-type-params t))])
            (concrete-type? p))
          (concrete-type? (lambda-ptr-type-ret t)))]
    [(struct-type? t) (not (eq? (struct-type-id t) #f))]
    [else #f]))

(define (contains-struct? t)
  (cond
    [(struct-type? t) #t]
    [(ptr-type? t) (contains-struct? (ptr-type-elem t))]
    [(array-type? t) (contains-struct? (array-type-elem t))]
    [(lambda-ptr-type? t)
     (or (for/or ([p (in-vector (lambda-ptr-type-params t))])
           (contains-struct? p))
         (contains-struct? (lambda-ptr-type-ret t)))]
    [else #f]))

(define (scalar-reg-type? t)
  (and (rt-scalar-type? t)
       (not (memq t '(void never)))))
(define (scalar-mem-type? t) (scalar-reg-type? t))
(define (aggregate-type? t) (rt-aggregate-type? t))

(define (known-size-align t)
  (and (not (contains-struct? t))
       (call-with-values (lambda () (type-size-align t (lambda (_tid) #f)))
         cons)))

(define (power-of-two? n)
  (and (exact-integer? n) (> n 0) (= (bitwise-and n (sub1 n)) 0)))

(define (validate-type who t #:allow-void? [allow-void? #f]
                        #:allow-never? [allow-never? #f])
  (unless (concrete-type? t)
    (vfail "~a: non-concrete/unknown type ~s" who t))
  (unless (or allow-void? (not (eq? t 'void)))
    (vfail "~a: void type not allowed" who))
  (unless (or allow-never? (not (eq? t 'never)))
    (vfail "~a: never type not allowed" who))
  t)

;; ---------------------------------------------------------------------------
;; program / function / slot / global checks

(define (normalize-program program)
  (unless (lir-program? program)
    (vfail "expected lir-program, got ~s" program))
  (unless (or (symbol? (lir-program-entry program))
              (string? (lir-program-entry program)))
    (vfail "program entry must be a symbol/string, got ~s"
           (lir-program-entry program)))
  (unless (vector? (lir-program-functions program))
    (vfail "program functions must be a vector"))
  (unless (vector? (lir-program-globals program))
    (vfail "program globals must be a vector"))
  program)

(define (collect-function-names program)
  (define names (make-hash))
  (for ([f (in-vector (lir-program-functions program))])
    (unless (lir-function? f)
      (vfail "program contains non-function: ~s" f))
    (define name (lir-function-name f))
    (unless (or (symbol? name) (string? name))
      (vfail "function name must be symbol/string, got ~s" name))
    (when (hash-has-key? names name)
      (vfail "duplicate function name: ~a" name))
    (hash-set! names name #t))
  (unless (hash-has-key? names (lir-program-entry program))
    (vfail "entry function ~a is not defined" (lir-program-entry program)))
  names)

(define (collect-global-labels program)
  (define labels (make-hash))
  (for ([g (in-vector (lir-program-globals program))] [i (in-naturals)])
    (parameterize ([current-verify-loc
                    (verify-loc* (and (lir-global? g) (lir-global-loc g)))])
    (unless (lir-global? g)
      (vfail "program contains non-global: ~s" g))
    (define label (lir-global-label g))
    (unless (or (symbol? label) (string? label))
      (vfail "global label must be symbol/string, got ~s" label))
    (when (hash-has-key? labels label)
      (vfail "duplicate global label: ~a" label))
    (validate-type (format "global ~a" label) (lir-global-type g))
    (define size (lir-global-size g))
    (define align (lir-global-align g))
    (unless (and (exact-integer? size) (>= size 0))
      (vfail "global ~a has invalid size ~s" label size))
    (unless (power-of-two? align)
      (vfail "global ~a has invalid alignment ~s" label align))
    (let ([kv (known-size-align (lir-global-type g))])
      (when kv
        (let ([ksize (car kv)] [kalign (cdr kv)])
          (unless (= size ksize)
            (vfail "global ~a size ~a does not match type size ~a"
                   label size ksize))
          (unless (= align kalign)
            (vfail "global ~a align ~a does not match type align ~a"
                   label align kalign)))))
    (unless (memq (lir-global-section g) '(data bss rodata))
      (vfail "global ~a has invalid section ~s" label
             (lir-global-section g)))
    (unless (memq (lir-global-init-kind g)
                  '(static-bytes loader-zero runtime-init undefined))
      (vfail "global ~a has invalid init-kind ~s" label
             (lir-global-init-kind g)))
    (hash-set! labels label #t)))
  labels)

(define (validate-slots! fn slot-kinds)
  (define slots (lir-function-slots fn))
  (unless (vector? slots)
    (vfail "function ~a slots must be a vector" (lir-function-name fn)))
  (define n (vector-length slots))
  (for ([s (in-vector slots)] [i (in-naturals)])
    (parameterize ([current-verify-loc
                    (verify-loc* (and (lir-slot? s) (lir-slot-loc s)))])
    (unless (lir-slot? s)
      (vfail "function ~a slot ~a is not a lir-slot" (lir-function-name fn) i))
    (unless (= (lir-slot-id s) i)
      (vfail "function ~a slot id ~a is not dense at index ~a"
             (lir-function-name fn) (lir-slot-id s) i))
    (unless (memq (lir-slot-kind s)
                  '(param local aggregate sret spill temp))
      (vfail "function ~a slot ~a has invalid kind ~s"
             (lir-function-name fn) i (lir-slot-kind s)))
    (validate-type (format "function ~a slot ~a" (lir-function-name fn) i)
                   (lir-slot-type s))
    (define size (lir-slot-size s))
    (define align (lir-slot-align s))
    (unless (and (exact-integer? size) (>= size 0))
      (vfail "function ~a slot ~a has invalid size ~s"
             (lir-function-name fn) i size))
    (unless (power-of-two? align)
      (vfail "function ~a slot ~a has invalid align ~s"
             (lir-function-name fn) i align))
    (let ([kv (known-size-align (lir-slot-type s))])
      (when kv
        (unless (= size (car kv))
          (vfail "function ~a slot ~a size ~a does not match type size ~a"
                 (lir-function-name fn) i size (car kv)))
        (unless (= align (cdr kv))
          (vfail "function ~a slot ~a align ~a does not match type align ~a"
                 (lir-function-name fn) i align (cdr kv)))))
    (hash-set! slot-kinds i (lir-slot-kind s)))))

;; ---------------------------------------------------------------------------
;; operands

(define (validate-operand op ctx where)
  (define vregs (context-vregs ctx))
  (define slots (context-slots ctx))
  (define globals (context-globals ctx))
  (define labels (context-block-labels ctx))
  (define funcs (context-function-names ctx))
  (cond
    [(lir-vreg? op)
     (define id (lir-vreg-id op))
     (unless (and (exact-nonnegative-integer? id) (< id vregs))
       (vfail "~a: vreg ~a out of range 0..~a" where id (sub1 vregs)))]
    [(lir-imm? op)
     (unless (exact-integer? (lir-imm-value op))
       (vfail "~a: immediate must be an exact integer, got ~s"
              where (lir-imm-value op)))]
    [(lir-preg? op)
     (vfail "~a: physical register ~a in pre-assignment LIR"
            where (lir-preg-name op))]
    [(lir-slot-op? op)
     (define id (lir-slot-op-id op))
     (unless (and (exact-nonnegative-integer? id) (hash-has-key? slots id))
       (vfail "~a: slot ~a does not exist" where id))]
    [(lir-global-op? op)
     (define lbl (lir-global-op-label op))
     (unless (hash-has-key? globals lbl)
       (vfail "~a: unknown global label ~a" where lbl))]
    [(lir-label-op? op)
     (define lbl (lir-label-op-label op))
     (unless (hash-has-key? labels lbl)
       (vfail "~a: unknown block label ~a" where lbl))]
    [(lir-code-ref? op)
     (define fn (lir-code-ref-function-id op))
     (unless (hash-has-key? funcs fn)
       (vfail "~a: code-ref to unknown function ~a" where fn))]
    [else
     (vfail "~a: invalid operand ~s" where op)]))

(define (validate-vreg-operand op ctx where)
  (validate-operand op ctx where)
  (unless (lir-vreg? op)
    (vfail "~a: expected vreg operand, got ~s" where op)))

(define (validate-call-arg arg i ctx where)
  (cond
    [(lir-call-arg-raw? arg)
     (validate-operand (lir-call-arg-raw-operand arg) ctx where)
     (define ty (lir-call-arg-raw-type arg))
     (validate-type where ty)
     (unless (scalar-reg-type? ty)
       (vfail "~a: raw call arg type must be scalar, got ~s" where ty))
     (unless (= (lir-call-arg-raw-index arg) i)
       (vfail "~a: call arg index ~a out of sequence (expected ~a)"
              where (lir-call-arg-raw-index arg) i))
     (define width (lir-call-arg-raw-width arg))
     (define align (lir-call-arg-raw-align arg))
     (unless (memq width '(1 2 4 8))
       (vfail "~a: raw call arg width must be 1/2/4/8, got ~s" where width))
     (unless (power-of-two? align)
       (vfail "~a: raw call arg align invalid ~s" where align))
     (let ([kv (known-size-align ty)])
       (when kv
         (unless (= width (car kv))
           (vfail "~a: raw call arg width ~a does not match type ~s size ~a"
                  where width ty (car kv)))
         (unless (= align (cdr kv))
           (vfail "~a: raw call arg align ~a does not match type ~s align ~a"
                  where align ty (cdr kv)))))]
    [(lir-call-arg-aggregate? arg)
     (validate-operand (lir-call-arg-aggregate-addr-operand arg) ctx where)
     (define ty (lir-call-arg-aggregate-type arg))
     (validate-type where ty)
     (unless (aggregate-type? ty)
       (vfail "~a: aggregate call arg type must be aggregate, got ~s" where ty))
     (unless (= (lir-call-arg-aggregate-index arg) i)
       (vfail "~a: call arg index ~a out of sequence (expected ~a)"
              where (lir-call-arg-aggregate-index arg) i))
     (unless (and (exact-integer? (lir-call-arg-aggregate-size arg))
                  (>= (lir-call-arg-aggregate-size arg) 0))
       (vfail "~a: aggregate call arg size invalid ~s"
              where (lir-call-arg-aggregate-size arg)))
     (unless (power-of-two? (lir-call-arg-aggregate-align arg))
       (vfail "~a: aggregate call arg align invalid ~s"
              where (lir-call-arg-aggregate-align arg)))
     (let ([kv (known-size-align ty)])
       (when kv
         (unless (= (lir-call-arg-aggregate-size arg) (car kv))
           (vfail "~a: aggregate call arg size mismatch for type ~s" where ty))
         (unless (= (lir-call-arg-aggregate-align arg) (cdr kv))
           (vfail "~a: aggregate call arg align mismatch for type ~s" where ty))))]
    [else
     (vfail "~a: invalid call argument ~s" where arg)]))

(define (call-arg-type arg)
  (cond
    [(lir-call-arg-raw? arg) (lir-call-arg-raw-type arg)]
    [(lir-call-arg-aggregate? arg) (lir-call-arg-aggregate-type arg)]
    [else #f]))

(define (function-signature fn)
  (define slots (lir-function-slots fn))
  (rt-signature
   (for/vector ([i (in-range (lir-function-nparams fn))])
     (lir-slot-type (vector-ref slots i)))
   (lir-function-ret-type fn)))

(define (validate-call-shape args sret ret-ty dst ctx where
                             #:sig [sig #f])
  (unless (vector? args)
    (vfail "~a: call args must be a vector" where))
  ;; Validate each arg before comparing types so malformed args produce a
  ;; structural diagnostic rather than a confusing type mismatch.
  (for ([arg (in-vector args)] [i (in-naturals)])
    (validate-call-arg arg i ctx where))
  (when sig
    (define params (rt-signature-param-types sig))
    (unless (= (vector-length args) (vector-length params))
      (vfail "~a: expected ~a call args, got ~a"
             where (vector-length params) (vector-length args)))
    (for ([arg (in-vector args)] [pty (in-vector params)] [i (in-naturals)])
      (define aty (call-arg-type arg))
      (unless (rt-type=? aty pty)
        (vfail "~a: call arg ~a type ~s does not match signature param ~s"
               where i aty pty))))
  (when (aggregate-type? ret-ty)
    (unless sret
      (vfail "~a: aggregate-returning call requires sret operand" where))
    (validate-operand sret ctx where)
    (unless (eq? dst #f)
      (vfail "~a: aggregate-returning call must not have a scalar dst" where)))
  (when (not (aggregate-type? ret-ty))
    (when sret
      (vfail "~a: non-aggregate call must not have sret operand" where)))
  (cond
    [(or (eq? ret-ty 'void) (eq? ret-ty 'never))
     (unless (eq? dst #f)
       (vfail "~a: void/never call must not have a dst" where))]
    [(aggregate-type? ret-ty) (void)]
    [else
     (when dst
       (validate-vreg-operand dst ctx where))]))

;; ---------------------------------------------------------------------------
;; instructions / terminators

(define (validate-asm-desc desc ctx where slot-kinds)
  (unless (lir-asm-descriptor? desc)
    (vfail "~a: asm descriptor invalid ~s" where desc))
  (define binds (lir-asm-descriptor-bindings desc))
  (define fixed (lir-asm-descriptor-fixed desc))
  (define effects (lir-asm-descriptor-effects desc))
  (define instrs (lir-asm-descriptor-instrs desc))
  (unless (vector? binds)
    (vfail "~a: asm bindings must be a vector" where))
  (define names (make-hash))
  (for ([b (in-vector binds)])
    (define bwhere (format "~a asm binding" where))
    (cond
      [(or (lir-asm-in? b) (lir-asm-out? b)
           (lir-asm-inout? b) (lir-asm-temp? b))
       (define vop
         (cond
           [(lir-asm-in? b) (lir-asm-in-vreg b)]
           [(lir-asm-out? b) (lir-asm-out-vreg b)]
           [(lir-asm-inout? b) (lir-asm-inout-vreg b)]
           [else (lir-asm-temp-vreg b)]))
       (validate-vreg-operand vop ctx bwhere)
       (define nm
         (cond
           [(lir-asm-in? b) (lir-asm-in-asm-name b)]
           [(lir-asm-out? b) (lir-asm-out-asm-name b)]
           [(lir-asm-inout? b) (lir-asm-inout-asm-name b)]
           [else (lir-asm-temp-asm-name b)]))
       (unless (symbol? nm)
         (vfail "~a: asm binding name must be a symbol, got ~s" bwhere nm))
       (when (hash-has-key? names nm)
         (vfail "~a: duplicate asm binding name ~a" where nm))
       (hash-set! names nm #t)
       (define ty
         (cond
           [(lir-asm-in? b) (lir-asm-in-type b)]
           [(lir-asm-out? b) (lir-asm-out-type b)]
           [(lir-asm-inout? b) (lir-asm-inout-type b)]
           [else (lir-asm-temp-type b)]))
       (validate-type bwhere ty)
       (unless (scalar-reg-type? ty)
         (vfail "~a: asm binding type must be scalar, got ~s" bwhere ty))]
      [else
       (vfail "~a: invalid asm binding ~s" where b)]))
  (unless (vector? fixed)
    (vfail "~a: asm fixed-regs must be a vector" where))
  (for ([fr (in-vector fixed)])
    (unless (lir-asm-fixed? fr)
      (vfail "~a: invalid asm fixed-reg ~s" where fr))
    (validate-vreg-operand (lir-asm-fixed-vreg fr) ctx
                           (format "~a fixed-reg" where))
    (unless (symbol? (lir-asm-fixed-preg fr))
      (vfail "~a: asm fixed-reg preg must be a symbol" where)))
  (unless (list? effects)
    (vfail "~a: asm effects must be a list" where))
  (unless (vector? instrs)
    (vfail "~a: asm instrs must be a vector" where))
  (for ([ins (in-vector instrs)])
    (unless (lir-asm-instr? ins)
      (vfail "~a: invalid asm raw instruction ~s" where ins))
    (unless (symbol? (lir-asm-instr-op ins))
      (vfail "~a: asm opcode must be a symbol, got ~s"
             where (lir-asm-instr-op ins)))
    (unless (vector? (lir-asm-instr-operands ins))
      (vfail "~a: asm raw operands must be a vector" where))))

(define (validate-instr inst ctx where slot-kinds defs-seen)
  (define (op x) (validate-operand x ctx where))
  (define (vop x) (validate-vreg-operand x ctx where))
  (define (vtype t label)
    (validate-type (format "~a ~a" where label) t)
    (unless (scalar-reg-type? t)
      (vfail "~a: ~a type must be scalar, got ~s" where label t)))
  (define (check-op-in syms v what)
    (unless (memq v syms)
      (vfail "~a: invalid ~a ~s" where what v)))
  (cond
    [(lir-param? inst)
     (vop (lir-param-dst inst))
     (define idx (lir-param-index inst))
     (unless (and (exact-integer? idx)
                  (>= idx 0)
                  (< idx (vctx-nparams ctx)))
       (vfail "~a: parameter index ~s out of range" where idx))]
    [(lir-const? inst)
     (vop (lir-const-dst inst))
     (unless (exact-integer? (lir-const-value inst))
       (vfail "~a: const value must be exact integer, got ~s"
              where (lir-const-value inst)))]
    [(lir-mov? inst)
     (vop (lir-mov-dst inst))
     (op (lir-mov-src inst))]
    [(lir-unop? inst)
     (vop (lir-unop-dst inst))
     (op (lir-unop-src inst))
     (vtype (lir-unop-type inst) "unop")
     (check-op-in '(neg bnot lnot) (lir-unop-op inst) "unop")]
    [(lir-binop? inst)
     (vop (lir-binop-dst inst))
     (op (lir-binop-a inst))
     (op (lir-binop-b inst))
     (vtype (lir-binop-type inst) "binop")
     (check-op-in '(+ - * / rem band bor bxor shl shr sar
                    land lor = != < <= > >=)
                  (lir-binop-op inst) "binop")]
    [(lir-cast? inst)
     (vop (lir-cast-dst inst))
     (op (lir-cast-src inst))
     (check-op-in '(truncate zext sext bitcast) (lir-cast-op inst) "cast")
     (validate-type (format "~a cast source" where) (lir-cast-src-type inst))
     (validate-type (format "~a cast target" where) (lir-cast-dst-type inst))
     (for ([t (list (lir-cast-src-type inst) (lir-cast-dst-type inst))])
       (unless (scalar-reg-type? t)
         (vfail "~a: cast type must be scalar, got ~s" where t)))]
    [(lir-load? inst)
     (vop (lir-load-dst inst))
     (op (lir-load-addr inst))
     (define ty (lir-load-type inst))
     (validate-type (format "~a load" where) ty)
     (unless (scalar-mem-type? ty)
       (vfail "~a: load type must be scalar raw type, got ~s" where ty))
     (unless (exact-integer? (lir-load-offset inst))
       (vfail "~a: load offset must be an exact integer" where))]
    [(lir-store? inst)
     (op (lir-store-value inst))
     (op (lir-store-addr inst))
     (define ty (lir-store-type inst))
     (validate-type (format "~a store" where) ty)
     (unless (scalar-mem-type? ty)
       (vfail "~a: store type must be scalar raw type, got ~s" where ty))
     (unless (exact-integer? (lir-store-offset inst))
       (vfail "~a: store offset must be an exact integer" where))]
    [(lir-global-load? inst)
     (vop (lir-global-load-dst inst))
     (define lbl (lir-global-load-global inst))
     (unless (hash-has-key? (context-globals ctx) lbl)
       (vfail "~a: unknown global ~a" where lbl))
     (define ty (lir-global-load-type inst))
     (validate-type (format "~a global-load" where) ty)
     (unless (scalar-mem-type? ty)
       (vfail "~a: global-load type must be scalar, got ~s" where ty))]
    [(lir-global-store? inst)
     (define lbl (lir-global-store-global inst))
     (unless (hash-has-key? (context-globals ctx) lbl)
       (vfail "~a: unknown global ~a" where lbl))
     (op (lir-global-store-value inst))
     (define ty (lir-global-store-type inst))
     (validate-type (format "~a global-store" where) ty)
     (unless (scalar-mem-type? ty)
       (vfail "~a: global-store type must be scalar, got ~s" where ty))]
    [(lir-addr-of? inst)
     (vop (lir-addr-of-dst inst))
     (define target (lir-addr-of-target inst))
     (unless (or (lir-slot-op? target) (lir-global-op? target)
                 (lir-code-ref? target) (lir-label-op? target))
       (vfail "~a: addr-of target must be slot/global/code-ref/label, got ~s"
              where target))
     (validate-operand target ctx where)]
    [(lir-copy-bytes? inst)
     (op (lir-copy-bytes-dst-addr inst))
     (op (lir-copy-bytes-src-addr inst))
     (unless (and (exact-integer? (lir-copy-bytes-size inst))
                  (>= (lir-copy-bytes-size inst) 0))
       (vfail "~a: copy-bytes size invalid ~s" where
              (lir-copy-bytes-size inst)))]
    [(lir-zero-bytes? inst)
     (op (lir-zero-bytes-dst-addr inst))
     (unless (and (exact-integer? (lir-zero-bytes-size inst))
                  (>= (lir-zero-bytes-size inst) 0))
       (vfail "~a: zero-bytes size invalid ~s" where
              (lir-zero-bytes-size inst)))]
    [(lir-call? inst)
     (define callee (lir-call-callee inst))
     (define callee-fn (hash-ref (context-function-table ctx) callee #f))
     (unless callee-fn
       (vfail "~a: call to undefined function ~a" where callee))
     (define args (lir-call-args inst))
     (validate-call-shape args (lir-call-sret inst)
                          (lir-function-ret-type callee-fn)
                          (lir-call-dst inst) ctx where
                          #:sig (function-signature callee-fn))]
    [(lir-call-ptr? inst)
     (op (lir-call-ptr-target inst))
     (define sig (lir-call-ptr-sig inst))
     (unless (rt-signature? sig)
       (vfail "~a: call-ptr signature invalid ~s" where sig))
     (validate-type (format "~a call-ptr return" where)
                    (rt-signature-ret sig))
     (for ([p (in-vector (rt-signature-param-types sig))])
       (validate-type (format "~a call-ptr param" where) p))
     (validate-call-shape (lir-call-ptr-args inst)
                          (lir-call-ptr-sret inst)
                          (rt-signature-ret sig)
                          (lir-call-ptr-dst inst) ctx where
                          #:sig sig)]
    [(lir-asm? inst)
     (validate-asm-desc (lir-asm-desc inst) ctx where slot-kinds)
     ;; Trigger the shared asm analyzer now so invalid direction/effects/fixed
     ;; are reported during verify.
     (void (analyze-instr inst))]
    [else
     (vfail "~a: invalid instruction ~s" where inst)])
  (let ([info (analyze-instr inst)])
    (for ([v (in-list (inst-info-defs info))])
      (vector-set! defs-seen v #t))
    (for ([v (in-list (inst-info-uses info))])
      (unless (< v (vector-length defs-seen))
        (vfail "~a: analyzer produced out-of-range use vreg ~a" where v)))))

(define (validate-term term ctx where)
  (define (op x) (validate-operand x ctx where))
  (cond
    [(term-jump? term)
     (define lbl (term-jump-target term))
     (unless (hash-has-key? (context-block-labels ctx) lbl)
       (vfail "~a: jump to unknown block ~a" where lbl))]
    [(term-branch? term)
     (define lbl-t (term-branch-true-label term))
     (define lbl-f (term-branch-false-label term))
     (unless (hash-has-key? (context-block-labels ctx) lbl-t)
       (vfail "~a: branch to unknown block ~a" where lbl-t))
     (unless (hash-has-key? (context-block-labels ctx) lbl-f)
       (vfail "~a: branch to unknown block ~a" where lbl-f))
     (op (term-branch-a term))
     (op (term-branch-b term))
     (unless (memq (term-branch-op term)
                   '(beq bne blt bge bltu bgeu))
       (vfail "~a: invalid branch op ~s" where (term-branch-op term)))]
    [(term-ret? term)
     (define ret-ty (context-ret-type ctx))
     (when (eq? ret-ty 'never)
       (vfail "~a: function returning never must not have a normal ret" where))
     (cond
       [(eq? ret-ty 'void)
        (when (term-ret-value term)
          (vfail "~a: void return must not carry a value" where))]
       [(aggregate-type? ret-ty)
        (when (term-ret-value term)
          (vfail "~a: aggregate return must use sret, not ret value" where))]
       [else
        (when (not (term-ret-value term))
          (vfail "~a: scalar return is missing its value" where))
        (validate-operand (term-ret-value term) ctx where)])]
    [(term-unreachable? term) (void)]
    [(term-tailcall? term)
     (define callee (term-tailcall-callee term))
     (define callee-fn (hash-ref (context-function-table ctx) callee #f))
     (unless callee-fn
       (vfail "~a: tailcall to undefined function ~a" where callee))
     (define callee-ret (lir-function-ret-type callee-fn))
     (unless (rt-type=? callee-ret (context-ret-type ctx))
       (vfail "~a: tailcall return type ~s does not match caller return ~s"
              where callee-ret (context-ret-type ctx)))
     (validate-call-shape (term-tailcall-args term)
                          (term-tailcall-sret term)
                          callee-ret #f ctx where
                          #:sig (function-signature callee-fn))]
    [(term-tailcall-ptr? term)
     (op (term-tailcall-ptr-target term))
     (define sig (term-tailcall-ptr-sig term))
     (unless (rt-signature? sig)
       (vfail "~a: tailcall-ptr signature invalid ~s" where sig))
     (unless (rt-type=? (rt-signature-ret sig) (context-ret-type ctx))
       (vfail "~a: tailcall-ptr return type ~s does not match caller return ~s"
              where (rt-signature-ret sig) (context-ret-type ctx)))
     (validate-call-shape (term-tailcall-ptr-args term)
                          (term-tailcall-ptr-sret term)
                          (rt-signature-ret sig)
                          #f ctx where #:sig sig)]
    [else
     (vfail "~a: invalid terminator ~s" where term)])
  ;; run analyzer on terminator too (validates branch/ret/tailcall operands)
  (void (analyze-term term)))

;; ---------------------------------------------------------------------------
;; function context

(struct vctx
  (vregs slots globals block-labels function-names function-table
   nparams ret-type)
  #:transparent)

(define (context-vregs c) (vctx-vregs c))
(define (context-slots c) (vctx-slots c))
(define (context-globals c) (vctx-globals c))
(define (context-block-labels c) (vctx-block-labels c))
(define (context-function-names c) (vctx-function-names c))
(define (context-function-table c) (vctx-function-table c))
(define (context-nparams c) (vctx-nparams c))
(define (context-ret-type c) (vctx-ret-type c))

(define (validate-function fn global-labels func-names func-table)
  (parameterize ([current-verify-loc
                  (verify-loc* (lir-function-loc fn))])
  (define name (lir-function-name fn))
  (define nparams (lir-function-nparams fn))
  (unless (and (exact-nonnegative-integer? nparams) (>= nparams 0))
    (vfail "function ~a has invalid nparams ~s" name nparams))
  (define ret (lir-function-ret-type fn))
  (validate-type (format "function ~a return" name) ret
                 #:allow-never? #t #:allow-void? #t)
  (define nvregs (lir-function-nvregs fn))
  (unless (and (exact-nonnegative-integer? nvregs) (>= nvregs 0))
    (vfail "function ~a has invalid nvregs ~s" name nvregs))
  (define sret? (lir-function-sret-param? fn))
  (unless (eq? sret? (aggregate-type? ret))
    (vfail "function ~a sret-param? ~a must match aggregate return type ~s"
           name sret? ret))

  (define slot-kinds (make-hash))
  (validate-slots! fn slot-kinds)
  (define nslots (vector-length (lir-function-slots fn)))
  (when (< nslots nparams)
    (vfail "function ~a has ~a slots but ~a parameters" name nslots nparams))
  (for ([i (in-range nparams)])
    (unless (eq? (hash-ref slot-kinds i #f) 'param)
      (vfail "function ~a param slot ~a must have kind param" name i)))
  (define slots (lir-function-slots fn))
  (when sret?
    (define idx nparams)
    (when (>= idx nslots)
      (vfail "function ~a missing hidden sret slot" name))
    (define ss (vector-ref slots idx))
    (unless (eq? (lir-slot-kind ss) 'sret)
      (vfail "function ~a hidden sret slot must follow source params" name))
    (unless (rt-type=? (lir-slot-type ss) (ptr-type ret))
      (vfail "function ~a sret slot type ~s must be (ptr ~s)"
             name (lir-slot-type ss) ret)))

  (define blocks (lir-function-blocks fn))
  (unless (and (vector? blocks) (> (vector-length blocks) 0))
    (vfail "function ~a must have at least one block" name))
  (define block-labels (make-hash))
  (for ([b (in-vector blocks)] [i (in-naturals)])
    (unless (lir-block? b)
      (vfail "function ~a block ~a is not a lir-block" name i))
    (define lbl (lir-block-label b))
    (when (hash-has-key? block-labels lbl)
      (vfail "function ~a duplicate block label ~a" name lbl))
    (hash-set! block-labels lbl #t)
    (unless (vector? (lir-block-instrs b))
      (vfail "function ~a block ~a instrs must be a vector" name lbl))
    (unless (lir-terminator? (lir-block-term b))
      (vfail "function ~a block ~a lacks a valid terminator" name lbl))
    (when (lir-instruction? (lir-block-term b))
      (vfail "function ~a block ~a terminator is an instruction" name lbl)))

  (define ctx (vctx nvregs slot-kinds global-labels block-labels
                    func-names func-table nparams ret))
  (define defs-seen (make-vector nvregs #f))
  (for ([b (in-vector blocks)])
    (define lbl (lir-block-label b))
    (for ([inst (in-vector (lir-block-instrs b))] [i (in-naturals)])
      (parameterize ([current-verify-loc
                      (verify-loc* (and (lir-instruction? inst)
                                        (or (lir-instruction-loc inst)
                                            (lir-function-loc fn))))])
      (unless (lir-instruction? inst)
        (vfail "function ~a block ~a item ~a is not an instruction" name lbl i))
      (validate-instr inst ctx
                      (format "function ~a block ~a inst ~a" name lbl i)
                      slot-kinds defs-seen)))
    (parameterize ([current-verify-loc
                    (verify-loc* (or (lir-terminator-loc (lir-block-term b))
                                     (lir-function-loc fn)))])
      (validate-term (lir-block-term b) ctx
                     (format "function ~a block ~a terminator" name lbl))))

  ;; Every dense vreg must be defined somewhere in reachable code.
  (for ([i (in-range nvregs)])
    (unless (vector-ref defs-seen i)
      (vfail "function ~a vreg ~a has no definition" name i)))
  (void)))

(define (verify-lir-program/impl program)
  (normalize-program program)
  (define func-names (collect-function-names program))
  (define global-labels (collect-global-labels program))
  (define func-table (make-hash))
  (for ([f (in-vector (lir-program-functions program))])
    (hash-set! func-table (lir-function-name f) f))
  (for ([f (in-vector (lir-program-functions program))])
    (validate-function f global-labels func-names func-table))
  program)

(define (verify-lir-program program)
  (run-rt-pass (lambda () (verify-lir-program/impl program))))


;; ---------------------------------------------------------------------------
;; located/final LIR verification

(define (located-operand-valid? op fn globals funcs #:final? final?)
  (define slots (lir-function-slots fn))
  (define nslots (vector-length slots))
  (cond
    [(lir-vreg? op) (vfail "located LIR still contains vreg ~a" (lir-vreg-id op))]
    [(lir-imm? op)
     (unless (exact-integer? (lir-imm-value op))
       (vfail "located LIR immediate must be exact integer, got ~s"
              (lir-imm-value op)))]
    [(lir-preg? op)
     (define nm (lir-preg-name op))
     (unless (symbol? nm)
       (vfail "located physical register name must be a symbol, got ~s" nm))
     (unless (riscv64-register-name? nm)
       (vfail "unknown physical register ~s" nm))]
    [(lir-slot-op? op)
     (define id (lir-slot-op-id op))
     (unless (and (exact-nonnegative-integer? id) (< id nslots))
       (vfail "located slot ~a does not exist (0..~a)" id (sub1 nslots)))]
    [(lir-global-op? op)
     (unless (hash-has-key? globals (lir-global-op-label op))
       (vfail "located LIR references unknown global ~a"
              (lir-global-op-label op)))]
    [(lir-label-op? op)
     (unless (symbol? (lir-label-op-label op))
       (vfail "located label operand must be symbol"))]
    [(lir-code-ref? op)
     (unless (hash-has-key? funcs (lir-code-ref-function-id op))
       (vfail "located LIR code-ref to unknown function ~a"
              (lir-code-ref-function-id op)))]
    [else (vfail "invalid located operand ~s" op)])
  (when final?
    ;; Located-final raw asm must not contain asm names/vregs; bindings/fixed
    ;; descriptors are checked at the asm instruction level.
    (when (lir-vreg? op)
      (vfail "final LIR contains vreg operand ~s" op))))

(define (check-located-operand op fn globals funcs #:final? final? where)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (vfail "~a: ~a" where (exn-message e)))])
    (located-operand-valid? op fn globals funcs #:final? final?)))

(define (validate-located-instr where inst fn globals funcs #:final? final?)
  (define (op x) (when x (check-located-operand x fn globals funcs
                                             #:final? final? where)))
  (define (opt-op x) (when x (op x)))
  (define (arg-op a)
    (cond
      [(lir-call-arg-raw? a) (op (lir-call-arg-raw-operand a))]
      [(lir-call-arg-aggregate? a)
       (op (lir-call-arg-aggregate-addr-operand a))]
      [else (vfail "~a: invalid call arg ~s" where a)]))
  (define (case-op opv syms what)
    (unless (memq opv syms)
      (vfail "~a: invalid ~a ~s" where what opv)))
  (cond
    [(lir-param? inst) (op (lir-param-dst inst))]
    [(lir-const? inst) (op (lir-const-dst inst))]
    [(lir-mov? inst) (op (lir-mov-dst inst)) (op (lir-mov-src inst))]
    [(lir-unop? inst)
     (op (lir-unop-dst inst)) (op (lir-unop-src inst))
     (case-op (lir-unop-op inst) '(neg bnot lnot) "unop")]
    [(lir-binop? inst)
     (op (lir-binop-dst inst)) (op (lir-binop-a inst)) (op (lir-binop-b inst))
     (case-op (lir-binop-op inst)
              '(+ - * / rem band bor bxor shl shr sar land lor = != < <= > >=)
              "binop")]
    [(lir-cast? inst)
     (op (lir-cast-dst inst)) (op (lir-cast-src inst))
     (case-op (lir-cast-op inst) '(truncate zext sext bitcast) "cast")]
    [(lir-load? inst)
     (op (lir-load-dst inst)) (op (lir-load-addr inst))
     (unless (exact-integer? (lir-load-offset inst))
       (vfail "~a: load offset must be exact integer" where))]
    [(lir-store? inst)
     (op (lir-store-value inst)) (op (lir-store-addr inst))
     (unless (exact-integer? (lir-store-offset inst))
       (vfail "~a: store offset must be exact integer" where))]
    [(lir-global-load? inst)
     (op (lir-global-load-dst inst))
     (unless (hash-has-key? globals (lir-global-load-global inst))
       (vfail "~a: unknown global ~a" where (lir-global-load-global inst)))]
    [(lir-global-store? inst)
     (op (lir-global-store-value inst))
     (unless (hash-has-key? globals (lir-global-store-global inst))
       (vfail "~a: unknown global ~a" where (lir-global-store-global inst)))]
    [(lir-addr-of? inst)
     (op (lir-addr-of-dst inst)) (op (lir-addr-of-target inst))]
    [(lir-copy-bytes? inst)
     (op (lir-copy-bytes-dst-addr inst)) (op (lir-copy-bytes-src-addr inst))
     (unless (and (exact-integer? (lir-copy-bytes-size inst))
                  (>= (lir-copy-bytes-size inst) 0))
       (vfail "~a: invalid copy-bytes size" where))]
    [(lir-zero-bytes? inst)
     (op (lir-zero-bytes-dst-addr inst))
     (unless (and (exact-integer? (lir-zero-bytes-size inst))
                  (>= (lir-zero-bytes-size inst) 0))
       (vfail "~a: invalid zero-bytes size" where))]
    [(lir-call? inst)
     (opt-op (lir-call-dst inst))
     (for ([a (in-vector (lir-call-args inst))])
       (arg-op a))
     (opt-op (lir-call-sret inst))
     (unless (hash-has-key? funcs (lir-call-callee inst))
       (vfail "~a: call to unknown function ~a" where
              (lir-call-callee inst)))]
    [(lir-call-ptr? inst)
     (opt-op (lir-call-ptr-dst inst))
     (op (lir-call-ptr-target inst))
     (for ([a (in-vector (lir-call-ptr-args inst))]) (arg-op a))
     (opt-op (lir-call-ptr-sret inst))]
    [(lir-asm? inst)
     (define desc (lir-asm-desc inst))
     (unless (lir-asm-descriptor? desc)
       (vfail "~a: invalid asm descriptor" where))
     (when final?
       (unless (zero? (vector-length
                       (lir-asm-descriptor-bindings desc)))
         (vfail "~a: final asm descriptor still has bindings" where))
       (unless (zero? (vector-length (lir-asm-descriptor-fixed desc)))
         (vfail "~a: final asm descriptor still has fixed-regs" where)))
     (unless final?
       (for ([b (in-vector (lir-asm-descriptor-bindings desc))])
         (define v
           (cond
             [(lir-asm-in? b) (lir-asm-in-vreg b)]
             [(lir-asm-out? b) (lir-asm-out-vreg b)]
             [(lir-asm-inout? b) (lir-asm-inout-vreg b)]
             [(lir-asm-temp? b) (lir-asm-temp-vreg b)]
             [else (vfail "~a: invalid asm binding ~s" where b)]))
         (op v))
       (for ([fr (in-vector (lir-asm-descriptor-fixed desc))])
         (unless (lir-asm-fixed? fr)
           (vfail "~a: invalid asm fixed-reg ~s" where fr))
         (op (lir-asm-fixed-vreg fr))
         (unless (symbol? (lir-asm-fixed-preg fr))
           (vfail "~a: asm fixed-reg preg must be symbol" where))))
     (for ([ri (in-vector (lir-asm-descriptor-instrs desc))])
       (unless (lir-asm-instr? ri)
         (vfail "~a: invalid raw asm instruction" where))
       (for ([raw-o (in-vector (lir-asm-instr-operands ri))])
         (when (lir-vreg? raw-o)
           (vfail "~a: raw asm operand still contains vreg" where))
         (when (and final? (lir-slot-op? raw-o))
           (vfail "~a: final raw asm operand still contains slot" where))))]
    [else (vfail "~a: invalid located instruction ~s" where inst)]))

(define (validate-located-term where term fn globals funcs #:final? final?)
  (define (op x) (when x (check-located-operand x fn globals funcs
                                             #:final? final? where)))
  (define (arg-op a)
    (cond
      [(lir-call-arg-raw? a) (op (lir-call-arg-raw-operand a))]
      [(lir-call-arg-aggregate? a)
       (op (lir-call-arg-aggregate-addr-operand a))]
      [else (vfail "~a: invalid call arg ~s" where a)]))
  (cond
    [(term-jump? term) (void)]
    [(term-branch? term)
     (op (term-branch-a term)) (op (term-branch-b term))]
    [(term-ret? term) (op (term-ret-value term))]
    [(term-unreachable? term) (void)]
    [(term-tailcall? term)
     (for ([a (in-vector (term-tailcall-args term))]) (arg-op a))
     (op (term-tailcall-sret term))
     (unless (hash-has-key? funcs (term-tailcall-callee term))
       (vfail "~a: tailcall to unknown function ~a" where
              (term-tailcall-callee term)))]
    [(term-tailcall-ptr? term)
     (op (term-tailcall-ptr-target term))
     (for ([a (in-vector (term-tailcall-ptr-args term))]) (arg-op a))
     (op (term-tailcall-ptr-sret term))]
    [else (vfail "~a: invalid located terminator ~s" where term)]))

(define (verify-located-program/impl program #:final? final?)
  (unless (located-program? program)
    (vfail "expected located-program, got ~s" program))
  (define funcs
    (for/hash ([lf (in-vector (located-program-functions program))])
      (define fn (located-function-function lf))
      (values (lir-function-name fn) fn)))
  (define globals
    (for/hash ([g (in-vector (located-program-globals program))])
      (values (lir-global-label g) g)))
  (for ([lf (in-vector (located-program-functions program))])
    (parameterize ([current-verify-loc
                    (verify-loc* (lir-function-loc
                                  (located-function-function lf)))])
    (define fn (located-function-function lf))
    (define fname (lir-function-name fn))
    (define slots (lir-function-slots fn))
    (for ([s (in-vector slots)] [i (in-naturals)])
      (parameterize ([current-verify-loc
                      (verify-loc* (or (lir-slot-loc s)
                                       (lir-function-loc fn)))])
      (unless (= (lir-slot-id s) i)
        (vfail "located function ~a slot id ~a not dense at ~a"
               fname (lir-slot-id s) i))))
    (define home (located-function-home lf))
    (unless (= (vector-length home) (lir-function-nvregs fn))
      (vfail "located function ~a home vector size mismatch" fname))
    (for ([h (in-vector home)])
      (unless (or (lir-preg? h) (lir-slot-op? h))
        (vfail "located function ~a invalid home ~s" fname h)))
    (for ([b (in-vector (lir-function-blocks fn))])
      (define lbl (lir-block-label b))
      (for ([inst (in-vector (lir-block-instrs b))] [ii (in-naturals)])
        (parameterize ([current-verify-loc
                        (verify-loc* (or (lir-instruction-loc inst)
                                         (lir-function-loc fn)))])
        (validate-located-instr
         (format "located ~a block ~a inst ~a" fname lbl ii)
         inst fn globals funcs #:final? final?)))
      (parameterize ([current-verify-loc
                      (verify-loc* (or (lir-terminator-loc (lir-block-term b))
                                       (lir-function-loc fn)))])
        (validate-located-term
         (format "located ~a block ~a terminator" fname lbl)
         (lir-block-term b) fn globals funcs #:final? final?)))))
  program)

(define (verify-located-program program #:final? [final? #f])
  (run-rt-pass
   (lambda () (verify-located-program/impl program #:final? final?))))
