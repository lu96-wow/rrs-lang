#lang racket/base

;; Lowering for exact integers (fixnum/bignum), numeric predicates/comparisons,
;; equality, and safe fixnum operations.  Variable-size arithmetic uses the
;; same GC-safe protocol as object constructors: leaf size query -> scheme
;; may-gc allocation -> leaf operation writing the object and returning either
;; a normalized fixnum or the object pointer.

(provide lower-integer-literal!
         lower-number-prim!
         number-primitive?)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../errors.rkt"
         "state.rkt"
         "object.rkt")

(define numeric-prims
  '(+ - * quotient remainder modulo
    = < > <= >= zero? positive? negative? even? odd?
    abs add1 sub1 min max
    number? integer? exact-integer? fixnum? bignum? exact?
    most-positive-fixnum most-negative-fixnum fixnum-width
    fx+ fx- fx* fxquotient fxremainder fxmodulo fxabs
    fx= fx< fx> fx<= fx>= fxmin fxmax
    fxand fxior fxxor fxnot fxlshift fxrshift
    eqv? equal?))

(define (number-primitive? name) (and (memq name numeric-prims) #t))

(define (const-fixnum n) (core-i (scheme-tag-fixnum n)))

(define (lower-integer-literal! st n src)
  (cond
    [(fixnum? n) (core-i (scheme-tag-fixnum n))]
    [else
     (define neg? (< n 0))
     (define base (expt 2 32))
     (define limbs
       (let loop ([m (abs n)] [rev '()])
         (cond
           [(zero? m) (reverse rev)]
           [else
            (define-values (q r) (quotient/remainder m base))
            (loop q (cons r rev))])))
     (define count (length limbs))
     (define obj (alloc-object! st (core-i (+ 24 (* 8 count)))))
     (rt-call! st 'scheme.numbers/bignum-init 'void
               (list obj (core-i (if neg? 1 0)) (core-i count))
               '(raw raw raw))
     (for ([limb (in-list limbs)] [i (in-naturals)])
       (rt-call! st 'scheme.numbers/bignum-set-limb 'void
                 (list obj (core-i i) (core-i limb))
                 '(raw raw raw)))
     obj]))

;; ---------------------------------------------------------------------------
;; GC-safe integer arithmetic

(define (emit-sized-int-call! st size-entry into-entry args)
  (define size-slot
    (rt-call! st size-entry 'fixnum args (make-list (length args) 'raw)))
  (define raw-size (raw-fixnum! st size-slot 'int-size))
  (define nz (new-vreg! st raw-type 'raw "int-size-nz"))
  (emit! st 'cmp #f 'ne (core-v nz) raw-size (core-i 0))
  (define alloc-label (fresh-block-label! st))
  (define noalloc-label (fresh-block-label! st))
  (define merge-label (fresh-block-label! st))
  (define result-slot (new-temp-slot! st 'int-result))
  (emit-term! st 'brnz #f (core-v nz) alloc-label noalloc-label)
  (start-block! st alloc-label)
  (define obj (alloc-object! st raw-size))
  (rt-call! st into-entry 'raw (append args (list obj))
            (make-list (add1 (length args)) 'raw)
            result-slot)
  (emit-term! st 'jump #f merge-label)
  (start-block! st noalloc-label)
  (rt-call! st into-entry 'raw (append args (list (core-i 0)))
            (make-list (add1 (length args)) 'raw)
            result-slot)
  (emit-term! st 'jump #f merge-label)
  (start-block! st merge-label)
  (core-s result-slot))

(define (binary-int! st name a b)
  (case name
    [(+ add1) (emit-sized-int-call! st 'scheme.numbers/int-add-size
                                    'scheme.numbers/int-add-into (list a b))]
    [(- sub1) (emit-sized-int-call! st 'scheme.numbers/int-sub-size
                                    'scheme.numbers/int-sub-into (list a b))]
    [(*) (emit-sized-int-call! st 'scheme.numbers/int-mul-size
                               'scheme.numbers/int-mul-into (list a b))]
    [(quotient) (emit-sized-int-call! st 'scheme.numbers/int-quotient-size
                                      'scheme.numbers/int-quotient-into (list a b))]
    [(remainder) (emit-sized-int-call! st 'scheme.numbers/int-remainder-size
                                       'scheme.numbers/int-remainder-into (list a b))]
    [(modulo) (emit-sized-int-call! st 'scheme.numbers/int-modulo-size
                                    'scheme.numbers/int-modulo-into (list a b))]))

(define (unary-int! st kind a)
  (case kind
    [(neg) (emit-sized-int-call! st 'scheme.numbers/int-neg-size
                                 'scheme.numbers/int-neg-into (list a))]
    [(abs) (emit-sized-int-call! st 'scheme.numbers/int-abs-size
                                 'scheme.numbers/int-abs-into (list a))]))

(define (fold-binary-int! st name slots)
  (cond
    [(null? slots)
     (case name
       [(+) (const-fixnum 0)]
       [(*) (const-fixnum 1)]
       [else (scheme-fail 'scheme-lower "bad empty fold" name #f)])]
    [(null? (cdr slots)) (core-s (car slots))]
    [else
     (let loop ([acc (core-s (car slots))] [rest (cdr slots)])
       (cond
         [(null? rest) acc]
         [else
          (define next (binary-int! st name acc (core-s (car rest))))
          (loop next (cdr rest))]))]))

(define (emit-compare-chain! st entry-name slots op)
  (define result-slot (new-temp-slot! st 'cmp-result))
  (define fail-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (let loop ([rest slots])
    (cond
      [(or (null? rest) (null? (cdr rest)))
       (store-slot! st result-slot (core-i scheme-imm-true))
       (emit-term! st 'jump #f done-label)]
      [else
       (define b
         (rt-call! st entry-name 'boolean
                   (list (core-s (car rest)) (core-s (cadr rest))
                         (core-i op))
                   '(raw raw raw)))
       (define b-v (ensure-vreg! st b val-type 'value "cmp-bool"))
       (define flag (new-vreg! st raw-type 'raw "cmp-flag"))
       (emit! st 'cmp #f 'ne (core-v flag) b-v (core-i scheme-imm-false))
       (define next-label (fresh-block-label! st))
       (emit-term! st 'brnz #f (core-v flag) next-label fail-label)
       (start-block! st next-label)
       (loop (cdr rest))]))
  (start-block! st fail-label)
  (store-slot! st result-slot (core-i scheme-imm-false))
  (emit-term! st 'jump #f done-label)
  (start-block! st done-label)
  (core-s result-slot))

(define (fold-raw-binop! st entry slots)
  (cond
    [(null? (cdr slots)) (core-s (car slots))]
    [else
     (let loop ([acc (core-s (car slots))] [rest (cdr slots)])
       (cond
         [(null? rest) acc]
         [else
          (define next
            (rt-call! st entry 'raw
                      (list acc (core-s (car rest))) '(raw raw)))
          (loop next (cdr rest))]))]))

(define (lower-number-prim! st name arg-slots src)
  (define (arity=? n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(+ *)
     (fold-binary-int! st name arg-slots)]
    [(-)
     (if (and (pair? arg-slots) (null? (cdr arg-slots)))
         (unary-int! st 'neg (core-s (car arg-slots)))
         (fold-binary-int! st name arg-slots))]
    [(add1 sub1)
     (arity=? 1)
     (binary-int! st name (core-s (car arg-slots)) (const-fixnum 1))]
    [(quotient remainder modulo)
     (arity=? 2)
     (binary-int! st name (core-s (car arg-slots))
                  (core-s (cadr arg-slots)))]
    [(= < > <= >=)
     (emit-compare-chain! st 'scheme.numbers/int-cmp arg-slots
                          (case name
                            [(=) 0] [(<) 1] [(>) 2] [(<=) 3] [(>=) 4]))]
    [(zero? positive? negative?)
     (arity=? 1)
     (define op (case name [(zero?) 0] [(positive?) 2] [(negative?) 1]))
     (rt-call! st 'scheme.numbers/int-cmp 'boolean
               (list (core-s (car arg-slots)) (const-fixnum 0) (core-i op))
               '(raw raw raw))]
    [(even? odd?)
     (arity=? 1)
     (rt-call! st
               (if (eq? name 'even?)
                   'scheme.numbers/int-even-p
                   'scheme.numbers/int-odd-p)
               'boolean (list (core-s (car arg-slots))) '(raw))]
    [(abs)
     (arity=? 1)
     (unary-int! st 'abs (core-s (car arg-slots)))]
    [(min max)
     (unless (pair? arg-slots)
       (scheme-fail 'scheme-lower
                    (format "~a expects at least 1 argument" name)
                    name src))
     (fold-raw-binop! st
                      (if (eq? name 'min)
                          'scheme.numbers/int-min-op
                          'scheme.numbers/int-max-op)
                      arg-slots)]
    [(number? integer? exact-integer? exact?)
     (arity=? 1)
     (rt-call! st 'scheme.numbers/int-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(fixnum?)
     (arity=? 1)
     (rt-call! st 'scheme.numbers/fixnum-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(bignum?)
     (arity=? 1)
     (rt-call! st 'scheme.numbers/bignum-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(most-positive-fixnum)
     (arity=? 0)
     (const-fixnum (- (expt 2 60) 1))]
    [(most-negative-fixnum)
     (arity=? 0)
     (const-fixnum (- (expt 2 60)))]
    [(fixnum-width)
     (arity=? 0)
     (const-fixnum 61)]
    [(eqv? equal?)
     (arity=? 2)
     (rt-call! st
               (if (eq? name 'eqv?)
                   'scheme.hash/value-eqv
                   'scheme.hash/value-equal)
               'boolean
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]
    ;; -----------------------------------------------------------------------
    ;; safe fixnum operations
    [(fx+ fx*)
     (cond
       [(null? arg-slots) (const-fixnum (if (eq? name 'fx+) 0 1))]
       [else
        (fold-raw-binop! st
                         (if (eq? name 'fx+) 'scheme.numbers/fx-add
                             'scheme.numbers/fx-mul)
                         arg-slots)])]
    [(fx-)
     (unless (pair? arg-slots)
       (scheme-fail 'scheme-lower "fx- expects at least 1 argument" name src))
     (if (null? (cdr arg-slots))
         (rt-call! st 'scheme.numbers/fx-neg 'raw
                   (list (core-s (car arg-slots))) '(raw))
         (fold-raw-binop! st 'scheme.numbers/fx-sub arg-slots))]
    [(fxquotient fxremainder fxmodulo)
     (arity=? 2)
     (rt-call! st (case name
                    [(fxquotient) 'scheme.numbers/fx-quotient]
                    [(fxremainder) 'scheme.numbers/fx-remainder]
                    [(fxmodulo) 'scheme.numbers/fx-modulo])
               'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]
    [(fxabs)
     (arity=? 1)
     (rt-call! st 'scheme.numbers/fx-abs 'raw
               (list (core-s (car arg-slots))) '(raw))]
    [(fx= fx< fx> fx<= fx>=)
     (emit-compare-chain! st 'scheme.numbers/fx-cmp arg-slots
                          (case name
                            [(fx=) 0] [(fx<) 1] [(fx>) 2]
                            [(fx<=) 3] [(fx>=) 4]))]
    [(fxmin fxmax)
     (unless (pair? arg-slots)
       (scheme-fail 'scheme-lower
                    (format "~a expects at least 1 argument" name)
                    name src))
     (fold-raw-binop! st
                      (if (eq? name 'fxmin)
                          'scheme.numbers/fx-min
                          'scheme.numbers/fx-max)
                      arg-slots)]
    [(fxand fxior fxxor)
     (cond
       [(null? arg-slots)
        (const-fixnum (if (eq? name 'fxand) -1 0))]
       [else
        (fold-raw-binop! st
                         (case name
                           [(fxand) 'scheme.numbers/fx-and]
                           [(fxior) 'scheme.numbers/fx-ior]
                           [(fxxor) 'scheme.numbers/fx-xor])
                         arg-slots)])]
    [(fxnot)
     (arity=? 1)
     (rt-call! st 'scheme.numbers/fx-not 'raw
               (list (core-s (car arg-slots))) '(raw))]
    [(fxlshift fxrshift)
     (arity=? 2)
     (rt-call! st (if (eq? name 'fxlshift)
                      'scheme.numbers/fx-lshift
                      'scheme.numbers/fx-rshift)
               'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a numeric primitive: ~a" name)
                  name src)]))
