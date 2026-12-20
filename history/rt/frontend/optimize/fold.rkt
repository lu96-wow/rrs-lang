#lang racket/base

;; Pure constant folding for primitive applications.

(provide fold-prim)

(require racket/list
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "../types.rkt")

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

(define (fold-int-binop-value prim a b t)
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
     (and v (normalize-int v t))]))

(define (fold-binop prim a b t src)
  (define v (fold-int-binop-value prim a b t))
  (and v (make-int-literal src t v)))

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
  (define (all-ints)
    (define vs (map int-literal-value es))
    (and (andmap (lambda (x) x) vs) vs))
  (define (all-bools)
    (define vs (map bool-literal-value es))
    (and (andmap (lambda (x) x) vs) (map car vs)))
  (define (fold-int-fold prim*)
    (define vs (all-ints))
    (and vs
         (>= (length vs) 2)
         (let loop ([rest (cdr vs)] [acc (car vs)])
           (cond
             [(null? rest) (make-int-literal src t acc)]
             [else
              (define next (fold-int-binop-value prim* acc (car rest) t))
              (and next (loop (cdr rest) next))]))))
  (define (fold-cmp-chain prim*)
    (define vs (all-ints))
    (and vs
         (>= (length vs) 2)
         (let loop ([rest (cdr vs)] [prev (car vs)] [ok #t])
           (cond
             [(null? rest) (make-bool-literal src ok)]
             [else
              (define cur (car rest))
              (define step
                (case prim*
                  [(=) (= prev cur)]
                  [(<) (< prev cur)]
                  [(<=) (<= prev cur)]
                  [(>) (> prev cur)]
                  [(>=) (>= prev cur)]
                  [else #f]))
              (loop (cdr rest) cur (and ok step))]))))
  (case prim
    [(+ - * / rem band bor bxor)
     (fold-int-fold prim)]
    [(neg)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal src t (- a)))]
    [(bnot)
     (define a (and (= 1 (length es)) (int-literal-value (car es))))
     (and a (make-int-literal src t (bitwise-not a)))]
    [(shl shr sar)
     (define ab (ints))
     (and ab (fold-shift prim (car ab) (cdr ab) t src))]
    [(= < <= > >=)
     (fold-cmp-chain prim)]
    [(!=)
     (define ab (ints))
     (and ab (fold-cmp prim (car ab) (cdr ab) src))]
    [(land lor)
     (define vs (all-bools))
     (and vs
          (>= (length vs) 2)
          (make-bool-literal src
                             (if (eq? prim 'land)
                                 (andmap (lambda (x) x) vs)
                                 (ormap (lambda (x) x) vs))))]
    [(lnot)
     (and (= 1 (length es))
          (let ([a (bool-literal-value (car es))])
            (and a (make-bool-literal src (not (car a))))))]
    [(sizeof alignof array-bytes)
     (define tops (and (= 1 (length rands)) (car rands)))
     (define typ (and (prim-type? tops) (prim-type-value tops)))
     (define n (and (type? typ)
                    (if (eq? prim 'alignof)
                        (type-align typ structs)
                        (type-size typ structs))))
     (and (exact-nonnegative-integer? n)
          (make-int-literal src t n))]
    [(offsetof)
     (define tops (and (= 2 (length rands)) (car rands)))
     (define fops (and (= 2 (length rands)) (cadr rands)))
     (define typ (and (prim-type? tops) (prim-type-value tops)))
     (define fk (and (prim-field? fops) (prim-field-value fops)))
     (define off (and (type? typ) fk
                      (type-field-offset typ fk structs)))
     (and off (make-int-literal src t off))]
    [(truncate zext sext bitcast)
     (define tops (and (= 2 (length rands)) (car rands)))
     (define target (and (prim-type? tops) (prim-type-value tops)))
     (define x (and (= 2 (length rands)) (int-literal-value (cadr rands))))
     ;; Only integer targets are folded here; char/pointer bitcasts stay in
     ;; lower so their language projection is preserved.
     (and (type-bnum? target) x
          (make-int-literal src t x))]
    [else #f]))
