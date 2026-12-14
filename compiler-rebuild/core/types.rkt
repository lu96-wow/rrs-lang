#lang racket/base

;; rt types as printable s-exp data.
;;
;; This is the backend's minimal view.  It intentionally does not know module
;; declarations; struct layout is supplied by the frontend/layout layer when a
;; concrete size is needed.  Scalar and array sizes are enough for backend
;; tests and for spill-slot classification.

(provide type-error
         type-fault?
         type?
         type-bnum?
         type-ptr?
         type-lambda-ptr?
         type-struct?
         type-array?
         type-scalar?
         type-value?
         type-raw-scalar?
         type-register-allocatable?
         type-aggregate?
         type-void?
         type-never?
         type-size
         type-align
         type-width
         type=?
         make-bnum
         make-ptr
         make-lambda-ptr
         make-struct
         make-array
         bool-type
         void-type
         never-type
         addr-type
         val-type)

(struct type-fault exn:fail (type) #:transparent)

(define (type-error t message)
  (raise (type-fault message (current-continuation-marks) t)))

(define bool-type 'bool)
(define void-type 'void)
(define never-type 'never)
(define addr-type 'addr)
(define val-type 'val)

(define (make-bnum width signed?)
  (unless (memv width '(8 16 32 64))
    (raise-argument-error 'make-bnum "(or/c 8 16 32 64)" width))
  (list 'bnum width (and signed? #t)))

(define (make-ptr pointee) (list 'ptr pointee))
(define (make-lambda-ptr target) (list 'lambda-ptr target))
(define (make-struct label) (list 'struct label))
(define (make-array elem n) (list 'array elem n))

(define (type? t)
  (or (memq t '(bool void never addr val))
      (and (pair? t)
           (memq (car t) '(bnum ptr lambda-ptr struct array)))))

(define (type-bnum? t) (and (pair? t) (eq? (car t) 'bnum)))
(define (type-ptr? t) (and (pair? t) (eq? (car t) 'ptr)))
(define (type-lambda-ptr? t) (and (pair? t) (eq? (car t) 'lambda-ptr)))
(define (type-struct? t) (and (pair? t) (eq? (car t) 'struct)))
(define (type-array? t) (and (pair? t) (eq? (car t) 'array)))

;; Every type with a fixed scalar size/alignment.  `val` is included here
;; because frame layout still sizes value slots; it is NOT register-allocatable.
(define (type-scalar? t)
  (or (type-bnum? t)
      (type-ptr? t)
      (type-lambda-ptr? t)
      (memq t '(bool addr val))))

(define (type-value? t) (eq? t 'val))

;; Raw machine scalars (rt-abi §3.2/§3.4).  `(ptr τ)` is a raw typed pointer,
;; not a GC-managed scheme pointer.
(define (type-raw-scalar? t)
  (or (type-bnum? t)
      (type-ptr? t)
      (type-lambda-ptr? t)
      (memq t '(bool addr))))

;; Only raw scalars may live in a vreg.  `val`, aggregates, void and never are
;; frame-slot-only / non-values.
(define (type-register-allocatable? t)
  (type-raw-scalar? t))

(define (type-aggregate? t)
  (or (type-struct? t) (type-array? t)))

(define (type-void? t) (eq? t void-type))
(define (type-never? t) (eq? t never-type))

(define (type-width t)
  (cond
    [(type-bnum? t) (quotient (cadr t) 8)]
    [(eq? t 'bool) 1]
    [(memq t '(addr val)) 8]
    [(type-ptr? t) 8]
    [(type-lambda-ptr? t) 8]
    [else (type-error t (format "no scalar width for ~s" t))]))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (type-align t)
  (cond
    [(type-scalar? t) (min 8 (type-width t))]
    [(type-array? t) (type-align (cadr t))]
    [(type-struct? t)
     (type-error t "struct alignment needs a layout table")]
    [else (type-error t (format "no alignment for ~s" t))]))

(define (type-size t)
  (cond
    [(type-scalar? t) (type-width t)]
    [(type-array? t)
     (define elem (cadr t))
     (define n (caddr t))
     (define stride (align-up (type-size elem) (type-align elem)))
     (* stride n)]
    [(type-struct? t)
     (type-error t "struct size needs a layout table")]
    [else (type-error t (format "no size for ~s" t))]))

(define (type=? a b) (equal? a b))
