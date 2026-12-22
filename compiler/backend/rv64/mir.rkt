#lang racket/base

;; Explicit rv64 mid-level IR (MIR).
;;
;; Lowering the rt AST to MIR removes AST-object identity, source names and
;; implicit codegen temporaries: every value lives in an explicit virtual slot
;; with a slot class, and every instruction names its slot operands.  Liveness
;; and physical slot allocation operate on this explicit def/use form.

(provide (struct-out mir-program)
         (struct-out mir-function)
         (struct-out mir-label)
         (struct-out mir-const)
         (struct-out mir-copy)
         (struct-out mir-unop)
         (struct-out mir-binop)
         (struct-out mir-call)
         (struct-out mir-tailcall)
         (struct-out mir-global-load)
         (struct-out mir-global-store)
         (struct-out mir-closure-alloc)
         (struct-out mir-call-indirect)
         (struct-out mir-object-load)
         (struct-out mir-sc-prim)
         (struct-out mir-branch)
         (struct-out mir-jump)
         (struct-out mir-return)
         lower-rt-program
         lower-rt-function
         mir-inst-safepoint?
         mir-safepoint-dst
         mir-inst-defs
         mir-inst-uses
         mir-inst-terminator?)

(require racket/match
         racket/list
         racket/set
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/ast.rkt")

;; nparams virtual slots are fixed at ids 0 .. nparams-1.
;; vslot-classes is a vector indexed by virtual slot id.
(struct mir-program (entry functions) #:transparent)
(struct mir-function (name nparams ret vslot-classes body) #:transparent)

(struct mir-label (name) #:transparent)
(struct mir-const (dst value) #:transparent)
(struct mir-copy (dst src) #:transparent)
(struct mir-unop (op type dst src) #:transparent)
(struct mir-binop (op type dst a b) #:transparent)
(struct mir-call (dst callee args) #:transparent)
(struct mir-tailcall (callee args) #:transparent)
(struct mir-global-load (dst name) #:transparent)
(struct mir-global-store (name src) #:transparent)
;; scheme closure allocation: dst = closure heap object with code-desc of fn-name
(struct mir-closure-alloc (dst fn-name free-slots) #:transparent)
;; scheme closure call: dst = call result, callee = closure value slot
(struct mir-call-indirect (dst callee args) #:transparent)
;; load a field from an object pointer in a slot
(struct mir-object-load (dst base offset) #:transparent)
;; scheme fixnum/primitive op over value slots
(struct mir-sc-prim (op dst args) #:transparent)
;; Operands a/b are virtual slot ids or the symbol 'zero.
(struct mir-branch (cond a b target) #:transparent)
(struct mir-jump (target) #:transparent)
;; value is a virtual slot id or #f (return zero).
(struct mir-return (value) #:transparent)

;; ---------------------------------------------------------------------------
;; instruction classification (shared by liveness and codegen)

(define (mir-inst-safepoint? inst)
  (or (mir-call? inst)
      (mir-call-indirect? inst)))

(define (mir-safepoint-dst inst)
  (cond
    [(mir-call? inst) (mir-call-dst inst)]
    [(mir-call-indirect? inst) (mir-call-indirect-dst inst)]
    [else #f]))

(define (mir-inst-terminator? inst)
  (or (mir-return? inst)
      (mir-jump? inst)
      (mir-tailcall? inst)))

(define (mir-inst-defs inst)
  (cond
    [(mir-const? inst) (set (mir-const-dst inst))]
    [(mir-copy? inst) (set (mir-copy-dst inst))]
    [(mir-unop? inst) (set (mir-unop-dst inst))]
    [(mir-binop? inst) (set (mir-binop-dst inst))]
    [(mir-call? inst) (set (mir-call-dst inst))]
    [(mir-global-load? inst) (set (mir-global-load-dst inst))]
    [(mir-closure-alloc? inst) (set (mir-closure-alloc-dst inst))]
    [(mir-call-indirect? inst) (set (mir-call-indirect-dst inst))]
    [(mir-object-load? inst) (set (mir-object-load-dst inst))]
    [(mir-sc-prim? inst) (set (mir-sc-prim-dst inst))]
    [else (set)]))

(define (mir-inst-uses inst)
  (cond
    [(mir-copy? inst) (set (mir-copy-src inst))]
    [(mir-unop? inst) (set (mir-unop-src inst))]
    [(mir-binop? inst) (set (mir-binop-a inst) (mir-binop-b inst))]
    [(mir-call? inst)
     (for/fold ([s (set)]) ([v (in-vector (mir-call-args inst))])
       (set-add s v))]
    [(mir-tailcall? inst)
     (for/fold ([s (set)]) ([v (in-vector (mir-tailcall-args inst))])
       (set-add s v))]
    [(mir-global-store? inst) (set (mir-global-store-src inst))]
    [(mir-closure-alloc? inst)
     (for/fold ([s (set)]) ([v (in-vector (mir-closure-alloc-free-slots inst))])
       (set-add s v))]
    [(mir-call-indirect? inst)
     (for/fold ([s (set-add (set) (mir-call-indirect-callee inst))])
               ([v (in-vector (mir-call-indirect-args inst))])
       (set-add s v))]
    [(mir-object-load? inst) (set (mir-object-load-base inst))]
    [(mir-sc-prim? inst)
     (for/fold ([s (set)]) ([v (in-vector (mir-sc-prim-args inst))])
       (set-add s v))]
    [(mir-branch? inst)
     (for/fold ([s (set)])
               ([v (in-list (list (mir-branch-a inst) (mir-branch-b inst)))]
                #:when (integer? v))
       (set-add s v))]
    [(mir-return? inst)
     (define v (mir-return-value inst))
     (if (integer? v) (set v) (set))]
    [else (set)]))

;; ---------------------------------------------------------------------------
;; rt AST -> MIR lowering

(define (lower-rt-program program)
  (define functions (rt-program-functions program))
  (mir-program (rt-program-entry program)
               (for/vector ([f (in-vector functions)])
                 (lower-rt-function f))))

(define (lower-rt-function f)
  (define fn-name (rt-function-name f))
  (define params (rt-function-params f))
  (define nparams (vector-length params))
  (define next-vslot nparams)
  (define slot-class-table (make-hasheq))
  (for ([i (in-range nparams)])
    (hash-set! slot-class-table i 'raw))
  (define insts-rev '())
  (define label-counter 0)

  (define (fresh-slot [class 'raw])
    (unless (abi-slot-class? class)
      (error 'lower-rt-function "invalid slot class ~s" class))
    (define id next-vslot)
    (set! next-vslot (add1 id))
    (hash-set! slot-class-table id class)
    id)

  (define (slot-class id)
    (hash-ref slot-class-table id
              (lambda () (error 'lower-rt-function "unknown virtual slot ~a" id))))

  (define (emit! inst)
    (set! insts-rev (cons inst insts-rev)))

  (define (fresh-label tag)
    (define l (string->symbol
               (format "rt_mir_~a_~a_~a" fn-name tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)

  (define (lookup env id form)
    (hash-ref env id
              (lambda ()
                (error 'lower-rt-function "unbound rt local id ~a in ~a" id form))))

  (define (lower-args args env)
    (for/vector ([a (in-vector args)])
      (define s (fresh-slot 'raw))
      (lower-expr a s env)
      s))

  (define (lower-expr e dst env)
    (match e
      [(rt-int v _type)
       (emit! (mir-const dst v))]
      [(rt-bool v)
       (emit! (mir-const dst (if v 1 0)))]
      [(rt-void)
       (emit! (mir-const dst 0))]
      [(rt-var id _name _)
       (define src (lookup env id e))
       (unless (= src dst)
         (emit! (mir-copy dst src)))]
      [(rt-prim op type args)
       (define argc (vector-length args))
       (define op-type
         (or type
             (error 'lower-rt-function
                    "rt-prim ~a was not type-annotated by check-rt-program" op)))
       (cond
         [(= argc 1)
          (define s0 (fresh-slot 'raw))
          (lower-expr (vector-ref args 0) s0 env)
          (emit! (mir-unop op op-type dst s0))]
         [(= argc 2)
          (define s0 (fresh-slot 'raw))
          (define s1 (fresh-slot 'raw))
          (lower-expr (vector-ref args 0) s0 env)
          (lower-expr (vector-ref args 1) s1 env)
          (emit! (mir-binop op op-type dst s0 s1))]
         [else
          (error 'lower-rt-function "unsupported primitive arity ~a" op)])]
      [(rt-call callee args _)
       (define arg-slots (lower-args args env))
       (emit! (mir-call dst callee arg-slots))]
      [(rt-if test then alt)
       (define test-slot (fresh-slot 'raw))
       (lower-expr test test-slot env)
       (define else-l (fresh-label 'else))
       (define end-l (fresh-label 'endif))
       (emit! (mir-branch 'beq test-slot 'zero else-l))
       (lower-expr then dst env)
       (emit! (mir-jump end-l))
       (emit! (mir-label else-l))
       (lower-expr alt dst env)
       (emit! (mir-label end-l))]
      [(rt-when test body)
       (define test-slot (fresh-slot 'raw))
       (lower-expr test test-slot env)
       (define end-l (fresh-label 'when-end))
       (emit! (mir-branch 'beq test-slot 'zero end-l))
       (lower-discard-sequence body env)
       (emit! (mir-label end-l))
       (emit! (mir-const dst 0))]
      [(rt-while test body)
       (define head-l (fresh-label 'while-head))
       (define end-l (fresh-label 'while-end))
       (emit! (mir-label head-l))
       (define test-slot (fresh-slot 'raw))
       (lower-expr test test-slot env)
       (emit! (mir-branch 'beq test-slot 'zero end-l))
       (lower-discard-sequence body env)
       (emit! (mir-jump head-l))
       (emit! (mir-label end-l))
       (emit! (mir-const dst 0))]
      [(rt-begin exprs)
       (lower-sequence exprs dst env)]
      [(rt-let bindings body)
       ;; Sequential let: each init sees earlier bindings, not itself.
       (define env*
         (for/fold ([env env]) ([b (in-vector bindings)])
           (define var-slot (fresh-slot 'raw))
           (lower-expr (rt-let-binding-init b) var-slot env)
           (hash-set env (rt-let-binding-id b) var-slot)))
       (lower-sequence body dst env*)]
      [(rt-set! id _name rhs _)
       (define var-slot (lookup env id e))
       (define tmp (fresh-slot 'raw))
       (lower-expr rhs tmp env)
       (emit! (mir-copy var-slot tmp))
       ;; set! evaluates to void/0 in the rt subset.
       (emit! (mir-const dst 0))]
      [(rt-global-ref name* _)
       (emit! (mir-global-load dst name*))]
      [(rt-global-set! name* rhs _)
       (define tmp (fresh-slot 'raw))
       (lower-expr rhs tmp env)
       (emit! (mir-global-store name* tmp))
       (emit! (mir-const dst 0))]
      [(rt-return #f)
       (emit! (mir-return #f))]
      [(rt-return v)
       (cond
         [(rt-call? v)
          (define arg-slots (lower-args (rt-call-args v) env))
          (emit! (mir-tailcall (rt-call-callee v) arg-slots))]
         [else
          (define tmp (fresh-slot 'raw))
          (lower-expr v tmp env)
          (emit! (mir-return tmp))])]
      [_
       (error 'lower-rt-function "unsupported rt AST expression ~s" e)]))

  (define (lower-discard-sequence exprs env)
    (for ([e (in-vector exprs)])
      (define tmp (fresh-slot 'raw))
      (lower-expr e tmp env)))

  (define (lower-sequence exprs dst env)
    (define n (vector-length exprs))
    (cond
      [(zero? n) (emit! (mir-const dst 0))]
      [(= n 1) (lower-expr (vector-ref exprs 0) dst env)]
      [else
       (for ([i (in-range (sub1 n))])
         (define tmp (fresh-slot 'raw))
         (lower-expr (vector-ref exprs i) tmp env))
       (lower-expr (vector-ref exprs (sub1 n)) dst env)]))

  (define env
    (for/hash ([p (in-vector params)] [i (in-naturals)])
      (values (rt-param-id p) i)))

  (define body (rt-function-body f))
  (for ([i (in-range (vector-length body))])
    (define tmp (fresh-slot 'raw))
    (lower-expr (vector-ref body i) tmp env))
  ;; Implicit fallthrough return zero, matching the previous rt backend.
  (emit! (mir-return #f))

  (define vslot-classes
    (for/vector ([i (in-range next-vslot)])
      (slot-class i)))
  (mir-function fn-name nparams (rt-function-ret f) vslot-classes
                (list->vector (reverse insts-rev))))
