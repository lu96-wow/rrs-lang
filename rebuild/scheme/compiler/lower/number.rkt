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
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "object.rkt"
         "boundary.rkt"
         "fixnum-fast.rkt")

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
     (emit-runtime-helper-call! st 'scheme.numbers/bignum-init (list obj (core-i (if neg? 1 0)) (core-i count)))
     (for ([limb (in-list limbs)] [i (in-naturals)])
       (emit-runtime-helper-call! st 'scheme.numbers/bignum-set-limb (list obj (core-i i) (core-i limb))))
     obj]))

;; ---------------------------------------------------------------------------
;; GC-safe integer arithmetic

(define (emit-sized-int-call! st size-entry into-entry args
                               [result-slot #f])
  ;; GC-safe variable-size integer helper protocol.  Both alloc and no-alloc
  ;; branches write the final value into one caller-owned result slot; callers
  ;; that already own a fast/slow join slot pass it here instead of allocating
  ;; a second temporary destination.
  (define size-slot
    (emit-runtime-helper-call! st size-entry args))
  (define raw-size (raw-fixnum! st size-slot 'int-size))
  (define nz (new-vreg! st raw-type 'raw "int-size-nz"))
  (emit! st 'cmp #f 'ne (core-v nz) raw-size (core-i 0))
  (define alloc-label (fresh-block-label! st))
  (define noalloc-label (fresh-block-label! st))
  (define merge-label (fresh-block-label! st))
  (define result-slot*
    (or result-slot (new-temp-slot! st 'int-result)))
  (emit-term! st 'brnz #f (core-v nz) alloc-label noalloc-label)
  (start-block! st alloc-label)
  (define obj (alloc-object! st raw-size))
  (emit-runtime-helper-call! st into-entry (append args (list obj)) result-slot*)
  (emit-term! st 'jump #f merge-label)
  (start-block! st noalloc-label)
  (emit-runtime-helper-call! st into-entry (append args (list (core-i 0))) result-slot*)
  (emit-term! st 'jump #f merge-label)
  (start-block! st merge-label)
  (core-s result-slot*))

(define (slow-binary-int! st name a b [result-slot #f])
  (case name
    [(+ add1) (emit-sized-int-call! st 'scheme.numbers/int-add-size
                                    'scheme.numbers/int-add-into (list a b)
                                    result-slot)]
    [(- sub1) (emit-sized-int-call! st 'scheme.numbers/int-sub-size
                                    'scheme.numbers/int-sub-into (list a b)
                                    result-slot)]
    [(*) (emit-sized-int-call! st 'scheme.numbers/int-mul-size
                               'scheme.numbers/int-mul-into (list a b)
                               result-slot)]
    [(quotient) (emit-sized-int-call! st 'scheme.numbers/int-quotient-size
                                      'scheme.numbers/int-quotient-into (list a b)
                                      result-slot)]
    [(remainder) (emit-sized-int-call! st 'scheme.numbers/int-remainder-size
                                       'scheme.numbers/int-remainder-into (list a b)
                                       result-slot)]
    [(modulo) (emit-sized-int-call! st 'scheme.numbers/int-modulo-size
                                    'scheme.numbers/int-modulo-into (list a b)
                                    result-slot)]))

(define (slow-unary-int! st kind a [result-slot #f])
  (case kind
    [(neg) (emit-sized-int-call! st 'scheme.numbers/int-neg-size
                                 'scheme.numbers/int-neg-into (list a)
                                 result-slot)]
    [(abs) (emit-sized-int-call! st 'scheme.numbers/int-abs-size
                                 'scheme.numbers/int-abs-into (list a)
                                 result-slot)]))

(define (emit-fixnum-binary-trap! st op a b)
  ;; Strict fx*/safe-fixnum path: non-fixnum operands or a result that leaves
  ;; the 61-bit payload range goes straight to the scheme trap.
  (define trap-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define result-slot (new-temp-slot! st 'fx-result))
  (emit-fixnum-binary-fast! st op a b trap-label result-slot done-label)
  (start-block! st trap-label)
  (emit-term! st 'trap #f)
  (start-block! st done-label)
  (core-s result-slot))

(define (emit-fixnum-unary-trap! st op a)
  (define trap-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define result-slot (new-temp-slot! st 'fx-result))
  (emit-fixnum-unary-fast! st op a trap-label result-slot done-label)
  (start-block! st trap-label)
  (emit-term! st 'trap #f)
  (start-block! st done-label)
  (core-s result-slot))

(define (binary-int! st name a b)
  (case name
    [(+ add1 - sub1 *)
     ;; Guarded fixnum fast path; the existing size/alloc/into protocol stays
     ;; as the bignum/mixed-type slow path.
     (define slow-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (define result-slot (new-temp-slot! st 'int-fast-result))
     (define fast-name
       (case name
         [(+ add1) 'add]
         [(- sub1) 'sub]
         [(*) 'mul]))
     (emit-fixnum-binary-fast! st fast-name a b slow-label
                               result-slot done-label)
     (start-block! st slow-label)
     (slow-binary-int! st name a b result-slot)
     (emit-term! st 'jump #f done-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [else (slow-binary-int! st name a b)]))

(define (unary-int! st kind a)
  (case kind
    [(neg abs)
     (define slow-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (define result-slot (new-temp-slot! st 'int-fast-result))
     (emit-fixnum-unary-fast! st kind a slow-label result-slot done-label)
     (start-block! st slow-label)
     (slow-unary-int! st kind a result-slot)
     (emit-term! st 'jump #f done-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [else (slow-unary-int! st kind a)]))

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

(define (cmp-cc-for name)
  (case name
    [(= fx=) 'eq] [(< fx<) 'lt] [(> fx>) 'gt]
    [(<= fx<=) 'le] [(>= fx>=) 'ge]
    [else (scheme-fail 'scheme-lower "bad compare op" name #f)]))

(define (cmp-code-for name)
  (case name
    [(=) 0] [(<) 1] [(>) 2] [(<=) 3] [(>=) 4]
    [else (scheme-fail 'scheme-lower "bad integer compare op" name #f)]))

(define (emit-compare-chain! st name slots #:fixnum-only? [fixnum-only? #f])
  ;; Each pair first takes a tagged-fixnum fast path (direct tagged compare).
  ;; Non-fixnum operands either trap (fx comparisons) or call int-cmp as the
  ;; slow path (generic exact-integer comparisons) and rejoin the chain.
  (define result-slot (new-temp-slot! st 'cmp-result))
  (define slow-result-slot
    (and (not fixnum-only?) (new-temp-slot! st 'cmp-slow-result)))
  (define false-label (fresh-block-label! st))
  (define trap-label (and fixnum-only? (fresh-block-label! st)))
  (define done-label (fresh-block-label! st))
  (define cc (cmp-cc-for name))
  (define op (if fixnum-only? 0 (cmp-code-for name)))
  (let loop ([rest slots])
    (cond
      [(or (null? rest) (null? (cdr rest)))
       (store-slot! st result-slot (core-i scheme-imm-true))
       (emit-term! st 'jump #f done-label)]
      [else
       (define a (core-s (car rest)))
       (define b (core-s (cadr rest)))
       (define a-v (ensure-vreg! st a val-type 'value "cmp-a"))
       (define b-v (ensure-vreg! st b val-type 'value "cmp-b"))
       (define fast-label (fresh-block-label! st))
       (define slow-label (if fixnum-only? trap-label (fresh-block-label! st)))
       (define after-label (fresh-block-label! st))
       (emit-fixnum-binary-tag-branch! st a-v b-v fast-label slow-label "cmp")
       (define fast-cond (fixnum-raw-cmp st cc a-v b-v "cmp-fast"))
       (emit-term! st 'brnz #f fast-cond after-label false-label)
       (unless fixnum-only?
         (start-block! st slow-label)
         (define b-op
           (emit-runtime-helper-call! st 'scheme.numbers/int-cmp
                                      (list a b (core-i op))
                                      slow-result-slot))
         (define b-val (ensure-vreg! st b-op val-type 'value "cmp-slow-bool"))
         (define flag (new-vreg! st raw-type 'raw "cmp-slow-flag"))
         (emit! st 'cmp #f 'ne (core-v flag) b-val (core-i scheme-imm-false))
         (emit-term! st 'brnz #f (core-v flag) after-label false-label))
       (start-block! st after-label)
       (loop (cdr rest))]))
  (start-block! st false-label)
  (store-slot! st result-slot (core-i scheme-imm-false))
  (emit-term! st 'jump #f done-label)
  (when fixnum-only?
    (start-block! st trap-label)
    (emit-term! st 'trap #f))
  (start-block! st done-label)
  (core-s result-slot))

(define (emit-tag-predicate-with-slow! st slot helper-name true-on-fixnum?)
  ;; int?/bignum?: fixnum tag decides immediately; other values call the
  ;; runtime bignum check helper.
  (define result-slot (new-temp-slot! st 'int-p-result))
  (define slow-label (fresh-block-label! st))
  (define fast-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define v (ensure-vreg! st (core-s slot) val-type 'value "intp-v"))
  (define low (fixnum-raw-binop st 'and v (core-i scheme-tag-mask) "intp-tag"))
  (define is-fixnum (fixnum-raw-cmp st 'eq low (core-i scheme-fixnum-tag)
                                    "intp-fixnum"))
  (emit-term! st 'brnz #f is-fixnum fast-label slow-label)
  (start-block! st fast-label)
  (store-slot! st result-slot
               (core-i (if true-on-fixnum? scheme-imm-true scheme-imm-false)))
  (emit-term! st 'jump #f done-label)
  (start-block! st slow-label)
  (emit-runtime-helper-call! st helper-name (list (core-s slot)) result-slot)
  (emit-term! st 'jump #f done-label)
  (start-block! st done-label)
  (core-s result-slot))

(define (emit-int-cmp0-fast! st slot op-code cc)
  ;; zero?/positive?/negative? fast path compares the tagged fixnum directly
  ;; against tagged zero (1); non-fixnums call int-cmp.
  (define result-slot (new-temp-slot! st 'cmp0-result))
  (define slow-label (fresh-block-label! st))
  (define fast-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define v (ensure-vreg! st (core-s slot) val-type 'value "cmp0-v"))
  (define low (fixnum-raw-binop st 'and v (core-i scheme-tag-mask) "cmp0-tag"))
  (define is-fixnum (fixnum-raw-cmp st 'eq low (core-i scheme-fixnum-tag)
                                    "cmp0-fixnum"))
  (emit-term! st 'brnz #f is-fixnum fast-label slow-label)
  (start-block! st fast-label)
  (define cond (fixnum-raw-cmp st cc v (core-i scheme-fixnum-zero) "cmp0-fast"))
  (store-slot! st result-slot (tag-bool! st cond))
  (emit-term! st 'jump #f done-label)
  (start-block! st slow-label)
  (emit-runtime-helper-call! st 'scheme.numbers/int-cmp
                             (list (core-s slot) (const-fixnum 0) (core-i op-code))
                             result-slot)
  (emit-term! st 'jump #f done-label)
  (start-block! st done-label)
  (core-s result-slot))

(define (emit-int-parity-fast! st slot odd?)
  ;; The tagged payload bit 0 lives at bit 3 (8 * n + 1).
  (define result-slot (new-temp-slot! st 'parity-result))
  (define slow-label (fresh-block-label! st))
  (define fast-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define v (ensure-vreg! st (core-s slot) val-type 'value "parity-v"))
  (define low (fixnum-raw-binop st 'and v (core-i scheme-tag-mask) "parity-tag"))
  (define is-fixnum (fixnum-raw-cmp st 'eq low (core-i scheme-fixnum-tag)
                                    "parity-fixnum"))
  (emit-term! st 'brnz #f is-fixnum fast-label slow-label)
  (start-block! st fast-label)
  (define bit (fixnum-raw-binop st 'and v (core-i (arithmetic-shift 1 scheme-tag-bits))
                                "parity-bit"))
  (define cond (fixnum-raw-cmp st (if odd? 'ne 'eq) bit (core-i 0)
                               "parity-fast"))
  (store-slot! st result-slot (tag-bool! st cond))
  (emit-term! st 'jump #f done-label)
  (start-block! st slow-label)
  (emit-runtime-helper-call!
   st (if odd? 'scheme.numbers/int-odd-p
          'scheme.numbers/int-even-p)
   (list (core-s slot))
   result-slot)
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
            (emit-runtime-helper-call! st entry (list acc (core-s (car rest)))))
          (loop next (cdr rest))]))]))

(define (fold-fixnum-binop! st op slots)
  (cond
    [(null? (cdr slots)) (core-s (car slots))]
    [else
     (let loop ([acc (core-s (car slots))] [rest (cdr slots)])
       (cond
         [(null? rest) acc]
         [else
          (define next
            (emit-fixnum-binary-trap! st op acc (core-s (car rest))))
          (loop next (cdr rest))]))]))

(define (emit-fixnum-predicate! st slot)
  ;; fixnum? is a pure low-tag test and never needs a boundary call.
  (define v (ensure-vreg! st (core-s slot) val-type 'value "fixnump-v"))
  (define low (fixnum-raw-binop st 'and v (core-i scheme-tag-mask) "fixnump-tag"))
  (define is-fixnum (fixnum-raw-cmp st 'eq low (core-i scheme-fixnum-tag)
                                    "fixnump-ok"))
  (tag-bool! st is-fixnum))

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
     (emit-compare-chain! st name arg-slots)]
    [(zero? positive? negative?)
     (arity=? 1)
     (define op (case name [(zero?) 0] [(positive?) 2] [(negative?) 1]))
     (define cc (case name [(zero?) 'eq] [(positive?) 'gt] [(negative?) 'lt]))
     (emit-int-cmp0-fast! st (car arg-slots) op cc)]
    [(even? odd?)
     (arity=? 1)
     (emit-int-parity-fast! st (car arg-slots) (eq? name 'odd?))]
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
     (emit-tag-predicate-with-slow! st (car arg-slots)
                                    'scheme.numbers/int-p #t)]
    [(fixnum?)
     (arity=? 1)
     (emit-fixnum-predicate! st (car arg-slots))]
    [(bignum?)
     (arity=? 1)
     (emit-tag-predicate-with-slow! st (car arg-slots)
                                    'scheme.numbers/bignum-p #f)]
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
     (emit-runtime-helper-call! st (if (eq? name 'eqv?)
                   'scheme.hash/value-eqv
                   'scheme.hash/value-equal) (list (core-s (car arg-slots)) (core-s (cadr arg-slots))))]
    ;; -----------------------------------------------------------------------
    ;; safe fixnum operations
    [(fx+ fx*)
     (cond
       [(null? arg-slots) (const-fixnum (if (eq? name 'fx+) 0 1))]
       [else
        (fold-fixnum-binop! st (if (eq? name 'fx+) 'add 'mul) arg-slots)])]
    [(fx-)
     (unless (pair? arg-slots)
       (scheme-fail 'scheme-lower "fx- expects at least 1 argument" name src))
     (if (null? (cdr arg-slots))
         (emit-fixnum-unary-trap! st 'neg (core-s (car arg-slots)))
         (fold-fixnum-binop! st 'sub arg-slots))]
    [(fxquotient fxremainder fxmodulo)
     (arity=? 2)
     (emit-runtime-helper-call! st (case name
                    [(fxquotient) 'scheme.numbers/fx-quotient]
                    [(fxremainder) 'scheme.numbers/fx-remainder]
                    [(fxmodulo) 'scheme.numbers/fx-modulo]) (list (core-s (car arg-slots)) (core-s (cadr arg-slots))))]
    [(fxabs)
     (arity=? 1)
     (emit-fixnum-unary-trap! st 'abs (core-s (car arg-slots)))]
    [(fx= fx< fx> fx<= fx>=)
     (emit-compare-chain! st name arg-slots #:fixnum-only? #t)]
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
        (fold-fixnum-binop! st
                            (case name
                              [(fxand) 'and]
                              [(fxior) 'or]
                              [(fxxor) 'xor])
                            arg-slots)])]
    [(fxnot)
     (arity=? 1)
     (emit-fixnum-unary-trap! st 'not (core-s (car arg-slots)))]
    [(fxlshift fxrshift)
     (arity=? 2)
     (emit-runtime-helper-call! st (if (eq? name 'fxlshift)
                      'scheme.numbers/fx-lshift
                      'scheme.numbers/fx-rshift) (list (core-s (car arg-slots)) (core-s (cadr arg-slots))))]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a numeric primitive: ~a" name)
                  name src)]))
