#lang racket/base

;; rt frontend optimizer: typed AST -> optimized typed AST.
;;
;; v1 keeps semantics boundaries strict:
;;   - fold pure constant primitive operations and layout queries;
;;   - propagate immutable constant let bindings;
;;   - fold calls to constant scalar functions when all arguments are constant;
;;   - do not fold division/remainder by zero or cross call/asm/memory effects;
;;   - do not remove control structures (lower owns branch pruning).

(provide optimize-rt-program)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "types.rkt"
         "declarations.rkt"
         "ast.rkt"
         "diagnostic.rkt")

;; written: local-id -> #t for variables that are set!/address-taken/asm written.
;; consts: local-id -> constant typed expr for immutable constant let bindings.
;; const-funcs: function binding-id -> constant typed expr result.
(struct opt-ctx (structs written consts const-funcs) #:transparent)

(define (structs-of-declared declared)
  (define h (make-hash))
  (for ([dm (in-vector (declared-program-modules declared))])
    (for ([(tid sd) (in-hash (declared-module-structs dm))])
      (hash-set! h tid sd)))
  h)

(define (layout-lookup ctx)
  (lambda (tid)
    (define sd (hash-ref (opt-ctx-structs ctx) tid #f))
    (and sd (cons (struct-decl-size sd) (struct-decl-align sd)))))

(define (type-size* ctx t) (type-size t (layout-lookup ctx)))
(define (type-align* ctx t) (type-align t (layout-lookup ctx)))

(define (const-expr? e)
  (or (rt-int? e) (rt-bool? e)))

(define (const-value e)
  (cond [(rt-int? e) (rt-int-value e)]
        [(rt-bool? e) (rt-bool-value e)]
        [else (rt-error 'rt-optimize "not constant" (origin 'rt-optimize 'const #f))]))

(define (make-int-const value ty loc)
  (rt-int (rt-normalize-int ty value) ty loc))

(define (make-bool-const b loc) (rt-bool b loc))

(define (make-const-with-loc c loc)
  (cond
    [(rt-int? c) (rt-int (rt-int-value c) (rt-int-type c) loc)]
    [(rt-bool? c) (rt-bool (rt-bool-value c) loc)]
    [else c]))

(define (scalar-raw-type? t)
  (and (rt-scalar-type? t) (not (memq t '(void never)))))

;; ---------------------------------------------------------------------------
;; constant folding

(define (ilogical-shr value width count)
  (define bits (bitwise-and value (sub1 (expt 2 width))))
  (arithmetic-shift bits (- count)))

(define (fold-int-binop op ty a b)
  (define w (rt-int-width ty))
  (define signed? (rt-signed-int-type? ty))
  (define norm (lambda (v) (rt-normalize-int ty v)))
  (case op
    [(+) (norm (+ a b))]
    [(-) (norm (- a b))]
    [(*) (norm (* a b))]
    [(/ rem)
     (if (zero? b)
         #f
         (let* ([ua (if signed? a (bitwise-and a (sub1 (expt 2 w))))]
                [ub (if signed? b (bitwise-and b (sub1 (expt 2 w))))])
           (case op
             [(/) (norm (quotient ua ub))]
             [else (norm (remainder ua ub))])))]
    [(band) (norm (bitwise-and a b))]
    [(bor) (norm (bitwise-ior a b))]
    [(bxor) (norm (bitwise-xor a b))]
    [(shl)
     (define count (bitwise-and b (sub1 w)))
     (norm (arithmetic-shift a count))]
    [(shr)
     (define count (bitwise-and b (sub1 w)))
     (norm (ilogical-shr a w count))]
    [(sar)
     (define count (bitwise-and b (sub1 w)))
     (if signed?
         (norm (arithmetic-shift a (- count)))
         (norm (ilogical-shr a w count)))]
    [else #f]))

(define (fold-int-cmp op a b)
  (case op
    [(=) (= a b)]
    [(!=) (not (= a b))]
    [(<) (< a b)]
    [(<=) (<= a b)]
    [(>) (> a b)]
    [(>=) (>= a b)]
    [else #f]))

(define (fold-cast ctx op target src-e)
  (cond
    [(and (rt-int? src-e) (rt-int-type? target))
     (define v (rt-int-value src-e))
     (define w-src (rt-int-width (rt-int-type src-e)))
     (case op
       [(truncate) (make-int-const v target (rt-int-loc src-e))]
       [(zext)
        (define bits (bitwise-and v (sub1 (expt 2 w-src))))
        (make-int-const bits target (rt-int-loc src-e))]
       [(sext)
        (define signed-v (rt-normalize-int (rt-int-type src-e) v))
        (make-int-const signed-v target (rt-int-loc src-e))]
       [(bitcast) (make-int-const v target (rt-int-loc src-e))]
       [else #f])]
    [(and (rt-bool? src-e) (eq? target 'b8))
     (rt-int (if (rt-bool-value src-e) 1 0) 'b8 (rt-bool-loc src-e))]
    [else #f]))

(define (fold-query ctx op operands loc)
  (cond
    [(and (memq op '(sizeof alignof))
          (= (vector-length operands) 1)
          (rt-type-operand? (vector-ref operands 0)))
     (define ty (rt-type-operand-type (vector-ref operands 0)))
     (define v (if (eq? op 'sizeof) (type-size* ctx ty) (type-align* ctx ty)))
     (rt-int v 'b64 loc)]
    [(and (eq? op 'array-bytes)
          (= (vector-length operands) 1)
          (rt-type-operand? (vector-ref operands 0)))
     (define ty (rt-type-operand-type (vector-ref operands 0)))
     (and (array-type? ty)
          (rt-int (type-size* ctx ty) 'b64 loc))]
    [(and (eq? op 'offsetof)
          (= (vector-length operands) 1)
          (rt-field-operand? (vector-ref operands 0)))
     (define fop (vector-ref operands 0))
     (define owner (rt-field-operand-owner-type fop))
     (define fid (rt-field-operand-field-id fop))
     (define sd (and (struct-type? owner)
                     (hash-ref (opt-ctx-structs ctx) (struct-type-id owner) #f)))
     (define fd
       (and sd
            (for/first ([f (in-vector (struct-decl-fields sd))]
                        #:when (field-id=? (field-decl-id f) fid))
              f)))
     (and fd (rt-int (field-decl-offset fd) 'b64 loc))]
    [else #f]))

(define (fold-prim ctx e)
  (define op (rt-prim-op e))
  (define ty (rt-prim-type e))
  (define operands (rt-prim-operands e))
  (define loc (rt-prim-loc e))
  (cond
    [(memq op '(sizeof alignof offsetof array-bytes))
     (or (fold-query ctx op operands loc) e)]
    [(memq op '(truncate zext sext bitcast))
     (define target
       (and (= (vector-length operands) 2)
            (rt-type-operand? (vector-ref operands 0))
            (rt-type-operand-type (vector-ref operands 0))))
     (define eo (and (= (vector-length operands) 2)
                     (vector-ref operands 1)))
     (if (and target eo (rt-expr-operand? eo)
              (const-expr? (rt-expr-operand-expr eo)))
         (or (fold-cast ctx op target (rt-expr-operand-expr eo)) e)
         e)]
    [else
     (define exprs
       (for/vector ([o (in-vector operands)])
         (and (rt-expr-operand? o) (rt-expr-operand-expr o))))
     (define all-exprs? (andmap (lambda (x) (and x #t)) (vector->list exprs)))
     (cond
       [(and all-exprs? (andmap const-expr? (vector->list exprs)))
        (define vals (map const-value (vector->list exprs)))
        (define int-values? (andmap exact-integer? vals))
        (define bool-values? (andmap boolean? vals))
        (cond
          [(and (memq op '(+ - * / rem band bor bxor shl shr sar))
                int-values? (rt-int-type? ty))
           (define folded
             (let loop ([acc (car vals)] [rest (cdr vals)])
               (cond
                 [(null? rest) acc]
                 [else
                  (define r (fold-int-binop op ty acc (car rest)))
                  (and r (loop r (cdr rest)))])))
           (if folded (make-int-const folded ty loc) e)]
          [(and (memq op '(neg bnot)) int-values? (rt-int-type? ty))
           (define v (car vals))
           (define folded
             (cond [(eq? op 'neg) (- v)]
                   [(eq? op 'bnot) (bitwise-xor v -1)]
                   [else v]))
           (make-int-const folded ty loc)]
          [(and (memq op '(< <= > >= = !=)) int-values?)
           (define folded
             (for/and ([a (in-list vals)] [b (in-list (cdr vals))])
               (fold-int-cmp op a b)))
           (make-bool-const folded loc)]
          [(and (memq op '(land lor)) bool-values?)
           (define folded
             (if (eq? op 'land) (andmap values vals) (ormap values vals)))
           (make-bool-const folded loc)]
          [(and (eq? op 'lnot) bool-values?)
           (make-bool-const (not (car vals)) loc)]
          [else e])]
       [else e])]))

;; ---------------------------------------------------------------------------
;; written/address-taken local collection

(define (root-local-id-of-place p)
  (cond
    [(rt-place-var? p)
     (define ref (rt-place-var-ref p))
     (and (exact-integer? ref) ref)]
    [(rt-place-field? p) (root-local-id-of-place (rt-place-field-base p))]
    [(rt-place-index? p) (root-local-id-of-place (rt-place-index-base p))]
    [else #f]))

(define (mark-place! written p)
  (define id (root-local-id-of-place p))
  (when id (hash-set! written id #t))
  (cond
    [(rt-place-index? p) (walk-written! written (rt-place-index-index p))]
    [(rt-place-deref? p) (walk-written! written (rt-place-deref-ptr-expr p))]
    [(rt-place-field? p) (mark-place! written (rt-place-field-base p))]
    [else (void)]))

(define (walk-written! written e)
  (cond
    [(rt-int? e) (void)]
    [(rt-bool? e) (void)]
    [(rt-void? e) (void)]
    [(rt-var? e) (void)]
    [(rt-define-var? e)
     (when (rt-define-var-init e)
       (walk-written! written (rt-define-var-init e)))]
    [(rt-set? e)
     (mark-place! written (rt-set-place e))
     (walk-written! written (rt-set-rhs e))]
    [(rt-if? e)
     (walk-written! written (rt-if-test e))
     (walk-written! written (rt-if-then e))
     (walk-written! written (rt-if-else e))]
    [(rt-when? e)
     (walk-written! written (rt-when-test e))
     (walk-written! written (rt-when-body e))]
    [(rt-while? e)
     (walk-written! written (rt-while-test e))
     (walk-written! written (rt-while-body e))]
    [(rt-block? e)
     (for ([x (in-vector (rt-block-exprs e))]) (walk-written! written x))]
    [(rt-let? e)
     (for ([b (in-vector (rt-let-bindings e))])
       (walk-written! written (rt-let-binding-init b)))
     (walk-written! written (rt-let-body e))]
    [(rt-return? e)
     (when (rt-return-value e) (walk-written! written (rt-return-value e)))]
    [(rt-call? e)
     (for ([a (in-vector (rt-call-args e))]) (walk-written! written a))]
    [(rt-call-ptr? e)
     (walk-written! written (rt-call-ptr-target e))
     (for ([a (in-vector (rt-call-ptr-args e))]) (walk-written! written a))]
    [(rt-lambda-ptr-ref? e) (void)]
    [(rt-prim? e)
     (for ([o (in-vector (rt-prim-operands e))])
       (when (rt-expr-operand? o)
         (walk-written! written (rt-expr-operand-expr o))))]
    [(rt-read? e) (mark-place! written (rt-read-place e))]
    [(rt-addr-of? e) (mark-place! written (rt-addr-of-place e))]
    [(rt-make? e)
     (for ([f (in-vector (rt-make-fields e))])
       (walk-written! written (rt-field-init-expr f)))]
    [(rt-zero? e) (void)]
    [(rt-array-of? e)
     (for ([x (in-vector (rt-array-of-elems e))]) (walk-written! written x))]
    [(rt-asm? e)
     (for ([b (in-vector (rt-asm-bindings e))])
       (define ref
         (cond [(rt-asm-out? b) (rt-asm-out-ref b)]
               [(rt-asm-inout? b) (rt-asm-inout-ref b)]
               [else #f]))
       (when (and ref (exact-integer? ref))
         (hash-set! written ref #t)))]
    [else (void)]))

;; ---------------------------------------------------------------------------
;; expression optimization

(define (opt-expr ctx e)
  (cond
    [(rt-int? e)
     (define ty (rt-int-type e))
     (rt-int (if (rt-int-type? ty) (rt-normalize-int ty (rt-int-value e))
                 (rt-int-value e))
             ty (rt-int-loc e))]
    [(rt-bool? e) e]
    [(rt-void? e) e]
    [(rt-var? e)
     (define ref (rt-var-ref e))
     (define c (and (exact-integer? ref)
                    (hash-ref (opt-ctx-consts ctx) ref #f)))
     (if c (make-const-with-loc c (rt-var-loc e)) e)]
    [(rt-define-var? e)
     (rt-define-var (rt-define-var-id e) (rt-define-var-name e)
                    (rt-define-var-type e)
                    (and (rt-define-var-init e)
                         (opt-expr ctx (rt-define-var-init e)))
                    (rt-define-var-loc e))]
    [(rt-set? e)
     (rt-set (opt-place ctx (rt-set-place e))
             (opt-expr ctx (rt-set-rhs e))
             (rt-set-place-type e) (rt-set-loc e))]
    [(rt-if? e)
     (rt-if (opt-expr ctx (rt-if-test e))
            (opt-expr ctx (rt-if-then e))
            (opt-expr ctx (rt-if-else e))
            (rt-if-type e) (rt-if-loc e))]
    [(rt-when? e)
     (rt-when (opt-expr ctx (rt-when-test e))
              (opt-expr ctx (rt-when-body e))
              (rt-when-loc e))]
    [(rt-while? e)
     (rt-while (opt-expr ctx (rt-while-test e))
               (opt-expr ctx (rt-while-body e))
               (rt-while-type e) (rt-while-loc e))]
    [(rt-block? e)
     (rt-block (for/vector ([x (in-vector (rt-block-exprs e))]) (opt-expr ctx x))
               (rt-block-type e) (rt-block-loc e))]
    [(rt-let? e)
     (define bindings
       (for/vector ([b (in-vector (rt-let-bindings e))])
         (define init (opt-expr ctx (rt-let-binding-init b)))
         (when (and (not (hash-has-key? (opt-ctx-written ctx)
                                        (rt-let-binding-id b)))
                    (scalar-raw-type? (rt-let-binding-type b))
                    (const-expr? init))
           (hash-set! (opt-ctx-consts ctx) (rt-let-binding-id b) init))
         (rt-let-binding (rt-let-binding-id b) (rt-let-binding-name b)
                         (rt-let-binding-type b) init
                         (rt-let-binding-loc b))))
     (rt-let bindings
             (opt-expr ctx (rt-let-body e))
             (rt-let-type e) (rt-let-loc e))]
    [(rt-return? e)
     (rt-return (and (rt-return-value e) (opt-expr ctx (rt-return-value e)))
                (rt-return-loc e))]
    [(rt-call? e)
     (define args
       (for/vector ([a (in-vector (rt-call-args e))]) (opt-expr ctx a)))
     (define cf (hash-ref (opt-ctx-const-funcs ctx) (rt-call-callee e) #f))
     (cond
       [(and cf (andmap const-expr? (vector->list args)))
        (make-const-with-loc cf (rt-call-loc e))]
       [else
        (rt-call (rt-call-callee e) args (rt-call-ret e) (rt-call-loc e))])]
    [(rt-call-ptr? e)
     (rt-call-ptr (opt-expr ctx (rt-call-ptr-target e))
                  (for/vector ([a (in-vector (rt-call-ptr-args e))]) (opt-expr ctx a))
                  (rt-call-ptr-ret e) (rt-call-ptr-loc e))]
    [(rt-lambda-ptr-ref? e) e]
    [(rt-prim? e)
     (define operands
       (for/vector ([o (in-vector (rt-prim-operands e))])
         (if (rt-expr-operand? o)
             (rt-expr-operand (opt-expr ctx (rt-expr-operand-expr o)))
             o)))
     (fold-prim ctx (rt-prim (rt-prim-op e) (rt-prim-type e) operands
                             (rt-prim-loc e)))]
    [(rt-read? e)
     (rt-read (opt-place ctx (rt-read-place e)) (rt-read-type e)
              (rt-read-loc e))]
    [(rt-addr-of? e)
     (rt-addr-of (opt-place ctx (rt-addr-of-place e)) (rt-addr-of-type e)
                 (rt-addr-of-loc e))]
    [(rt-make? e)
     (rt-make (rt-make-type-id e)
              (for/vector ([f (in-vector (rt-make-fields e))])
                (rt-field-init (rt-field-init-field-id f)
                               (rt-field-init-name f)
                               (opt-expr ctx (rt-field-init-expr f))
                               (rt-field-init-loc f)))
              (rt-make-type e) (rt-make-loc e))]
    [(rt-zero? e) e]
    [(rt-array-of? e)
     (rt-array-of (rt-array-of-elem-type e)
                  (for/vector ([x (in-vector (rt-array-of-elems e))])
                    (opt-expr ctx x))
                  (rt-array-of-type e) (rt-array-of-loc e))]
    [(rt-asm? e) e]
    [else e]))

(define (opt-place ctx p)
  (cond
    [(rt-place-var? p) p]
    [(rt-place-field? p)
     (rt-place-field (opt-place ctx (rt-place-field-base p))
                     (rt-place-field-field-id p)
                     (rt-place-field-name p)
                     (rt-place-field-type p)
                     (rt-place-field-loc p))]
    [(rt-place-index? p)
     (rt-place-index (opt-place ctx (rt-place-index-base p))
                     (opt-expr ctx (rt-place-index-index p))
                     (rt-place-index-elem-type p)
                     (rt-place-index-loc p))]
    [(rt-place-deref? p)
     (rt-place-deref (opt-expr ctx (rt-place-deref-ptr-expr p))
                     (rt-place-deref-raw? p)
                     (rt-place-deref-type p)
                     (rt-place-deref-loc p))]
    [else p]))

;; ---------------------------------------------------------------------------
;; program optimization / constant function folding

(define (fresh-item-ctx ctx e)
  (define written (make-hash))
  (walk-written! written e)
  (opt-ctx (opt-ctx-structs ctx) written (make-hash)
           (opt-ctx-const-funcs ctx)))

(define (optimize-typed-with-consts typed structs const-funcs)
  (define base (opt-ctx structs (make-hash) (make-hash) const-funcs))
  (rt-program
   (rt-program-entry-module typed)
   (rt-program-entry-function typed)
   (for/vector ([m (in-vector (rt-program-modules typed))])
     (rt-module
      (rt-module-path m)
      (rt-module-init-label m)
      (for/vector ([g (in-vector (rt-module-globals m))])
        (define init (rt-global-init g))
        (if (not init)
            g
            (let ([cctx (fresh-item-ctx base init)])
              (struct-copy rt-global g [init (opt-expr cctx init)]))))
      (for/vector ([f (in-vector (rt-module-functions m))])
        (define body (rt-function-body f))
        (let ([cctx (fresh-item-ctx base body)])
          (struct-copy rt-function f [body (opt-expr cctx body)])))
      (rt-module-exports m)
      (rt-module-dependencies m)))))

(define (constant-result-of-body body)
  (and (rt-block? body)
       (= (vector-length (rt-block-exprs body)) 1)
       (let ([e0 (vector-ref (rt-block-exprs body) 0)])
         (cond
           [(const-expr? e0) e0]
           [(rt-return? e0)
            (define v (rt-return-value e0))
            (and v (const-expr? v) v)]
           [else #f]))))

(define (constant-function-map typed)
  (define h (make-hash))
  (for ([m (in-vector (rt-program-modules typed))])
    (for ([f (in-vector (rt-module-functions m))])
      (define body (rt-function-body f))
      (define ret (rt-function-ret f))
      (when (scalar-raw-type? ret)
        (define c (constant-result-of-body body))
        (when c
          (hash-set! h (rt-function-id f) c)))))
  h)

(define (const-map-fingerprint m)
  (sort (for/list ([(k v) (in-hash m)])
          (list (symbol->string (binding-id->symbol k)) (rt-type->datum (if (rt-int? v)
                                                           (rt-int-type v)
                                                           'bool))
                (const-value v)))
        string<?
        #:key (lambda (x) (car x))))

(define (optimize-rt-program/impl typed declared)
  (define structs (structs-of-declared declared))
  (define typed0 (optimize-typed-with-consts typed structs (hash)))
  (let loop ([cur typed0] [prev-fp '()] [iter 0])
    (define cmap (constant-function-map cur))
    (define fp (const-map-fingerprint cmap))
    (cond
      [(or (= iter 8) (equal? fp prev-fp))
       ;; One final pass for globals with the stable const-function map.
       (optimize-typed-with-consts cur structs cmap)]
      [else
       (define next (optimize-typed-with-consts cur structs cmap))
       (loop next fp (add1 iter))])))

(define (optimize-rt-program typed declared)
  (run-rt-pass (lambda () (optimize-rt-program/impl typed declared))))
