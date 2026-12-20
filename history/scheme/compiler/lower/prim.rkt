#lang racket/base

;; Primitive dispatch for non-control primitives.
;;
;; Family modules own their synthetic/helper protocol:
;;   control.rkt : continuation/prompt/mark/winder objects
;;   symbol.rkt  : interned symbols
;;   object.rkt  : pairs/vectors/strings/bytes/records
;;   number.rkt  : exact integer tower, numeric predicates/comparisons, eqv/equal
;;   hash.rkt    : hash constructors and operations
;;
;; The small core value operations (`eq?`, `not`, boxes) and call-related
;; primitives (`apply` -> `app-list`) stay here.

(provide lower-prim!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "control.rkt"
         "symbol.rkt"
         "object.rkt"
         "number.rkt"
         "hash.rkt")

(define (lower-prim! ctx env st e arg-slots #:tail? [tail? #f])
  (define name (s-prim-name e))
  (define src (s-prim-src e))
  (cond
    [(scheme-control-primitive? name)
     (lower-control-prim! st name arg-slots src)]
    [(scheme-symbol-primitive? name)
     (lower-symbol-prim! st name arg-slots src)]
    [(scheme-object-primitive? name)
     (lower-object-prim! st name arg-slots src)]
    [(number-primitive? name)
     (lower-number-prim! st name arg-slots src)]
    [(hash-primitive? name)
     (lower-hash-prim! st name arg-slots src)]
    [else
     (lower-core-prim! st name arg-slots src #:tail? tail?)]))

(define (build-apply-arg-list! st fixed-slots list-slot src)
  ;; fixed-slots are leading args in call order; list-slot is the final list
  ;; argument.  Build (cons fixed... list) right-to-left with GC-safe allocs.
  (let loop ([rev-slots (reverse fixed-slots)] [current list-slot])
    (if (null? rev-slots)
        current
        (let* ([arg-slot (car rev-slots)]
               [op (lower-object-prim! st 'cons (list arg-slot current) src)]
               [new-slot (new-temp-slot! st 'apply-args)])
          (store-slot! st new-slot op)
          (loop (cdr rev-slots) new-slot)))))

(define (lower-apply-cont-arg! st list-slot)
  ;; Validate a continuation-apply argument list (proper list of length 0 or 1)
  ;; and return a frame slot holding the single argument (unspecified for '()).
  (define arg-slot (new-temp-slot! st 'apply-cont-arg))
  (define zero-label (fresh-block-label! st))
  (define pair-label (fresh-block-label! st))
  (define check-label (fresh-block-label! st))
  (define pair-check-label (fresh-block-label! st))
  (define cdr-ok-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define trap1 (fresh-block-label! st))
  (define trap2 (fresh-block-label! st))
  (define trap3 (fresh-block-label! st))
  (define v (load-slot! st list-slot val-type 'value "apply-cont-list"))
  (define is-null (new-vreg! st raw-type 'raw "apply-cont-null"))
  (emit! st 'cmp #f 'eq (core-v is-null) v (core-i scheme-imm-null))
  (emit-term! st 'brnz #f (core-v is-null) zero-label pair-label)

  (start-block! st pair-label)
  (define v2 (load-slot! st list-slot val-type 'value "apply-cont-list"))
  (define tag (new-vreg! st raw-type 'raw "apply-cont-tag"))
  (emit! st 'binop #f 'and (core-v tag) v2 (core-i scheme-tag-mask))
  (define tag-ok (new-vreg! st raw-type 'raw "apply-cont-tag-ok"))
  (emit! st 'cmp #f 'eq (core-v tag-ok) (core-v tag) (core-i 0))
  (emit-term! st 'brnz #f (core-v tag-ok) check-label trap1)
  (start-block! st trap1)
  (emit-term! st 'trap #f)

  (start-block! st check-label)
  (define v3 (load-slot! st list-slot val-type 'value "apply-cont-list"))
  (define hdr (new-vreg! st raw-type 'raw "apply-cont-hdr"))
  (emit! st 'load #f raw-type (core-v hdr) v3 (core-i 0))
  (define tyraw (new-vreg! st raw-type 'raw "apply-cont-tyraw"))
  (emit! st 'binop #f 'shr (core-v tyraw) (core-v hdr) (core-i object-type-shift))
  (define ty (new-vreg! st raw-type 'raw "apply-cont-ty"))
  (emit! st 'binop #f 'and (core-v ty) (core-v tyraw)
         (core-i object-type-mask))
  (define is-pair (new-vreg! st raw-type 'raw "apply-cont-pair"))
  (emit! st 'cmp #f 'eq (core-v is-pair) (core-v ty) (core-i type-pair))
  (emit-term! st 'brnz #f (core-v is-pair) pair-check-label trap2)
  (start-block! st trap2)
  (emit-term! st 'trap #f)

  (start-block! st pair-check-label)
  (define pair-v (load-slot! st list-slot val-type 'value "apply-cont-pair"))
  (define car-v (new-vreg! st val-type 'value "apply-cont-car"))
  (emit! st 'load #f val-type (core-v car-v) pair-v (core-i pair-car-off))
  (define cdr-v (new-vreg! st val-type 'value "apply-cont-cdr"))
  (emit! st 'load #f val-type (core-v cdr-v) pair-v (core-i pair-cdr-off))
  (define cdr-null (new-vreg! st raw-type 'raw "apply-cont-cdr-null"))
  (emit! st 'cmp #f 'eq (core-v cdr-null) (core-v cdr-v)
         (core-i scheme-imm-null))
  (emit-term! st 'brnz #f (core-v cdr-null) cdr-ok-label trap3)
  (start-block! st trap3)
  (emit-term! st 'trap #f)

  (start-block! st cdr-ok-label)
  (store-slot! st arg-slot (core-v car-v))
  (emit-term! st 'jump #f done-label)

  (start-block! st zero-label)
  (store-slot! st arg-slot (core-i scheme-imm-unspecified))
  (emit-term! st 'jump #f done-label)

  (start-block! st done-label)
  arg-slot)

(define (lower-core-prim! st name arg-slots src #:tail? [tail? #f])
  (define (need n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(apply)
     (when (< (length arg-slots) 2)
       (scheme-fail 'scheme-lower
                    "apply expects a procedure and at least one argument list"
                    name src))
     (define rator-slot (car arg-slots))
     (define list-args (cdr arg-slots))
     (define final-list-slot (last list-args))
     (define leading-slots (drop-right list-args 1))
     (define args-list-slot
       (build-apply-arg-list! st leading-slots final-list-slot src))
     (define result-slot (new-temp-slot! st 'apply-result))
     (define ret-label (fresh-ret! st))
     (define normal-label (fresh-block-label! st))
     (define check-label (fresh-block-label! st))
     (define cont-label (fresh-block-label! st))
     (define merge-label (fresh-block-label! st))
     (define cont-resume-block (fresh-block-label! st))
     ;; Dispatch continuation rators (type 9) to the same continuation-apply
     ;; path used by direct dynamic app; ordinary procedures use app-list.
     (define rv (load-slot! st rator-slot val-type 'value "apply-rator"))
     (define low-tag (new-vreg! st raw-type 'raw "apply-rator-tag"))
     (emit! st 'binop #f 'and (core-v low-tag) rv (core-i scheme-tag-mask))
     (define tag-ok (new-vreg! st raw-type 'raw "apply-rator-tag-ok"))
     (emit! st 'cmp #f 'eq (core-v tag-ok) (core-v low-tag) (core-i 0))
     (emit-term! st 'brnz #f (core-v tag-ok) check-label normal-label)

     (start-block! st check-label)
     (define rv2 (load-slot! st rator-slot val-type 'value "apply-rator"))
     (define hdr (new-vreg! st raw-type 'raw "apply-rator-hdr"))
     (emit! st 'load #f raw-type (core-v hdr) rv2 (core-i 0))
     (define tyraw (new-vreg! st raw-type 'raw "apply-rator-tyraw"))
     (emit! st 'binop #f 'shr (core-v tyraw) (core-v hdr) (core-i object-type-shift))
     (define ty (new-vreg! st raw-type 'raw "apply-rator-type"))
     (emit! st 'binop #f 'and (core-v ty) (core-v tyraw)
            (core-i object-type-mask))
     (define type-ok (new-vreg! st raw-type 'raw "apply-rator-type-ok"))
     (emit! st 'cmp #f 'eq (core-v type-ok) (core-v ty)
            (core-i type-continuation))
     (emit-term! st 'brnz #f (core-v type-ok) cont-label normal-label)

     (start-block! st normal-label)
     (cond
       [tail?
        (emit-term! st 'tailcall-app-list #f
                    (core-s rator-slot) (core-s args-list-slot)
                    (fresh-ret! st))
        (start-block! st cont-label)
        (define cont-arg-slot (lower-apply-cont-arg! st args-list-slot))
        (lower-continuation-dispatch! st rator-slot (list cont-arg-slot)
                                      result-slot cont-resume-block merge-label
                                      src)
        (emit-term! st 'ret #f (core-s result-slot))
        terminated]
       [else
        (emit! st 'app-list #f (core-s result-slot) (core-s rator-slot)
               (core-s args-list-slot) ret-label)
        (emit-term! st 'jump #f merge-label)

        (start-block! st cont-label)
        (define cont-arg-slot (lower-apply-cont-arg! st args-list-slot))
        (lower-continuation-dispatch! st rator-slot (list cont-arg-slot)
                                      result-slot cont-resume-block merge-label
                                      src)
        (core-s result-slot)])]
    [(eq?)
     (need 2)
     (define a (load-slot! st (car arg-slots) val-type 'value "eq-a"))
     (define b (load-slot! st (cadr arg-slots) val-type 'value "eq-b"))
     (bool-eq! st a b)]
    [(not)
     (need 1)
     (define a (load-slot! st (car arg-slots) val-type 'value "not-a"))
     (bool-eq! st a (core-i scheme-imm-false))]
    [(boolean?)
     (need 1)
     (define v (load-slot! st (car arg-slots) val-type 'value "bool-v"))
     (define f (new-vreg! st raw-type 'raw "bool-false"))
     (emit! st 'cmp #f 'eq (core-v f) v (core-i scheme-imm-false))
     (define t (new-vreg! st raw-type 'raw "bool-true"))
     (emit! st 'cmp #f 'eq (core-v t) v (core-i scheme-imm-true))
     (define any (new-vreg! st raw-type 'raw "bool-any"))
     (emit! st 'binop #f 'or (core-v any) (core-v f) (core-v t))
     (tag-bool! st (core-v any))]
    [(char?)
     (need 1)
     (define v (load-slot! st (car arg-slots) val-type 'value "char-v"))
     (define low (new-vreg! st raw-type 'raw "char-low"))
     (emit! st 'binop #f 'and (core-v low) v (core-i scheme-tag-mask))
     (define is-char (new-vreg! st raw-type 'raw "char-is"))
     (emit! st 'cmp #f 'eq (core-v is-char) (core-v low) (core-i 2))
     (tag-bool! st (core-v is-char))]
    [(procedure?)
     (need 1)
     (define v (load-slot! st (car arg-slots) val-type 'value "proc-v"))
     (define result-slot (new-temp-slot! st 'procedure?-result))
     (define check-label (fresh-block-label! st))
     (define false-label (fresh-block-label! st))
     (define true-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (define low (new-vreg! st raw-type 'raw "proc-low"))
     (emit! st 'binop #f 'and (core-v low) v (core-i scheme-tag-mask))
     (define tag-ok (new-vreg! st raw-type 'raw "proc-tag-ok"))
     (emit! st 'cmp #f 'eq (core-v tag-ok) (core-v low) (core-i 0))
     (emit-term! st 'brnz #f (core-v tag-ok) check-label false-label)
     (start-block! st check-label)
     (define hdr (new-vreg! st raw-type 'raw "proc-hdr"))
     (emit! st 'load #f raw-type (core-v hdr) v (core-i 0))
     (define ty-raw (new-vreg! st raw-type 'raw "proc-ty-raw"))
     (emit! st 'binop #f 'shr (core-v ty-raw) (core-v hdr) (core-i object-type-shift))
     (define ty (new-vreg! st raw-type 'raw "proc-ty"))
     (emit! st 'binop #f 'and (core-v ty) (core-v ty-raw)
            (core-i object-type-mask))
     (define is-closure (new-vreg! st raw-type 'raw "proc-closure"))
     (emit! st 'cmp #f 'eq (core-v is-closure) (core-v ty)
            (core-i type-closure))
     (define is-case (new-vreg! st raw-type 'raw "proc-case"))
     (emit! st 'cmp #f 'eq (core-v is-case) (core-v ty)
            (core-i type-case-closure))
     (define is-cont (new-vreg! st raw-type 'raw "proc-cont"))
     (emit! st 'cmp #f 'eq (core-v is-cont) (core-v ty)
            (core-i type-continuation))
     (define any-fn (new-vreg! st raw-type 'raw "proc-fn"))
     (emit! st 'binop #f 'or (core-v any-fn)
            (core-v is-closure) (core-v is-case))
     (define any (new-vreg! st raw-type 'raw "proc-any"))
     (emit! st 'binop #f 'or (core-v any) (core-v any-fn)
            (core-v is-cont))
     (emit-term! st 'brnz #f (core-v any) true-label false-label)
     (start-block! st true-label)
     (store-slot! st result-slot (core-i scheme-imm-true))
     (emit-term! st 'jump #f done-label)
     (start-block! st false-label)
     (store-slot! st result-slot (core-i scheme-imm-false))
     (emit-term! st 'jump #f done-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [(void)
     (core-i scheme-imm-unspecified)]
    [(void?)
     (need 1)
     (define v (load-slot! st (car arg-slots) val-type 'value "void-v"))
     (bool-eq! st v (core-i scheme-imm-unspecified))]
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
                  name src)]))
