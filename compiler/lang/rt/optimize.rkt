#lang racket/base
(require "../../types/api.rkt")

;; rt constant folding.
;;
;; This runs after typecheck and before flow/BIR.  It folds pure primitive
;; applications whose operands are compile-time literals and whose result is
;; representable in the expression's checked type.  In particular, tests such
;; as `(= (sizeof S) 8)` become literal booleans, which lets `flow-core.rkt` erase
;; the corresponding branch of a `cond` (already expanded to `if`) without
;; lowering a runtime comparison/branch.
;;
;; Only side-effect-free primitives are folded.  If a fold would be ambiguous
;; (for example a shift count outside the register width, or division by a
;; computed zero), the expression is left alone and lowered normally.

(provide optimize-module
         optimize-expr)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "core-expr.rkt")

(define (errorf fmt . args) (apply error 'rt-optimize fmt args))

(define (resolved-type t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

(define (unsigned-name width)
  (case width [(8) 'b8] [(16) 'b16] [(32) 'b32] [(64) 'b64]
        [else (errorf "bad integer width ~a" width)]))

(define (signed-name width)
  (case width [(8) 's8] [(16) 's16] [(32) 's32] [(64) 's64]
        [else (errorf "bad integer width ~a" width)]))

;; Two's-complement interpretation of V at T's bnum core width.
(define (normalize-int v t)
  (define c (type->check-core t))
  (unless (check-bnum? c)
    (errorf "normalize-int: not an integer type: ~a" (type->string t)))
  (define w (check-bnum-width c))
  (define m (expt 2 w))
  (define u (modulo v m))
  (if (check-bnum-signed? c)
      (let ([half (expt 2 (sub1 w))])
        (if (>= u half) (- u m) u))
      u))

;; 折叠结果继承被折叠表达式的来源。
(define current-src (make-parameter #f))

(define (make-int-literal t v)
  (and (check-bnum? (type->check-core t))
       (literal-expr t (normalize-int v t) (current-src))))

(define (make-bool-literal v)
  (literal-expr bool-type (and v #t) (current-src)))

(define (int-literal-value e)
  (and (literal-expr? e)
       (exact-integer? (literal-expr-datum e))
       (literal-expr-datum e)))

(define (bool-literal-value e)
  (and (literal-expr? e)
       (boolean? (literal-expr-datum e))
       (literal-expr-datum e)))

(define (expr-rands rands)
  (for/list ([r (in-list rands)]
             #:unless (or (type? r) (symbol? r)))
    r))

(define (fold-binop prim a b t)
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
     (and v (make-int-literal t v))]))

(define (fold-shift prim a b t)
  (define tc (type->check-core t))
  (define w (and (check-bnum? tc) (check-bnum-width tc)))
  (cond
    [(not w) #f]
    [(not (and (exact-integer? a) (exact-integer? b))) #f]
    [(or (< b 0) (>= b w)) #f] ; RISC-V masks the count; don't emulate that here
    [else
     (define src
       (case prim
         [(shr) (int-type-by-name (unsigned-name w))]
         [(sar) (int-type-by-name (signed-name w))]
         [else t]))
     (make-int-literal t (arithmetic-shift (normalize-int a src) (if (eq? prim 'shl) b (- b))))]))

(define (fold-conversion prim target value)
  (cond
    [(not (exact-integer? value)) #f]
    [else
     ;; truncate/zext/sext/bitcast all write the target bit pattern.  Normalizing
     ;; to the target type captures both truncation and signed reinterpretation.
     (make-int-literal target value)]))

(define (fold-prim e)
  (define prim (prim-app-expr-prim e))
  (define rands (prim-app-expr-rands e))
  (define t (resolved-type (expr-type e)))
  (define es (expr-rands rands))
  (define (ints) (and (= (length es) 2)
                      (let ([a (int-literal-value (car es))]
                            [b (int-literal-value (cadr es))])
                        (and a b (cons a b)))))
  (case prim
    [(+ - * / rem band bor bxor)
     (define ab (ints))
     (and ab (fold-binop prim (car ab) (cdr ab) t))]
    [(neg)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal t (- a)))]
    [(bnot)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal t (bitwise-not a)))]
    [(shl shr sar)
     (define ab (ints))
     (and ab (fold-shift prim (car ab) (cdr ab) t))]
    [(= != < <= > >=)
     (define ab (ints))
     (and ab
          (make-bool-literal
           (case prim
             [(=) (= (car ab) (cdr ab))]
             [(!=) (not (= (car ab) (cdr ab)))]
             [(<) (< (car ab) (cdr ab))]
             [(<=) (<= (car ab) (cdr ab))]
             [(>) (> (car ab) (cdr ab))]
             [(>=) (>= (car ab) (cdr ab))])))]
    [(land lor)
     (and (= 2 (length es))
          (let ([a (bool-literal-value (car es))]
                [b (bool-literal-value (cadr es))])
            (and (boolean? a) (boolean? b)
                 (make-bool-literal (if (eq? prim 'land) (and a b) (or a b))))))]
    [(lnot)
     (and (= 1 (length es))
          (let ([a (bool-literal-value (car es))])
            (and (boolean? a) (make-bool-literal (not a)))))]
    [(sizeof alignof array-bytes)
     (define typ (car rands))
     (define n (and (type? typ)
                    (if (eq? prim 'alignof) (type-align typ) (type-size typ))))
     (and (exact-nonnegative-integer? n)
          (literal-expr (int-type-by-name 'b64) n (current-src)))]
    [(offsetof)
     (define typ (car rands))
     (define field (cadr rands))
     (define f (and (type? typ) (struct-field typ field)))
     (and f (literal-expr (int-type-by-name 'b64) (caddr f) (current-src)))]
    [(truncate zext sext bitcast)
     (define target (car rands))
     (define value (and (= 2 (length rands)) (int-literal-value (cadr rands))))
     (and (type? target) value (fold-conversion prim target value))]
    [else #f]))

(define (optimize-expr e)
  (parameterize ([current-src (or (expr-src e) (current-src))])
    (optimize-expr* e)))

(define (optimize-expr* e)
  (cond
    [(literal-expr? e) e]
    [(var-ref-expr? e) e]
    [(void-expr? e) e]
    [(define-var-expr? e)
     (struct-copy define-var-expr e
                  [init (and (define-var-expr-init e)
                             (optimize-expr (define-var-expr-init e)))])]
    [(define-fun-expr? e)
     (struct-copy define-fun-expr e
                  [body (optimize-expr (define-fun-expr-body e))])]
    [(assign-expr? e)
     (struct-copy assign-expr e
                  [target (optimize-expr (assign-expr-target e))]
                  [rhs (optimize-expr (assign-expr-rhs e))])]
    [(if-expr? e)
     (struct-copy if-expr e
                  [test (optimize-expr (if-expr-test e))]
                  [then (optimize-expr (if-expr-then e))]
                  [else (optimize-expr (if-expr-else e))])]
    [(when-expr? e)
     (struct-copy when-expr e
                  [test (optimize-expr (when-expr-test e))]
                  [body (map optimize-expr (when-expr-body e))])]
    [(while-expr? e)
     (struct-copy while-expr e
                  [test (optimize-expr (while-expr-test e))]
                  [body (map optimize-expr (while-expr-body e))])]
    [(return-expr? e)
     (struct-copy return-expr e
                  [value (and (return-expr-value e)
                              (optimize-expr (return-expr-value e)))])]
    [(begin-expr? e)
     (struct-copy begin-expr e [exprs (map optimize-expr (begin-expr-exprs e))])]
    [(call-expr? e)
     (struct-copy call-expr e [rands (map optimize-expr (call-expr-rands e))])]
    [(lambda-ptr-expr? e) e]
    [(call-ptr-expr? e)
     (struct-copy call-ptr-expr e
                  [target (optimize-expr (call-ptr-expr-target e))]
                  [rands (map optimize-expr (call-ptr-expr-rands e))])]
    [(prim-app-expr? e)
     (define rands
       (for/list ([r (in-list (prim-app-expr-rands e))])
         (if (or (type? r) (symbol? r)) r (optimize-expr r))))
     (define e* (struct-copy prim-app-expr e [rands rands]))
     (or (fold-prim e*) e*)]
    [(field-ref-expr? e)
     (struct-copy field-ref-expr e [base (optimize-expr (field-ref-expr-base e))])]
    [(index-ref-expr? e)
     (struct-copy index-ref-expr e
                  [base (optimize-expr (index-ref-expr-base e))]
                  [index (optimize-expr (index-ref-expr-index e))])]
    [(deref-expr? e)
     (struct-copy deref-expr e [base (optimize-expr (deref-expr-base e))])]
    [(addr-of-expr? e)
     (struct-copy addr-of-expr e [place (optimize-expr (addr-of-expr-place e))])]
    [(make-expr? e)
     (struct-copy make-expr e
                  [fields (for/list ([entry (in-list (make-expr-fields e))])
                            (cons (car entry) (optimize-expr (cdr entry))))])]
    [(zero-expr? e) e]
    [(array-of-expr? e)
     (struct-copy array-of-expr e [exprs (map optimize-expr (array-of-expr-exprs e))])]
    [(asm-expr? e) e]
    [else (errorf "cannot optimize expression: ~a" e)]))

(define (optimize-module m)
  (struct-copy rt-module m
               [defs (map optimize-expr (rt-module-defs m))]))
