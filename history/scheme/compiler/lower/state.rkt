#lang racket/base

;; Scheme lowering state and shared emission helpers (frontend facade).
;;
;; Shared lowering-state/emission mechanics live in
;; `scheme/state/compiler/lowering-state.rkt` and are re-exported here so the
;; scheme compiler keeps its existing import path.  This module adds only the
;; language-level literal/environment/box location helpers.

(provide (all-from-out "../../state/compiler/lowering-state.rkt")
         literal->tagged
         env-lookup env-extend value-loc box-loc loc-kind loc-slot
         bind-loc! emit-loc-read! emit-loc-write!)

(require "../../../rt/compiler/core/api.rkt"
         "../../state/compiler/lowering-state.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../closure.rkt"
         "../errors.rkt")

(define (literal->tagged d src)
  (cond
    [(boolean? d) (if d scheme-imm-true scheme-imm-false)]
    [(exact-integer? d) (scheme-tag-fixnum d)]
    [(null? d) scheme-imm-null]
    [(and (pair? d) (eq? (car d) 'char))
     (scheme-tag-char (char->integer (cadr d)))]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported literal datum: ~a" d)
                  d src)]))

;; ---------------------------------------------------------------------------
;; environments and boxed locations
;;
;; A location is (list kind slot) where kind is 'value or 'box.
;; For a box location the frame slot holds a box object pointer; reading or
;; writing the variable dereferences the box value field.

(define (env-lookup env key)
  (define p (assoc key env))
  (and p (cdr p)))

(define (env-extend env entries)
  (append entries env))

(define (value-loc slot) (list 'value slot))
(define (box-loc slot) (list 'box slot))
(define (loc-kind loc) (car loc))
(define (loc-slot loc) (cadr loc))

(define (emit-box-slot! st slot)
  ;; Wrap the value currently in `slot` in a box and replace the slot with the
  ;; box pointer.  The safepoint comes before the allocation point.
  (define ptr (emit-alloc-object! st box-size type-box 0))
  (emit! st 'store #f val-type ptr (core-i box-value-off) (core-s slot))
  (store-slot! st slot ptr))

(define (emit-loc-read! st loc name)
  (cond
    [(eq? (loc-kind loc) 'value) (core-s (loc-slot loc))]
    [(eq? (loc-kind loc) 'box)
     (define box-v (load-slot! st (loc-slot loc) val-type 'value
                               (string->symbol (format "~a-box" name))))
     (define out (new-vreg! st val-type 'value
                            (string->symbol (format "~a-val" name))))
     (emit! st 'load #f val-type (core-v out) box-v
            (core-i box-value-off))
     (core-v out)]
    [else (error 'scheme-lower "bad loc kind ~a" (loc-kind loc))]))

(define (emit-loc-write! st loc rhs)
  (cond
    [(eq? (loc-kind loc) 'value)
     (store-slot! st (loc-slot loc) rhs)]
    [(eq? (loc-kind loc) 'box)
     (define box-v (load-slot! st (loc-slot loc) val-type 'value "set-boxptr"))
     (emit! st 'store #f val-type box-v (core-i box-value-off) rhs)]
    [else (error 'scheme-lower "bad loc kind ~a" (loc-kind loc))]))

(define (bind-loc! ctx st key slot)
  ;; A boxed local's frame slot holds the box pointer; wrap its initial value
  ;; in a fresh box before the slot becomes visible to the body.
  (if (closure-boxed? ctx key)
      (begin
        (emit-box-slot! st slot)
        (box-loc slot))
      (value-loc slot)))
