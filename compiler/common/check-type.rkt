#lang racket/base

;; Check-time core types.
;;
;; Front-end types carry identity and language information (`addr`, struct
;; labels, fields, lambda signatures, ...).  The type checker must not compare
;; those directly: it first projects a front-end type to a check core, then
;; compares/operates on that core.  In particular `addr` and `b64` are distinct
;; front-end types but share the same check core.

(provide (struct-out check-type)
         type->check-core
         check-core-equal?
         check-bnum?
         check-bnum-width
         check-bnum-signed?
         check-address?
         check-bool?
         check-value?
         check-void?
         check-never?
         check-struct?
         check-array?
         check-array-elem
         check-array-len
         check-lambda-ptr?
         check-lambda-params
         check-lambda-result
         check-load-store?)

(require racket/list
         racket/match
         "key.rkt"
         "module-symbol.rkt"
         "type.rkt")

;; kind:
;;   'bnum | 'bool | 'value | 'void | 'never
;;   'struct (payload = nominal label-chain labels)
;;   'array  (payload = (cons elem-core len))
;;   'lambda-ptr (payload = (list params ret))
(struct check-type (kind width signed? payload) #:transparent)

(define (make-bnum width signed?) (check-type 'bnum width signed? #f))
(define (make-simple kind) (check-type kind #f #f #f))

(define (type->check-core t0)
  (define t (ivar-resolved t0))
  (when (ivar? t)
    (error 'type->check-core "unresolved integer type variable"))
  (cond
    [(int-type? t) (make-bnum (bnum-width t) (bnum-signed? t))]
    [(type-addr? t) (make-bnum 64 #f)]
    [(type-bool? t) (make-simple 'bool)]
    [(type-value? t) (make-simple 'value)]
    [(type-void? t) (make-simple 'void)]
    [(type-never? t) (make-simple 'never)]
    [(type-struct? t)
     (check-type 'struct #f #f (label-chain-labels (type-labels t)))]
    [(type-array? t)
     (check-type 'array #f #f
                 (cons (type->check-core (array-elem t)) (array-len t)))]
    [(type-lambda-ptr? t)
     (check-type 'lambda-ptr #f #f
                 (list (map type->check-core (lambda-ptr-params t))
                       (type->check-core (lambda-ptr-result t))))]
    [else
     (error 'type->check-core "unsupported front-end type: ~a" (type->string t))]))

(define (check-core-equal? a b)
  (cond
    [(eq? a b) #t]
    [(or (not (check-type? a)) (not (check-type? b))) #f]
    [(not (eq? (check-type-kind a) (check-type-kind b))) #f]
    [else
     (case (check-type-kind a)
       [(bnum)
        (and (= (check-type-width a) (check-type-width b))
             (eq? (check-type-signed? a) (check-type-signed? b)))]
       [(bool value void never) #t]
       [(struct) (equal? (check-type-payload a) (check-type-payload b))]
       [(array)
        (and (= (check-array-len a) (check-array-len b))
             (check-core-equal? (check-array-elem a) (check-array-elem b)))]
       [(lambda-ptr)
        (define pa (check-lambda-params a))
        (define pb (check-lambda-params b))
        (and (= (length pa) (length pb))
             (andmap check-core-equal? pa pb)
             (check-core-equal? (check-lambda-result a) (check-lambda-result b)))]
       [else #f])]))

(define (check-bnum? c)
  (and (check-type? c) (eq? (check-type-kind c) 'bnum)))

(define (check-bnum-width c)
  (and (check-bnum? c) (check-type-width c)))

(define (check-bnum-signed? c)
  (and (check-bnum? c) (check-type-signed? c)))

;; b64's check core.  `addr` has the same core by design.
(define (check-address? c)
  (and (check-bnum? c)
       (= 64 (check-bnum-width c))
       (not (check-bnum-signed? c))))

(define (check-bool? c) (and (check-type? c) (eq? (check-type-kind c) 'bool)))
(define (check-value? c) (and (check-type? c) (eq? (check-type-kind c) 'value)))
(define (check-void? c) (and (check-type? c) (eq? (check-type-kind c) 'void)))
(define (check-never? c) (and (check-type? c) (eq? (check-type-kind c) 'never)))
(define (check-struct? c) (and (check-type? c) (eq? (check-type-kind c) 'struct)))
(define (check-array? c) (and (check-type? c) (eq? (check-type-kind c) 'array)))
(define (check-lambda-ptr? c) (and (check-type? c) (eq? (check-type-kind c) 'lambda-ptr)))

(define (check-array-elem c)
  (and (check-array? c) (car (check-type-payload c))))
(define (check-array-len c)
  (and (check-array? c) (cdr (check-type-payload c))))
(define (check-lambda-params c)
  (and (check-lambda-ptr? c) (car (check-type-payload c))))
(define (check-lambda-result c)
  (and (check-lambda-ptr? c) (cadr (check-type-payload c))))

;; Values that can be loaded/stored by value.  Aggregates and `val` are not.
(define (check-load-store? c)
  (or (check-bnum? c)
      (check-bool? c)
      (check-lambda-ptr? c)))
