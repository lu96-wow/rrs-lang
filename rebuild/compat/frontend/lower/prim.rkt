#lang racket/base

;; Typed-AST primitive expression lowering.
;;
;; `lower-expr` is supplied explicitly by the caller so primitive operands use
;; the same lowering protocol without a module cycle with `expr.rkt`.

(provide lower-prim)

(require racket/match
         "../../compiler/core/api.rkt"
         (prefix-in rt: "../types.rkt")
         "../datum.rkt"
         "state.rkt")

;; ---------------------------------------------------------------------------
;; primitives

(define (lower-prim ctx env st e lower-expr)
  (define src (ast-src e))
  (define type (ast-type e))
  (define name (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define decl-structs (rt-declarations-structs (lctx-decls ctx)))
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
