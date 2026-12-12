#lang racket/base
(require rackunit
         racket/list
         "../frontend/api.rkt"
         "../driver/api.rkt"
         "../lang/rt/api.rkt"
         "../types/api.rkt"
         "../common/api.rkt")

;; Step 3 of 0034: typed pointers, named constructors, make-zero/array-of, typed
;; place forms, deref.  This test stops at analyze-program (parse + typecheck
;; + flow checks); aggregate lowering/ABI is a later step.

(define (analyze-src src)
  (analyze-program (expand-rt-program (read-syntax-string src))))

(define (ok? src)
  (program-analysis? (analyze-src src)))

(define (bad? src)
  (check-exn exn:fail? (lambda () (analyze-src src))))

;; typed pointer is a front-end type with a distinct target; it round-trips
;; through the pure-datum representation.
(define point (make-struct-type 'Point (list (list 'x (int-type-by-name 's64) 0)
                                             (list 'y (int-type-by-name 's64) 8))))
(define pptr (ptr-to-type point))
(check-true (type-typed-ptr? pptr))
(check-equal? (typed-ptr-target pptr) point)
(check-equal? (type->string pptr) "(ptr (struct Point))")
(check-true (type-equal? (datum->type (type->datum pptr)) pptr))
(check-false (type-equal? pptr (ptr-to-type addr-type)))
(check-true (check-core-equal? (type->check-core pptr)
                               (type->check-core (ptr-to-type point))))

;; named construction, field access without a type argument, whole assignment,
;; typed pointer deref, array values, nested aggregate fields.
(check-true
 (ok?
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (struct Line ((a Point) (b Point)))
     (define-fun f () s64
       (define-var (Point p) (make Point (x 1) (y 2)))
       (define-var (Point q) (make-zero Point))
       (set! q p)
       (set! (field-ref q x) 3)
       (define-var ((ptr Point) pp) (get-addr q))
       (set! (field-ref (deref pp) y) 4)
       (set! (deref pp) (make Point (x 5) (y 6)))
       (define-var ((array s64 3) arr) (array-of s64 1 2 3))
       (set! (index-ref arr 0) 5)
       (define-var (Line l) (make Line (a p) (b q)))
       (set! (field-ref l a) (make Point (x 7) (y 8)))
       (set! (field-ref (field-ref l a) x) 9)
       (return (+ (+ (field-ref (deref pp) x)
                     (field-ref (field-ref l a) x))
                  (index-ref arr 0))))
     (provide f))"))

;; struct values work as parameters and return values at the type/flow level.
(check-true
 (ok?
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-fun id ((Point p)) Point (return p))
     (define-fun use () s64
       (define-var (Point p) (make Point (x 1) (y 2)))
       (return (field-ref (id p) x)))
     (provide use))"))

;; address-of a field/index is a typed pointer place.
(check-true
 (ok?
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-fun f () s64
       (define-var (Point p) (make Point (x 1) (y 2)))
       (define-var ((array s64 2) a) (array-of s64 10 20))
       (define-var ((ptr s64) px) (get-addr (field-ref p x)))
       (define-var ((ptr s64) pa) (get-addr (index-ref a 1)))
       (return (+ (deref px) (deref pa))))
     (provide f))"))

;; pointer bitcast is an explicit 8-byte reinterpretation.
(check-true
 (ok?
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-fun f () s64
       (define-var ((ptr Point) p) (bitcast (ptr Point) (ptr-null)))
       (define-var (b64 raw) (bitcast b64 p))
       (return (if (ptr-null? p) 1 0)))
     (provide f))"))

;; layout-struct is still a value aggregate; explicit layout does not force
;; address-only access.
(check-true
 (ok?
  "(module m rt
     (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
     (define-fun f () b8
       (define-var (Uart u) (make Uart (thr 65)))
       (set! (field-ref u thr) 66)
       (return (field-ref u thr)))
     (provide f))"))

;; struct definite assignment is field-level: initializing both fields makes
;; the value readable without a whole-struct initializer.
(check-true
 (ok?
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-fun f () s64
       (define-var (Point p))
       (set! (field-ref p x) 1)
       (set! (field-ref p y) 2)
       (return (+ (field-ref p x) (field-ref p y))))
     (provide f))"))

;; Reading an uninitialized field, or the whole struct before every field is
;; initialized, is rejected.
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f () s64
      (define-var (Point p))
      (set! (field-ref p x) 1)
      (return (field-ref p y)))
    (provide f))")
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun id ((Point p)) Point (return p))
    (define-fun f () Point
      (define-var (Point p))
      (set! (field-ref p x) 1)
      (return p))
    (provide f))")

;; Aggregate assignment is only between the exact same aggregate type.
(bad?
 "(module m rt
    (struct A ((x s64)))
    (struct B ((x s64)))
    (define-fun f () s64
      (define-var (A a) (make A (x 1)))
      (define-var (B b) (make B (x 2)))
      (set! a b)
      (return 0))
    (provide f))")
(bad?
 "(module m rt
    (define-fun f () s64
      (define-var ((array s64 2) a) (make-zero (array s64 2)))
      (define-var ((array s64 3) b) (make-zero (array s64 3)))
      (set! a b)
      (return 0))
    (provide f))")
(bad?
 "(module m rt
    (struct A ((x s64)))
    (struct B ((x s64)))
    (define-fun f (((ptr A) p)) s64
      (define-var (B b) (make B (x 2)))
      (set! (deref p) b)
      (return 0))
    (provide f))")

;; make requires every field exactly once.
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f () s64
      (define-var (Point p) (make Point (x 1)))
      (return 0))
    (provide f))")
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f () s64
      (define-var (Point p) (make Point (x 1) (x 2) (y 3)))
      (return 0))
    (provide f))")
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f () s64
      (define-var (Point p) (make Point (x #t) (y 3)))
      (return 0))
    (provide f))")

;; typed pointer target is checked; a plain typed pointer base needs deref.
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f (((ptr Point) p)) s64
      (return (field-ref p x)))
    (provide f))")
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (struct Other ((x s64) (y s64)))
    (define-fun f (((ptr Point) p)) s64
      (define-var ((ptr Other) q) p)
      (return 0))
    (provide f))")

;; make-zero is only for aggregates; deref of a raw address needs an explicit type.
(bad?
 "(module m rt
    (define-fun f () s64
      (define-var (s64 x) (make-zero s64))
      (return x))
    (provide f))")
(bad?
 "(module m rt
    (struct Point ((x s64) (y s64)))
    (define-fun f ((addr p)) s64
      (return (field-ref (deref p) x)))
    (provide f))")

(printf "rt-aggregate-syntax-test: ok\n")
