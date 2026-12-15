#lang racket/base

;; rt typed-AST constant folding.
;;
;; This pass runs after `check` and before `storage`/`lower`.  It folds pure
;; primitive applications whose operands are compile-time literals and whose
;; result fits the expression's checked type.  Tests such as
;; `(= (sizeof S) 8)` therefore become literal booleans.  `lower` then turns a
;; constant `if`/`cond` branch into an unconditional jump instead of emitting a
;; runtime conditional branch; unreachable blocks are pruned as usual.
;;
;; Only side-effect-free primitives are folded.  Ambiguous cases (division by
;; zero, an out-of-range shift count, unknown struct fields) are left alone and
;; lowered normally.

(provide optimize-rt-module
         optimize-module
         optimize-expr)

(require racket/list
         "../../common/api.rkt"
         "datum.rkt"
         "types.rkt"
         "names.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

;; ---------------------------------------------------------------------------
;; integer / literal helpers

(define (normalize-int v t)
  (define w (cadr t))
  (define m (expt 2 w))
  (define u (modulo v m))
  (if (caddr t)
      (let ([half (expt 2 (sub1 w))])
        (if (>= u half) (- u m) u))
      u))

(define (make-int-literal src t v)
  (and (type-bnum? t)
       (ast-literal src t (normalize-int v t))))

(define (make-bool-literal src v)
  (ast-literal src bool-type (and v #t)))

(define (int-literal-value e)
  (and (ast? e)
       (eq? (ast-tag e) 'literal)
       (exact-integer? (ast-ref e 0))
       (ast-ref e 0)))

(define (bool-literal-value e)
  ;; Return a one-element list so a literal #f is distinguishable from a
  ;; non-literal operand.
  (and (ast? e)
       (eq? (ast-tag e) 'literal)
       (boolean? (ast-ref e 0))
       (list (ast-ref e 0))))

(define (expr-rands rands)
  (for/list ([r (in-list rands)] #:when (ast? r)) r))

;; ---------------------------------------------------------------------------
;; constant folding

(define (fold-binop prim a b t src)
  (cond
    [(not (and (exact-integer? a) (exact-integer? b))) #f]
    [else
     (define v
       (case prim
         [(+) (+ a b)]
         [(-) (- a b)]
         [(*) (* a b)]
         [(/) (and (not (zero? b)) (quotient a b))]
         [(rem) (and (not (zero? b)) (remainder a b))]
         [(band) (bitwise-and a b)]
         [(bor) (bitwise-ior a b)]
         [(bxor) (bitwise-xor a b)]
         [else #f]))
     (and v (make-int-literal src t v))]))

(define (fold-shift prim a b t src)
  (define w (and (type-bnum? t) (cadr t)))
  (cond
    [(not (and (exact-integer? a) (exact-integer? b) w)) #f]
    [(or (< b 0) (>= b w)) #f] ; RISC-V masks the count; don't emulate that here
    [else
     (define src-type
       (case prim
         [(shr) (make-bnum w #f)]
         [(sar) (make-bnum w #t)]
         [else t]))
     (make-int-literal
      src t
      (arithmetic-shift (normalize-int a src-type)
                        (if (eq? prim 'shl) b (- b))))]))

(define (fold-cmp prim a b src)
  (make-bool-literal
   src
   (case prim
     [(=) (= a b)]
     [(!=) (not (= a b))]
     [(<) (< a b)]
     [(<=) (<= a b)]
     [(>) (> a b)]
     [(>=) (>= a b)]
     [else #f])))

(define (fold-prim e structs)
  (define prim (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define t (ast-type e))
  (define src (ast-src e))
  (define es (expr-rands rands))
  (define (ints)
    (and (= (length es) 2)
         (let ([a (int-literal-value (car es))]
               [b (int-literal-value (cadr es))])
           (and a b (cons a b)))))
  (define (bool-lits)
    (and (= (length es) 2)
         (let ([a (bool-literal-value (car es))]
               [b (bool-literal-value (cadr es))])
           (and a b (cons (car a) (car b))))))
  (case prim
    [(+ - * / rem band bor bxor)
     (define ab (ints))
     (and ab (fold-binop prim (car ab) (cdr ab) t src))]
    [(neg)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal src t (- a)))]
    [(bnot)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal src t (bitwise-not a)))]
    [(shl shr sar)
     (define ab (ints))
     (and ab (fold-shift prim (car ab) (cdr ab) t src))]
    [(= != < <= > >=)
     (define ab (ints))
     (and ab (fold-cmp prim (car ab) (cdr ab) src))]
    [(land lor)
     (define ab (bool-lits))
     (and ab
          (make-bool-literal src
                             (if (eq? prim 'land)
                                 (and (car ab) (cdr ab))
                                 (or (car ab) (cdr ab)))))]
    [(lnot)
     (and (= 1 (length es))
          (let ([a (bool-literal-value (car es))])
            (and a (make-bool-literal src (not (car a))))))]
    [(sizeof alignof array-bytes)
     (define typ (and (= 1 (length rands)) (car rands)))
     (define n (and (type? typ)
                    (if (eq? prim 'alignof)
                        (type-align typ structs)
                        (type-size typ structs))))
     (and (exact-nonnegative-integer? n)
          (make-int-literal src t n))]
    [(offsetof)
     (define typ (and (= 2 (length rands)) (car rands)))
     (define fk (and (= 2 (length rands)) (cadr rands)))
     (define off (and (type? typ) fk
                      (type-field-offset typ fk structs)))
     (and off (make-int-literal src t off))]
    [(truncate zext sext bitcast)
     (define target (and (= 2 (length rands)) (car rands)))
     (define x (and (= 2 (length rands)) (int-literal-value (cadr rands))))
     ;; Only integer targets are folded here; char/pointer bitcasts stay in
     ;; lower so their language projection is preserved.
     (and (type-bnum? target) x
          (make-int-literal src t x))]
    [else #f]))

;; ---------------------------------------------------------------------------
;; constant propagation (only immutable let-bound scalar literals)

(define (const-datum? v)
  (or (boolean? v)
      (exact-integer? v)
      (and (pair? v) (eq? (car v) 'char))))

(define (literal-const e)
  (and (ast? e)
       (eq? (ast-tag e) 'literal)
       (const-datum? (ast-ref e 0))
       e))

(define (place-root-var-keys p)
  (case (place-tag p)
    [(var) (list (place-ref p 0))]
    [(field index) (place-root-var-keys (place-ref p 0))]
    [else '()]))

;; Keys that may be changed through mutation/aliasing are never propagated.
(define (collect-unsafe-keys e)
  (define seen (make-hash))
  (define (add! k) (hash-set! seen k #t))
  (define (walk-place p)
    (case (place-tag p)
      [(var) (void)]
      [(field) (walk-place (place-ref p 0))]
      [(index) (walk-place (place-ref p 0)) (walk (place-ref p 1))]
      [(deref) (walk (place-ref p 0))]
      [else (void)]))
  (define (walk x)
    (when (ast? x)
      (case (ast-tag x)
        [(literal void var lambda-ptr) (void)]
        [(asm)
         ;; out/inout bindings write back to their rt variables; those keys
         ;; must not be propagated as immutable constants.
         (define bfield (ast-ref x 0))
         (for ([b (in-list (cadr bfield))])
           (define mode (and (pair? b) (cadr b)))
           (define key (and (pair? b) (caddr b)))
           (when (and key (memq mode '(out inout))) (add! key)))]
        [(define-var) (when (ast-ref x 1) (walk (ast-ref x 1)))]
        [(set)
         (for ([k (in-list (place-root-var-keys (ast-ref x 0)))]) (add! k))
         (walk-place (ast-ref x 0))
         (walk (ast-ref x 1))]
        [(if) (walk (ast-ref x 0)) (walk (ast-ref x 1)) (walk (ast-ref x 2))]
        [(when while)
         (walk (ast-ref x 0))
         (for-each walk (ast-ref x 1))]
        [(return) (when (ast-ref x 0) (walk (ast-ref x 0)))]
        [(begin) (for-each walk (ast-ref x 0))]
        [(let)
         (for ([b (in-list (ast-ref x 0))]) (walk (binding-init b)))
         (walk (ast-ref x 1))]
        [(call) (for-each walk (ast-ref x 1))]
        [(call-ptr) (walk (ast-ref x 0)) (for-each walk (ast-ref x 1))]
        [(prim)
         (for ([r (in-list (ast-ref x 1))]) (when (ast? r) (walk r)))]
        [(addr-of)
         (for ([k (in-list (place-root-var-keys (ast-ref x 0)))]) (add! k))
         (walk-place (ast-ref x 0))]
        [(read) (walk-place (ast-ref x 0))]
        [(make) (for-each (lambda (p) (walk (cdr p))) (ast-ref x 1))]
        [(array-of vector-literal) (for-each walk (ast-ref x 1))]
        [else (void)])))
  (walk e)
  (hash-keys seen))

(define (const-env-entry env k)
  (assoc k env))

;; ---------------------------------------------------------------------------
;; expression traversal

(define (optimize-place p structs env unsafe)
  (define src (place-src p))
  (define type (place-type p))
  (case (place-tag p)
    [(var) p]
    [(field)
     (place-field src type
                  (optimize-place (place-ref p 0) structs env unsafe)
                  (place-ref p 1))]
    [(index)
     (place-index src type
                  (optimize-place (place-ref p 0) structs env unsafe)
                  (optimize-expr (place-ref p 1) structs env unsafe))]
    [(deref)
     (place-deref src type
                  (optimize-expr (place-ref p 0) structs env unsafe)
                  (place-deref-explicit p))]
    [else p]))

(define (optimize-ast-expr e structs env unsafe)
  (define unsafe* (or unsafe (collect-unsafe-keys e)))
  (define src (ast-src e))
  (define type (ast-type e))
  (case (ast-tag e)
    [(literal void lambda-ptr asm) e]
    [(var)
     (define key (ast-ref e 0))
     (define hit (const-env-entry env key))
     (if hit
         (ast-literal src type (cdr hit))
         e)]
    [(define-var)
     (define init (ast-ref e 1))
     (ast-define-var src type (ast-ref e 0)
                     (and init (optimize-expr init structs env unsafe*)))]
    [(set)
     (ast-set src type
              (optimize-place (ast-ref e 0) structs env unsafe*)
              (optimize-expr (ast-ref e 1) structs env unsafe*))]
    [(if)
     (ast-if src type
             (optimize-expr (ast-ref e 0) structs env unsafe*)
             (optimize-expr (ast-ref e 1) structs env unsafe*)
             (optimize-expr (ast-ref e 2) structs env unsafe*))]
    [(when)
     (ast-when src type
               (optimize-expr (ast-ref e 0) structs env unsafe*)
               (for/list ([x (in-list (ast-ref e 1))])
                 (optimize-expr x structs env unsafe*)))]
    [(while)
     (ast-while src type
                (optimize-expr (ast-ref e 0) structs env unsafe*)
                (for/list ([x (in-list (ast-ref e 1))])
                  (optimize-expr x structs env unsafe*)))]
    [(return)
     (define v (ast-ref e 0))
     (ast-return src type
                 (and v (optimize-expr v structs env unsafe*)))]
    [(begin)
     (ast-begin src type
                (for/list ([x (in-list (ast-ref e 0))])
                  (optimize-expr x structs env unsafe*)))]
    [(let)
     (define-values (bs env*)
       (for/fold ([bs '()] [env env])
                 ([b (in-list (ast-ref e 0))])
         (define init* (optimize-expr (binding-init b) structs env unsafe*))
         (define b* (make-let-binding (binding-key b) (binding-type b)
                                      init* (binding-src b)))
         (define key (binding-key b))
         (define lit (literal-const init*))
         (define env**
           (if (and lit (not (member key unsafe*)))
               (cons (cons key (ast-ref lit 0)) env)
               env))
         (values (append bs (list b*)) env**)))
     (ast-let src type bs
              (optimize-expr (ast-ref e 1) structs env* unsafe*))]
    [(call)
     (ast-call src type (ast-ref e 0)
               (for/list ([x (in-list (ast-ref e 1))])
                 (optimize-expr x structs env unsafe*)))]
    [(call-ptr)
     (ast-call-ptr src type
                   (optimize-expr (ast-ref e 0) structs env unsafe*)
                   (for/list ([x (in-list (ast-ref e 1))])
                     (optimize-expr x structs env unsafe*)))]
    [(prim)
     (define rands
       (for/list ([r (in-list (ast-ref e 1))])
         (if (ast? r)
             (optimize-expr r structs env unsafe*)
             r)))
     (define e* (ast-prim src type (ast-ref e 0) rands))
     (or (fold-prim e* structs) e*)]
    [(addr-of)
     (ast-addr-of src type
                  (optimize-place (ast-ref e 0) structs env unsafe*))]
    [(read)
     (ast-read src type
               (optimize-place (ast-ref e 0) structs env unsafe*))]
    [(make)
     (ast-make src type (ast-ref e 0)
               (for/list ([p (in-list (ast-ref e 1))])
                 (cons (car p)
                       (optimize-expr (cdr p) structs env unsafe*))))]
    [(zero) e]
    [(array-of)
     (ast-array-of src type (ast-ref e 0)
                   (for/list ([x (in-list (ast-ref e 1))])
                     (optimize-expr x structs env unsafe*)))]
    [(vector-literal)
     (ast-vector-literal src type (ast-ref e 0)
                         (for/list ([x (in-list (ast-ref e 1))])
                           (optimize-expr x structs env unsafe*)))]
    [else e]))

(define (optimize-expr e [structs '()] [env '()] [unsafe #f])
  (if (ast? e)
      (optimize-ast-expr e structs env unsafe)
      e))

;; ---------------------------------------------------------------------------
;; module

(define (structs-of decls-or-structs)
  (cond
    [(not decls-or-structs) '()]
    [(and (pair? decls-or-structs)
          (eq? (car decls-or-structs) 'rt-declarations))
     (rt-declarations-structs decls-or-structs)]
    [(list? decls-or-structs) decls-or-structs]
    [else '()]))

(define (optimize-rt-module m [decls-or-structs #f])
  (define structs (structs-of decls-or-structs))
  ;; Module globals are intentionally left untouched: non-static initializers
  ;; are lowered through #%image-init, and turning a computed initializer into
  ;; a static literal changes that module-level boundary.
  (define globals (rt-module-globals m))
  (define funs
    (for/list ([tf (in-list (rt-module-funs m))])
      (define body (typed-fun-body tf))
      (define unsafe (collect-unsafe-keys body))
      (make-typed-fun (typed-fun-label tf) (typed-fun-name tf)
                      (typed-fun-formals tf) (typed-fun-ret tf)
                      (optimize-expr body structs '() unsafe)
                      (typed-fun-src tf))))
  (make-rt-module (rt-module-path m) globals funs))

(define optimize-module optimize-rt-module)
