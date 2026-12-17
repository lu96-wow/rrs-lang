#lang racket/base

;; Lowering for non-control primitives: tagged fixnum arithmetic, comparisons,
;; equality, and box operations.  Control/continuation-object primitives are
;; dispatched to `control.rkt`.

(provide lower-prim!)

(require racket/list
         "../../../core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "control.rkt")

(define (lower-prim! ctx env st e arg-slots)
  (define name (s-prim-name e))
  (define src (s-prim-src e))
  (define (need n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (cond
    [(scheme-control-primitive? name)
     (lower-control-prim! st name arg-slots src)]
    [else
     (case name
       [(+ - *)
        (need 2)
        (define a (raw-arg! st (car arg-slots) 'a))
        (define b (raw-arg! st (cadr arg-slots) 'b))
        (define raw (new-vreg! st raw-type 'raw "arith-raw"))
        (emit! st 'binop #f (case name [(+) 'add] [(-) 'sub] [(*) 'mul])
               (core-v raw) a b)
        (tag-fixnum! st (core-v raw))]
       [(quotient remainder)
        (need 2)
        (define a (raw-arg! st (car arg-slots) 'a))
        (define b (raw-arg! st (cadr arg-slots) 'b))
        (define raw (new-vreg! st raw-type 'raw "div-raw"))
        (emit! st 'binop #f (if (eq? name 'quotient) 'div 'rem)
               (core-v raw) a b)
        (tag-fixnum! st (core-v raw))]
       [(= < > <= >=)
        (need 2)
        (define a (raw-arg! st (car arg-slots) 'a))
        (define b (raw-arg! st (cadr arg-slots) 'b))
        (define raw (new-vreg! st raw-type 'raw "cmp-raw"))
        (emit! st 'cmp #f (case name
                            [(=) 'eq] [(<) 'lt] [(>) 'gt]
                            [(<=) 'le] [(>=) 'ge])
               (core-v raw) a b)
        (tag-bool! st (core-v raw))]
       [(eq?)
        (need 2)
        (define a (load-slot! st (car arg-slots) val-type 'value "eq-a"))
        (define b (load-slot! st (cadr arg-slots) val-type 'value "eq-b"))
        (bool-eq! st a b)]
       [(zero?)
        (need 1)
        (define a (raw-arg! st (car arg-slots) 'a))
        (define raw (new-vreg! st raw-type 'raw "zero-raw"))
        (emit! st 'cmp #f 'eq (core-v raw) a (core-i 0))
        (tag-bool! st (core-v raw))]
       [(not)
        (need 1)
        (define a (load-slot! st (car arg-slots) val-type 'value "not-a"))
        (bool-eq! st a (core-i scheme-imm-false))]
       [(box)
        (need 1)
        (define ptr (emit-alloc-object! st box-size type-box 0))
        (emit! st 'store #f val-type ptr (core-i box-value-off)
               (core-s (car arg-slots)))
        ptr]
       [(unbox)
        (need 1)
        (define box-v (load-slot! st (car arg-slots) val-type 'value
                                  "unbox-box"))
        (define out (new-vreg! st val-type 'value "unbox-val"))
        (emit! st 'load #f val-type (core-v out) box-v
               (core-i box-value-off))
        (core-v out)]
       [(set-box!)
        (need 2)
        (define box-v (load-slot! st (car arg-slots) val-type 'value
                                  "setbox-box"))
        (emit! st 'store #f val-type box-v (core-i box-value-off)
               (core-s (cadr arg-slots)))
        (core-i scheme-imm-unspecified)]
       [else
        (scheme-fail 'scheme-lower
                     (format "unsupported primitive: ~a" name)
                     name src)])]))
