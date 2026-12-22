#lang racket/base

;; rt frontend type representation, type predicates, and integer-literal
;; unification.
;;
;; Primitive scalar types are interned symbols; compound types are struct
;; variants (no tagged-list type encodings).  Integer literals start as fresh
;; integer type variables, unify by context, default to s64, and are range
;; checked against their resolved concrete integer type.

(provide (struct-out rt-signature)
         (struct-out ptr-type)
         (struct-out array-type)
         (struct-out vector-type)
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
         int-literal-fits?
         rt-int-ish?
         rt-char-type? rt-string-type? rt-bytes-type?
         rt-equality-type?
         ivar ivar? ivar-id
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

;; Declared function signature: dense vector of parameter types plus result type.
(struct rt-signature (param-types ret) #:transparent)

;; Compound type variants.  Elements are concrete frontend types; array/vector
;; counts are positive exact integers.
(struct ptr-type (elem) #:transparent)
(struct array-type (elem count) #:transparent)
(struct vector-type (elem count) #:transparent)
(struct lambda-ptr-type (params ret) #:transparent)
(struct struct-type (id) #:transparent)

(define rt-int-type-names
  '(b8 b16 b32 b64 s8 s16 s32 s64))

(define rt-primitive-type-names
  (append rt-int-type-names
          '(bool char void never addr val string bytes)))

(define (rt-int-type? t) (memq t rt-int-type-names))
(define (rt-signed-int-type? t) (memq t '(s8 s16 s32 s64)))
(define (rt-unsigned-int-type? t) (memq t '(b8 b16 b32 b64)))

(define (rt-int-width t)
  (case t
    [(b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32 char) 32]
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

(define (rt-char-type? t) (eq? t 'char))
(define (rt-string-type? t) (eq? t 'string))
(define (rt-bytes-type? t) (eq? t 'bytes))

(define (rt-equality-type? t)
  (or (rt-int-type? t)
      (rt-char-type? t)
      (rt-string-type? t)
      (rt-bytes-type? t)))

(define (rt-type? t)
  (cond
    [(memq t rt-primitive-type-names) #t]
    [(ptr-type? t) (rt-type? (ptr-type-elem t))]
    [(array-type? t)
     (and (rt-type? (array-type-elem t))
          (positive-exact-integer? (array-type-count t)))]
    [(vector-type? t)
     (and (rt-type? (vector-type-elem t))
          (positive-exact-integer? (vector-type-count t)))]
    [(lambda-ptr-type? t)
     (and (vector? (lambda-ptr-type-params t))
          (andmap rt-type? (vector->list (lambda-ptr-type-params t)))
          (rt-type? (lambda-ptr-type-ret t)))]
    [(struct-type? t) (symbol? (struct-type-id t))]
    [(ivar? t) #t]
    [else #f]))

(define (positive-exact-integer? n)
  (and (exact-integer? n) (> n 0)))

(define (rt-type=? a b)
  (equal? a b))

(define (rt-type-display t)
  (cond
    [(ivar? t) "integer"]
    [(symbol? t) (symbol->string t)]
    [(ptr-type? t) (format "(ptr ~a)" (rt-type-display (ptr-type-elem t)))]
    [(array-type? t)
     (format "(array ~a ~a)" (rt-type-display (array-type-elem t))
             (array-type-count t))]
    [(vector-type? t)
     (format "(vector ~a ~a)" (rt-type-display (vector-type-elem t))
             (vector-type-count t))]
    [(lambda-ptr-type? t)
     (format "(lambda-ptr (~a) ~a)"
             (string-join (for/list ([p (in-vector (lambda-ptr-type-params t))])
                            (rt-type-display p))
                          " ")
             (rt-type-display (lambda-ptr-type-ret t)))]
    [(struct-type? t) (format "(struct ~a)" (struct-type-id t))]
    [else (format "~s" t)]))

;; Printable datum view for diagnostics/dumps only; never consumed by passes.
(define (rt-type->datum t)
  (cond
    [(symbol? t) t]
    [(ptr-type? t) (list 'ptr (rt-type->datum (ptr-type-elem t)))]
    [(array-type? t)
     (list 'array (rt-type->datum (array-type-elem t)) (array-type-count t))]
    [(vector-type? t)
     (list 'vector (rt-type->datum (vector-type-elem t)) (vector-type-count t))]
    [(lambda-ptr-type? t)
     (list 'lambda-ptr
           (for/list ([p (in-vector (lambda-ptr-type-params t))])
             (rt-type->datum p))
           (rt-type->datum (lambda-ptr-type-ret t)))]
    [(struct-type? t) (list 'struct (struct-type-id t))]
    [(ivar? t) (list 'ivar (ivar-id t))]
    [else t]))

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
  (hash-set! (tc-state-subst st) (ivar-id var) val))

(define (rt-type-compatible? actual expected)
  (or (rt-type=? actual expected)
      (eq? actual 'never)
      (and (eq? actual 'int-literal) (rt-int-type? expected))))

;; Unify two integer-ish types, returning the resolved representative.
(define (unify-int! st a0 b0 who form)
  (define a (deref st a0))
  (define b (deref st b0))
  (cond
    [(not (rt-int-ish? a))
     (type-error (format "~a expects an integer, got ~a" who (rt-type-display a))
                 form)]
    [(not (rt-int-ish? b))
     (type-error (format "~a expects an integer, got ~a" who (rt-type-display b))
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

;; Constrain `actual` against `expected`.  Unresolved integer variables bind to
;; concrete integer types; concrete mismatches report caller-specific context.
(define (ensure-compat! st actual0 expected0 who form)
  (define actual (deref st actual0))
  (define expected (deref st expected0))
  (cond
    [(eq? actual 'never) actual]
    [(eq? expected 'never) actual]
    [(and (ivar? actual) (ivar? expected))
     (unify-int! st actual expected who form)]
    [(ivar? actual)
     (cond
       [(rt-int-type? expected)
        (bind-ivar! st actual expected)
        expected]
       [else
        (type-error (format "~a has type integer, expected ~a"
                            who (rt-type-display expected))
                    form)])]
    [(ivar? expected)
     (cond
       [(rt-int-type? actual)
        (bind-ivar! st expected actual)
        actual]
       [else
        (type-error (format "~a has type ~a, expected integer"
                            who (rt-type-display actual))
                    form)])]
    [(rt-type=? actual expected) actual]
    [(and (ptr-type? actual) (ptr-type? expected))
     (ensure-compat! st (ptr-type-elem actual) (ptr-type-elem expected) who form)
     actual]
    [(and (array-type? actual) (array-type? expected))
     (if (= (array-type-count actual) (array-type-count expected))
         (begin
           (ensure-compat! st (array-type-elem actual) (array-type-elem expected)
                           who form)
           actual)
         (type-error (format "~a has type ~a, expected ~a"
                             who (rt-type-display actual)
                             (rt-type-display expected))
                     form))]
    [(and (vector-type? actual) (vector-type? expected))
     (if (= (vector-type-count actual) (vector-type-count expected))
         (begin
           (ensure-compat! st (vector-type-elem actual) (vector-type-elem expected)
                           who form)
           actual)
         (type-error (format "~a has type ~a, expected ~a"
                             who (rt-type-display actual)
                             (rt-type-display expected))
                     form))]
    [(and (lambda-ptr-type? actual) (lambda-ptr-type? expected))
     (define ap (lambda-ptr-type-params actual))
     (define ep (lambda-ptr-type-params expected))
     (if (= (vector-length ap) (vector-length ep))
         (begin
           (for ([a (in-vector ap)] [e (in-vector ep)])
             (ensure-compat! st a e who form))
           (ensure-compat! st (lambda-ptr-type-ret actual)
                           (lambda-ptr-type-ret expected) who form)
           actual)
         (type-error (format "~a has type ~a, expected ~a"
                             who (rt-type-display actual)
                             (rt-type-display expected))
                     form))]
    [else
     (type-error (format "~a has type ~a, expected ~a"
                         who (rt-type-display actual) (rt-type-display expected))
                 form)]))

(define (join-branch-types! st a0 b0 form)
  (define a (deref st a0))
  (define b (deref st b0))
  (cond
    [(eq? a 'never) b]
    [(eq? b 'never) a]
    [(and (rt-int-ish? a) (rt-int-ish? b))
     (unify-int! st a b 'if form)]
    [(rt-type=? a b) a]
    [else
     (type-error (format "if branches have incompatible types: ~a and ~a"
                         (rt-type-display a) (rt-type-display b))
                 form)]))

(define (finalize-type st t)
  (define r (deref st t))
  (cond
    [(ivar? r) 's64]
    [(ptr-type? r) (ptr-type (finalize-type st (ptr-type-elem r)))]
    [(array-type? r)
     (array-type (finalize-type st (array-type-elem r)) (array-type-count r))]
    [(vector-type? r)
     (vector-type (finalize-type st (vector-type-elem r)) (vector-type-count r))]
    [(lambda-ptr-type? r)
     (lambda-ptr-type
      (for/vector ([p (in-vector (lambda-ptr-type-params r))])
        (finalize-type st p))
      (finalize-type st (lambda-ptr-type-ret r)))]
    [else r]))
