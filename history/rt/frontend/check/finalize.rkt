#lang racket/base

;; Typed-AST finalization (resolve ivars) and literal range checking.

(provide finalize-expr
         finalize-place
         check-literal-ranges!
         check-type-equal?)

(require racket/list
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "../types.rkt"
         "state.rkt"
         "unify.rkt"
         "error.rkt")

;; ---------------------------------------------------------------------------
;; finalization + literal ranges

(define (finalize-expr e st)
  (define (ft t) (resolve-type-final t st))
  (define src (expr-src e))
  (case (ast-tag e)
    [(literal) (ast-literal src (ft (ast-type e)) (ast-ref e 0))]
    [(var) (ast-var src (ft (ast-type e)) (ast-ref e 0))]
    [(define-var)
     (ast-define-var src (ast-ref e 0) (ft (ast-ref e 1))
                     (and (ast-ref e 2) (finalize-expr (ast-ref e 2) st)))]
    [(set)
     (ast-set src (ft (ast-type e)) (finalize-place (ast-ref e 0) st)
              (finalize-expr (ast-ref e 1) st))]
    [(if)
     (ast-if src (ft (ast-type e))
             (finalize-expr (ast-ref e 0) st)
             (finalize-expr (ast-ref e 1) st)
             (finalize-expr (ast-ref e 2) st))]
    [(when)
     (ast-when src (ft (ast-type e))
               (finalize-expr (ast-ref e 0) st)
               (finalize-expr (ast-ref e 1) st))]
    [(while)
     (ast-while src (ft (ast-type e))
                (finalize-expr (ast-ref e 0) st)
                (finalize-expr (ast-ref e 1) st))]
    [(return)
     (ast-return src (ft (ast-type e))
                 (and (ast-ref e 0) (finalize-expr (ast-ref e 0) st)))]
    [(block)
     (ast-block src (ft (ast-type e))
                (for/list ([x (in-list (ast-ref e 0))]) (finalize-expr x st)))]
    [(let)
     (ast-let src (ft (ast-type e))
              (for/list ([b (in-list (ast-ref e 0))])
                (make-let-binding (binding-key b) (ft (binding-type b))
                              (finalize-expr (binding-init b) st)
                              (binding-src b)))
              (finalize-expr (ast-ref e 1) st))]
    [(call)
     (ast-call src (ft (ast-type e)) (ast-ref e 0)
               (for/list ([x (in-list (ast-ref e 1))]) (finalize-expr x st)))]
    [(call-ptr)
     (ast-call-ptr src (ft (ast-type e))
                   (finalize-expr (ast-ref e 0) st)
                   (for/list ([x (in-list (ast-ref e 1))])
                     (finalize-expr x st)))]
    [(lambda-ptr) (ast-lambda-ptr src (ft (ast-type e)) (ast-ref e 0))]

    [(prim)
     (define rands (ast-ref e 1))
     (define rands*
       (for/list ([r (in-list rands)])
         (cond
           [(prim-type? r) (make-prim-type (ft (prim-type-value r)))]
           [(prim-field? r) r]
           [(ast? r) (finalize-expr r st)]
           [else r])))
     (ast-prim src (ft (ast-type e)) (ast-ref e 0) rands*)]
    [(addr-of) (ast-addr-of src (ft (ast-type e)) (finalize-place (ast-ref e 0) st))]
    [(read) (ast-read src (ft (ast-type e)) (finalize-place (ast-ref e 0) st))]
    [(make)
     (ast-make src (ft (ast-type e)) (ft (ast-ref e 0))
               (for/list ([p (in-list (ast-ref e 1))])
                 (cons (car p) (finalize-expr (cdr p) st))))]
    [(zero) (ast-zero src (ft (ast-type e)) (ft (ast-ref e 0)))]
    [(array-of)
     (ast-array-of src (ft (ast-type e)) (ft (ast-ref e 0))
                   (for/list ([x (in-list (ast-ref e 1))]) (finalize-expr x st)))]
    [(vector-literal)
     (ast-vector-literal src (ft (ast-type e)) (ft (ast-ref e 0))
                         (for/list ([x (in-list (ast-ref e 1))]) (finalize-expr x st)))]
    [(asm)
     (ast-asm src (ft (ast-type e)) (ast-asm-bind e) (ast-asm-fixed e)
              (ast-asm-effects e) (ast-asm-instrs e))]
    [else
     (fail 'rt-check (format "cannot finalize expression tag: ~a" (ast-tag e))
           e src)]))

(define (finalize-place p st)
  (define (ft t) (resolve-type-final t st))
  (define src (place-src p))
  (case (place-tag p)
    [(var) (place-var src (ft (place-type p)) (place-ref p 0))]
    [(field) (place-field src (ft (place-type p)) (finalize-place (place-ref p 0) st)
                          (place-ref p 1))]
    [(index) (place-index src (ft (place-type p))
                          (finalize-place (place-ref p 0) st)
                          (finalize-expr (place-ref p 1) st))]
    [(deref) (place-deref src (ft (place-type p))
                          (finalize-expr (place-ref p 0) st)
                          (place-deref-explicit p))]
    [else p]))

(define (check-literal-ranges! e st)
  (define (lit-fits? n t)
    (define t* (resolve-type-final t st))
    (cond
      [(not (type-bnum? t*)) #t]
      [else
       (define w (cadr t*))
       (define signed? (caddr t*))
       (if signed?
           (and (<= (- (expt 2 (sub1 w))) n)
                (<= n (- (expt 2 (sub1 w)) 1)))
           (and (<= 0 n) (<= n (- (expt 2 w) 1))))]))
  (define (walk x)
    (cond
      [(not (ast? x)) (void)]
      [(eq? (ast-tag x) 'literal)
       (define d (ast-ref x 0))
       (when (and (exact-integer? d) (not (lit-fits? d (ast-type x))))
         (fail 'rt-check
               (format "literal ~a does not fit ~a"
                       d (type->string (resolve-type-final (ast-type x) st)))
               x (expr-src x)))]
      [else
       (for ([p (in-list (ast-child-places x))])
         (walk-place p))
       (for ([c (in-list (ast-child-exprs x))])
         (walk c))]))
  (define (walk-place p)
    (when (place? p)
      (when (place-base-place p)
        (walk-place (place-base-place p)))
      (for ([e (in-list (place-child-exprs p))])
        (walk e))))
  (walk e))

(define (check-type-equal? a b) (check-core-equal? (type->check-core a)
                                                   (type->check-core b)))
