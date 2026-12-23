#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt")

(define (typed-of src)
  (define-values (p d) (compile-rt-source/diags src '<storage-test> #:entry '(app)))
  (unless p (error 'typed-of "frontend failed: ~a" (diagnostics->string d)))
  p)

(define (function-id-named typed name)
  (define m (vector-ref (rt-program-modules typed) 0))
  (for/first ([f (in-vector (rt-module-functions m))]
              #:when (eq? (rt-function-source-name f) name))
    (rt-function-id f)))

(define typed
  (typed-of
   "(module (app) rt
      (struct Pair ((b64 a) (b8 b)))
      (define (scalar-param (b64 x)) b64 x)
      (define (agg-ret (b64 x)) Pair (make Pair (a x) (b 1)))
      (define (use-pair (Pair p)) b64 (field-ref p a))
      (define (main) b64
        (let (((b64 y) 3)
              ((Pair p) (agg-ret y))
              (((ptr b64) pa) (addr-of y)))
          (begin
            (set! (deref pa) (scalar-param (field-ref p a)))
            (load b64 pa 0))))
      (entry main))"))

(define-values (sp sd) (compute-storage-plan typed))
(check-not-false sp)

(define main-plan
  (storage-plan-for sp (function-id-named typed 'main)))
(define scalar-plan
  (storage-plan-for sp (function-id-named typed 'scalar-param)))
(define agg-plan
  (storage-plan-for sp (function-id-named typed 'agg-ret)))
(define pair-param-plan
  (storage-plan-for sp (function-id-named typed 'use-pair)))

;; main: y is address-taken -> local slot; p aggregate -> aggregate slot;
;; pa pointer -> vreg; no params; no sret.
(check-false (storage-plan-function-sret? main-plan))
(check-equal? (length (storage-plan-function-address-taken main-plan)) 1)
(define main-slots (storage-plan-function-slots main-plan))
(define main-vregs (storage-plan-function-vregs main-plan))
(check-true (for/or ([s (in-vector main-slots)])
              (and (eq? (plan-slot-kind s) 'local)
                   (eq? (plan-slot-type s) 'b64))))
(check-true (for/or ([s (in-vector main-slots)])
              (and (eq? (plan-slot-kind s) 'aggregate)
                   (struct-type? (plan-slot-type s)))))
(check-true (for/or ([v (in-vector main-vregs)])
              (and (eq? (plan-vreg-kind v) 'local)
                   (ptr-type? (plan-vreg-type v)))))
;; dense IDs
(check-equal? (for/list ([v (in-vector main-vregs)]) (plan-vreg-id v))
              (range (vector-length main-vregs)))
(check-equal? (for/list ([s (in-vector main-slots)]) (plan-slot-id s))
              (range (vector-length main-slots)))

;; scalar param: param slot + entry-load vreg kind=param
(check-equal? (vector-length (storage-plan-function-params scalar-plan)) 1)
(check-true (for/or ([s (in-vector (storage-plan-function-slots scalar-plan))])
              (and (eq? (plan-slot-kind s) 'param)
                   (eq? (plan-slot-type s) 'b64))))
(check-true (for/or ([v (in-vector (storage-plan-function-vregs scalar-plan))])
              (and (eq? (plan-vreg-kind v) 'param)
                   (eq? (plan-vreg-type v) 'b64))))

;; aggregate return: hidden sret slot exists; param still param slot (no vreg
;; because params are aggregate here? scalar param x has param slot + vreg).
(check-true (storage-plan-function-sret? agg-plan))
(check-true (for/or ([s (in-vector (storage-plan-function-slots agg-plan))])
              (eq? (plan-slot-kind s) 'sret)))

;; aggregate param: param slot only, no vreg for it
(check-true (for/or ([s (in-vector (storage-plan-function-slots pair-param-plan))])
              (and (eq? (plan-slot-kind s) 'param)
                   (struct-type? (plan-slot-type s)))))
(check-false (for/or ([v (in-vector (storage-plan-function-vregs pair-param-plan))])
               (struct-type? (plan-vreg-type v))))

;; asm binding of address-taken/slot scalar must be diagnosed by storage
(define bad-typed
  (typed-of
   "(module (app) rt
      (define (main) b64
        (let (((b64 y) 3)
              (((ptr b64) pa) (addr-of y)))
          (begin
            (set! (deref pa) y)
            (asm (bind ((in y z)))
                 (effects)
                 (add z z 0))
            y)))
      (entry main))"))
(define-values (bad-sp bad-diags) (compute-storage-plan bad-typed))
(check-false bad-sp)
(check-true (pair? bad-diags))

(printf "tests/lang/rt-storage: ok\n")
