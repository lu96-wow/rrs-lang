#lang racket/base

;; Type unification, joining, expectations, and final ivar resolution.

(provide compatible-composite
         unify!
         expect-bool!
         expect-int!
         expect-address!
         join-types
         resolve-type-final)

(require "../../compiler/common/api.rkt"
         "../types.rkt"
         "state.rkt"
         "error.rkt")

;; If a and b are compatible composite types, unify their element types and
;; return the merged type; otherwise #f.
(define (compatible-composite a b st who form src)
  (cond
    [(and (type-vector? a) (type-vector? b)
          (= (caddr a) (caddr b)))
     (unify! (cadr a) (cadr b) st who form src)
     a]
    [(and (type-array? a) (type-array? b)
          (= (caddr a) (caddr b)))
     (unify! (cadr a) (cadr b) st who form src)
     a]
    [(and (type-ptr? a) (type-ptr? b))
     (unify! (cadr a) (cadr b) st who form src)
     a]
    [else #f]))

(define (unify! a b st who form src)
  (define a* (deref a st))
  (define b* (deref b st))
  (cond
    ;; `never` is the bottom type: it never constrains the other side.
    [(type-never? a*) b*]
    [(type-never? b*) a*]
    [(and (ivar? a*) (ivar? b*))
     (if (= (ivar-id a*) (ivar-id b*))
         a*
         (begin (bind-ivar! (ivar-id a*) b* st) a*))]
    [(ivar? a*) (bind-ivar! (ivar-id a*) b* st) b*]
    [(ivar? b*) (bind-ivar! (ivar-id b*) a* st) a*]
    [(compatible-composite a* b* st who form src) => values]
    [(check-core-equal? (type->check-core a*) (type->check-core b*)) a*]
    [else
     (fail who
           (format "type mismatch: ~a vs ~a"
                   (type->string a*) (type->string b*))
           form src)]))

(define (expect-bool! t st form src)
  (define t* (deref t st))
  (cond
    [(type-bool? t*) #t]
    ;; An integer literal starts as an integer ivar; it must not be unified
    ;; with bool (rt has no implicit truthiness).
    [(ivar? t*)
     (fail 'rt-check "expected bool, got integer literal/type variable"
           form src)]
    [else (fail 'rt-check (format "expected bool, got ~a" (type->string t*)) form src)]))

(define (expect-int! t st who form src)
  (define t* (deref t st))
  (cond
    [(ivar? t*) t*] ; keep variable; defaulted to s64 at end
    [(type-bnum? t*) t*]
    [else (fail who (format "expected integer type, got ~a" (type->string t*)) form src)]))

(define (expect-address! t st form src)
  (define t* (deref t st))
  (cond
    [(or (type-addr? t*) (type-ptr? t*)
         (and (type-bnum? t*) (= 64 (cadr t*))))
     t*]
    [(ivar? t*) (fail 'rt-check "expected address type, got unresolved literal" form src)]
    [else (fail 'rt-check (format "expected address, got ~a" (type->string t*)) form src)]))

(define (join-types a b st form src)
  (define a* (deref a st))
  (define b* (deref b st))
  (cond
    [(type-never? a*) b*]
    [(type-never? b*) a*]
    [(ivar? a*) (unify! a* b* st 'rt-check form src)]
    [(ivar? b*) (unify! a* b* st 'rt-check form src)]
    [(check-core-equal? (type->check-core a*) (type->check-core b*)) a*]
    [(compatible-composite a* b* st 'rt-check form src) => values]
    [else
     (fail 'rt-check
           (format "if branches have incompatible types: ~a vs ~a"
                   (type->string a*) (type->string b*))
           form src)]))

(define (resolve-type-final t st)
  (define t* (deref t st))
  (cond
    [(ivar? t*) (make-bnum 64 #t)]
    [(type-ptr? t*) (make-ptr (resolve-type-final (cadr t*) st))]
    [(type-array? t*) (make-array (resolve-type-final (cadr t*) st) (caddr t*))]
    [(type-vector? t*) (make-vector (resolve-type-final (cadr t*) st) (caddr t*))]
    [(type-lambda-ptr? t*)
     (list 'lambda-ptr
           (for/list ([p (in-list (cadr t*))])
             (resolve-type-final p st))
           (resolve-type-final (caddr t*) st))]
    [else t*]))
