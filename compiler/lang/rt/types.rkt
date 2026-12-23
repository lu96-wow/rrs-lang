#lang racket/base

;; rt frontend type representation, layout queries, and integer-literal
;; unification.
;;
;; Primitive scalar types are interned symbols; compound types are struct
;; variants.  Nominal struct references carry an opaque `type-id` owned by the
;; declaration layer.  Integer literals start as fresh integer type variables
;; (`ivar`), unify by context, default to s64, and are range checked against
;; their resolved concrete integer type.

(provide (struct-out rt-signature)
         (struct-out ptr-type)
         (struct-out array-type)
         (struct-out lambda-ptr-type)
         (struct-out struct-type)
         rt-primitive-type-names
         rt-int-type-names
         rt-type?
         rt-type=?
         rt-type-display
         rt-type->datum
         rt-int-type?
         rt-signed-int-type?
         rt-unsigned-int-type?
         rt-int-width
         rt-int-range
         rt-scalar-type?
         rt-aggregate-type?
         rt-pointer-like-type?
         rt-storable-type?
         rt-return-type?
         int-literal-fits?
         rt-int-ish?
         rt-normalize-int
         type-size
         type-align
         type-size-align
         align-up
         ivar ivar?
         ivar-id
         make-tc-state
         fresh-ivar!
         deref
         unify-int!
         ensure-compat!
         join-branch-types!
         finalize-type
         rt-type-compatible?)

(require racket/list
         racket/string
         "diagnostic.rkt")

;; Declared function signature: vector of parameter types plus result type.
(struct rt-signature (param-types ret) #:transparent)

;; Compound types.  Array counts are positive exact integers; lambda-ptr
;; parameter lists are vectors.  Struct type identity is nominal via `id`.
(struct ptr-type (elem) #:transparent)
(struct array-type (elem count) #:transparent)
(struct lambda-ptr-type (params ret) #:transparent)
(struct struct-type (id) #:transparent)

(define rt-int-type-names
  '(b8 b16 b32 b64 s8 s16 s32 s64))

(define rt-primitive-type-names
  (append rt-int-type-names '(bool void never addr)))

(define (rt-int-type? t) (and (symbol? t) (memq t rt-int-type-names) #t))
(define (rt-signed-int-type? t) (and (symbol? t) (memq t '(s8 s16 s32 s64)) #t))
(define (rt-unsigned-int-type? t) (and (symbol? t) (memq t '(b8 b16 b32 b64)) #t))

(define (rt-int-width t)
  (case t
    [(b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32) 32]
    [(b64 s64) 64]
    [else #f]))

(define (rt-int-range t)
  (define w (rt-int-width t))
  (unless (and w (rt-int-type? t))
    (raise-argument-error 'rt-int-range "integer type" t))
  (if (rt-signed-int-type? t)
      (values (- (expt 2 (sub1 w))) (sub1 (expt 2 (sub1 w))))
      (values 0 (sub1 (expt 2 w)))))

(define (int-literal-fits? t value)
  (and (rt-int-type? t)
       (exact-integer? value)
       (let-values ([(lo hi) (rt-int-range t)])
         (and (<= lo value) (<= value hi)))))

(define (rt-normalize-int t value)
  (unless (rt-int-type? t)
    (raise-argument-error 'rt-normalize-int "integer type" t))
  (unless (exact-integer? value)
    (raise-argument-error 'rt-normalize-int "exact integer" value))
  (define w (rt-int-width t))
  (define mask (sub1 (expt 2 w)))
  (define bits (bitwise-and value mask))
  (if (rt-signed-int-type? t)
      (let ([sign (expt 2 (sub1 w))])
        (if (>= bits sign) (- bits (expt 2 w)) bits))
      bits))

(define (rt-scalar-type? t)
  (or (rt-int-type? t)
      (memq t '(bool addr void never))
      (ptr-type? t)
      (lambda-ptr-type? t)))

(define (rt-aggregate-type? t)
  (or (array-type? t) (struct-type? t)))

(define (rt-pointer-like-type? t)
  (or (eq? t 'addr) (ptr-type? t)))

;; Types that can occupy storage (locals, globals, params, aggregate fields).
;; void/never have no runtime value; arrays/lambda-ptr signatures recursively
;; reject them in value positions.
(define (rt-storable-type? t)
  (cond
    [(memq t '(void never)) #f]
    [(symbol? t) (rt-type? t)]
    [(ptr-type? t) (rt-type? t)]
    [(array-type? t)
     (and (rt-type? t)
          (rt-storable-type? (array-type-elem t)))]
    [(lambda-ptr-type? t)
     (and (rt-type? t)
          (for/and ([p (in-vector (lambda-ptr-type-params t))])
            (rt-storable-type? p))
          (let ([r (lambda-ptr-type-ret t)])
            (or (memq r '(void never))
                (rt-storable-type? r))))]
    [(struct-type? t) (rt-type? t)]
    [else #f]))

(define (rt-return-type? t)
  (and (rt-type? t)
       (or (memq t '(void never))
           (rt-storable-type? t))))

(define (rt-type? t)
  (cond
    [(memq t rt-primitive-type-names) #t]
    [(ptr-type? t) (rt-type? (ptr-type-elem t))]
    [(array-type? t)
     (and (rt-type? (array-type-elem t))
          (exact-integer? (array-type-count t))
          (> (array-type-count t) 0))]
    [(lambda-ptr-type? t)
     (and (vector? (lambda-ptr-type-params t))
          (andmap rt-type? (vector->list (lambda-ptr-type-params t)))
          (rt-type? (lambda-ptr-type-ret t)))]
    [(struct-type? t) (not (eq? (struct-type-id t) #f))]
    [(ivar? t) #t]
    [else #f]))

(define (rt-type=? a b)
  (cond
    [(and (symbol? a) (symbol? b)) (eq? a b)]
    [(and (ptr-type? a) (ptr-type? b))
     (rt-type=? (ptr-type-elem a) (ptr-type-elem b))]
    [(and (array-type? a) (array-type? b))
     (and (= (array-type-count a) (array-type-count b))
          (rt-type=? (array-type-elem a) (array-type-elem b)))]
    [(and (lambda-ptr-type? a) (lambda-ptr-type? b))
     (and (= (vector-length (lambda-ptr-type-params a))
             (vector-length (lambda-ptr-type-params b)))
          (for/and ([x (in-vector (lambda-ptr-type-params a))]
                    [y (in-vector (lambda-ptr-type-params b))])
            (rt-type=? x y))
          (rt-type=? (lambda-ptr-type-ret a) (lambda-ptr-type-ret b)))]
    [(and (struct-type? a) (struct-type? b))
     (equal? (struct-type-id a) (struct-type-id b))]
    [(and (ivar? a) (ivar? b)) (= (ivar-id a) (ivar-id b))]
    [else #f]))

(define (rt-type-display t)
  (cond
    [(ivar? t) "integer"]
    [(symbol? t) (symbol->string t)]
    [(ptr-type? t) (format "(ptr ~a)" (rt-type-display (ptr-type-elem t)))]
    [(array-type? t)
     (format "(array ~a ~a)" (rt-type-display (array-type-elem t))
             (array-type-count t))]
    [(lambda-ptr-type? t)
     (format "(lambda-ptr (~a) ~a)"
             (string-join
              (for/list ([p (in-vector (lambda-ptr-type-params t))])
                (rt-type-display p))
              " ")
             (rt-type-display (lambda-ptr-type-ret t)))]
    [(struct-type? t) (format "~a" (struct-type-id t))]
    [else (format "~s" t)]))

;; Printable datum view for diagnostics/dumps only; never consumed by passes.
(define (rt-type->datum t)
  (cond
    [(symbol? t) t]
    [(ptr-type? t) (list 'ptr (rt-type->datum (ptr-type-elem t)))]
    [(array-type? t)
     (list 'array (rt-type->datum (array-type-elem t)) (array-type-count t))]
    [(lambda-ptr-type? t)
     (list 'lambda-ptr
           (for/list ([p (in-vector (lambda-ptr-type-params t))])
             (rt-type->datum p))
           (rt-type->datum (lambda-ptr-type-ret t)))]
    [(struct-type? t) (struct-type-id t)]
    [(ivar? t) (list 'ivar (ivar-id t))]
    [else t]))

;; ---------------------------------------------------------------------------
;; layout queries

(define (align-up n a)
  (unless (and (exact-integer? n) (>= n 0))
    (raise-argument-error 'align-up "non-negative exact integer" n))
  (unless (and (exact-integer? a) (> a 0))
    (raise-argument-error 'align-up "positive exact integer" a))
  (* a (quotient (+ n a -1) a)))

;; `struct-lookup` is called with a struct type-id and must return either #f
;; (unknown struct) or a pair (size . align).  It is supplied by the
;; declaration/layout layer; types.rkt never consults a name table itself.
(define (type-size-align t struct-lookup)
  (cond
    [(rt-int-type? t) (values (quotient (rt-int-width t) 8)
                              (quotient (rt-int-width t) 8))]
    [(eq? t 'bool) (values 1 1)]
    [(memq t '(void never)) (values 0 1)]
    [(eq? t 'addr) (values 8 8)]
    [(ptr-type? t) (values 8 8)]
    [(lambda-ptr-type? t) (values 8 8)]
    [(array-type? t)
     (define-values (esize ealign)
       (type-size-align (array-type-elem t) struct-lookup))
     (values (* esize (array-type-count t)) ealign)]
    [(struct-type? t)
     (define pair (struct-lookup (struct-type-id t)))
     (unless (pair? pair)
       (raise-argument-error 'type-size-align "known struct type-id" t))
     (values (car pair) (cdr pair))]
    [else
     (raise-argument-error 'type-size-align "rt-type?" t)]))

(define (type-size t struct-lookup)
  (let-values ([(size _align) (type-size-align t struct-lookup)])
    size))

(define (type-align t struct-lookup)
  (let-values ([(_size align) (type-size-align t struct-lookup)])
    align))

;; ---------------------------------------------------------------------------
;; integer type variables and compatibility

;; An integer type variable ranges over any concrete integer type.
(struct ivar (id) #:transparent)

(struct tc-state (subst next) #:mutable)

(define (make-tc-state)
  (tc-state (make-hasheq) 0))

(define (fresh-ivar! st)
  (define id (tc-state-next st))
  (set-tc-state-next! st (add1 id))
  (ivar id))

(define (rt-int-ish? t) (or (ivar? t) (rt-int-type? t)))

(define (deref st t)
  (if (ivar? t)
      (let ([v (hash-ref (tc-state-subst st) (ivar-id t) #f)])
        (if v (deref st v) t))
      t))

(define (bind-ivar! st var val)
  (define v (deref st var))
  (unless (ivar? v)
    (raise-argument-error 'bind-ivar! "unresolved ivar" var))
  (hash-set! (tc-state-subst st) (ivar-id v) val))

(define (rt-type-compatible? actual expected)
  (or (eq? actual 'never)
      (rt-type=? actual expected)))

(define (unify-int! st a0 b0 who form)
  (define a (deref st a0))
  (define b (deref st b0))
  (cond
    [(not (rt-int-ish? a))
     (type-error
      (format "~a expects an integer, got ~a" who (rt-type-display a))
      form)]
    [(not (rt-int-ish? b))
     (type-error
      (format "~a expects an integer, got ~a" who (rt-type-display b))
      form)]
    [(and (ivar? a) (ivar? b))
     (if (= (ivar-id a) (ivar-id b))
         a
         (begin (bind-ivar! st a b) b))]
    [(ivar? a) (bind-ivar! st a b) b]
    [(ivar? b) (bind-ivar! st b a) a]
    [(rt-type=? a b) a]
    [else
     (type-error
      (format "~a operands have mismatched integer types: ~a and ~a"
              who (rt-type-display a) (rt-type-display b))
      form)]))

;; Constrain `actual` against `expected`.  Only integer literal variables may
;; unify; concrete types must match identically (never is bottom-compatible).
(define (ensure-compat! st actual0 expected0 who form)
  (define actual (deref st actual0))
  (define expected (deref st expected0))
  (cond
    [(eq? actual 'never) actual]
    [(and (ivar? actual) (ivar? expected))
     (unify-int! st actual expected who form)]
    [(ivar? actual)
     (cond
       [(rt-int-type? expected)
        (bind-ivar! st actual expected)
        expected]
       [else
        (type-error
         (format "~a has type integer, expected ~a" who (rt-type-display expected))
         form)])]
    [(ivar? expected)
     (cond
       [(rt-int-type? actual)
        (bind-ivar! st expected actual)
        actual]
       [else
        (type-error
         (format "~a has type ~a, expected integer" who (rt-type-display actual))
         form)])]
    [(rt-type=? actual expected) actual]
    [else
     (type-error
      (format "~a has type ~a, expected ~a"
              who (rt-type-display actual) (rt-type-display expected))
      form)]))

(define (join-branch-types! st a0 b0 form)
  (define a (deref st a0))
  (define b (deref st b0))
  (cond
    [(and (eq? a 'never) (eq? b 'never)) 'never]
    [(eq? a 'never) b]
    [(eq? b 'never) a]
    [(and (ivar? a) (ivar? b)) (unify-int! st a b "if" form)]
    [(ivar? a)
     (cond
       [(rt-int-type? b) (bind-ivar! st a b) b]
       [else
        (type-error
         (format "if branches have incompatible types: ~a and ~a"
                 (rt-type-display a) (rt-type-display b))
         form)])]
    [(ivar? b)
     (cond
       [(rt-int-type? a) (bind-ivar! st b a) a]
       [else
        (type-error
         (format "if branches have incompatible types: ~a and ~a"
                 (rt-type-display a) (rt-type-display b))
         form)])]
    [(rt-type=? a b) a]
    [(and (eq? a 'void) (not (eq? b 'void)))
     (type-error
      (format "if branches cannot join void with ~a" (rt-type-display b))
      form)]
    [(and (eq? b 'void) (not (eq? a 'void)))
     (type-error
      (format "if branches cannot join ~a with void" (rt-type-display a))
      form)]
    [else
     (type-error
      (format "if branches have incompatible types: ~a and ~a"
              (rt-type-display a) (rt-type-display b))
      form)]))

(define (finalize-type st t0)
  (define t (deref st t0))
  (cond
    [(ivar? t) 's64]
    [(rt-int-type? t) t]
    [(symbol? t) t]
    [(ptr-type? t) (ptr-type (finalize-type st (ptr-type-elem t)))]
    [(array-type? t)
     (array-type (finalize-type st (array-type-elem t))
                 (array-type-count t))]
    [(lambda-ptr-type? t)
     (lambda-ptr-type
      (for/vector ([p (in-vector (lambda-ptr-type-params t))])
        (finalize-type st p))
      (finalize-type st (lambda-ptr-type-ret t)))]
    [(struct-type? t) t]
    [else t]))
