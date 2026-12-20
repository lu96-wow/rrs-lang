#lang racket/base

;; Scheme lowering state and shared emission helpers.
;;
;; The lowerer is split into small pass-local modules:
;;   state.rkt    : lstate, frame slots/vregs/blocks, allocation, env/box access
;;   boundary.rkt : compiler-managed scheme -> rt call lowering
;;   prim.rkt     : small core primitives + apply
;;   control.rkt  : prompt/mark/winder/continuation control primitives
;;   object.rkt   : pairs/vectors/strings/bytes/records + runtime call bridge
;;   number.rkt   : fixnum/bignum arithmetic and numeric predicates
;;   hash.rkt     : hash table constructors/operations
;;   symbol.rkt   : symbol interning and symbol primitives
;;   expr.rkt     : expression dispatch, calls, closures, let/beta reduction
;;   function.rkt : module/closure/case-clause function bodies
;;   constant.rkt : quoted/literal constant collection + materialization
;;   ../lower.rkt : module orchestration and entry wrapper
;;
;; All lowering state is explicit in `lstate`; no Racket-level mutable global
;; is shared between lowering runs.

(provide raw-type terminated
         lstate lstate? make-lstate
         lstate-fun-label lstate-boundaries lstate-constant-labels
         lstate-alloc-boundary-state
         lstate-next-vreg lstate-next-slot
         lstate-next-block lstate-next-point lstate-next-ret
         lstate-current-label lstate-current-instrs-rev
         lstate-vregs-rev lstate-slots-rev lstate-blocks-rev
         set-lstate-alloc-boundary-state!
         set-lstate-next-vreg! set-lstate-next-slot!
         set-lstate-next-block! set-lstate-next-point! set-lstate-next-ret!
         set-lstate-current-label! set-lstate-current-instrs-rev!
         set-lstate-vregs-rev! set-lstate-slots-rev!
         set-lstate-blocks-rev!
         new-vreg! new-slot! new-temp-slot!
         ensure-alloc-boundary-state-slot!
         fresh-block-label! fresh-point! fresh-ret!
         start-block! ensure-block! emit! emit-term!
         emit-safepoint!
         emit-alloc! emit-alloc-object! emit-store-field!
         emit-global-load!
         emit-control-global-get! emit-control-global-set!
         emit-state-vreg! emit-app-slots!
         control-prompt-chain-label control-winders-label
         control-marks-label control-next-tag-label
         control-compose-targets-label
         literal->tagged ensure-vreg! store-slot! load-slot!
         raw-arg! tag-fixnum! tag-bool! bool-eq!
         env-lookup env-extend value-loc box-loc loc-kind loc-slot
         bind-loc! emit-loc-read! emit-loc-write!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../closure.rkt"
         "../errors.rkt")

(define raw-type '(bnum 64 #t))

;; Sentinel returned by tail-position lowering after it emits a terminator.
(define terminated 'scheme-lower-terminated)

;; Internal control-state globals are ordinary module value globals so the
;; existing global-roots table scans/updates them without a separate root list.
(define control-prompt-chain-label '(%scheme-control prompt-chain))
(define control-winders-label '(%scheme-control winders))
(define control-marks-label '(%scheme-control marks))
(define control-next-tag-label '(%scheme-control next-prompt-tag))
(define control-compose-targets-label '(%scheme-control compose-targets))

(struct lstate
  (fun-label boundaries constant-labels alloc-boundary-state next-vreg next-slot
   next-block next-point next-ret
   vregs-rev slots-rev blocks-rev current-label current-instrs-rev)
  #:mutable #:transparent)

(define (make-lstate fun-label [boundaries '()]
                     [constant-labels (hash)])
  (lstate fun-label boundaries constant-labels #f 0 0 1 0 0
          '() '() '() 'entry '()))

;; ---------------------------------------------------------------------------
;; vregs / slots / blocks / instruction emission

(define (new-vreg! st type kind name)
  (define id (lstate-next-vreg st))
  (set-lstate-next-vreg! st (add1 id))
  (set-lstate-vregs-rev!
   st (cons (make-core-vreg id type kind name #f) (lstate-vregs-rev st)))
  id)

(define (new-slot! st kind name [type val-type])
  (define id (lstate-next-slot st))
  (set-lstate-next-slot! st (add1 id))
  (set-lstate-slots-rev!
   st (cons (make-core-slot id type kind name) (lstate-slots-rev st)))
  id)

(define (ensure-alloc-boundary-state-slot! st)
  ;; One raw boundary-state slot per function frame, reused by all allocation
  ;; slow paths in that function (they are sequential and never nested).
  (or (lstate-alloc-boundary-state st)
      (let ([slot (new-slot! st 'raw "alloc-boundary-state"
                             boundary-state-type)])
        (set-lstate-alloc-boundary-state! st slot)
        slot)))

(define (fresh-block-label! st)
  (define id (lstate-next-block st))
  (set-lstate-next-block! st (add1 id))
  (list 'block id))

(define (fresh-point! st)
  (define id (lstate-next-point st))
  (set-lstate-next-point! st (add1 id))
  (list 'sp id))

(define (fresh-ret! st)
  (define id (lstate-next-ret st))
  (set-lstate-next-ret! st (add1 id))
  (list 'ret id))

(define (start-block! st label)
  (set-lstate-current-label! st label)
  (set-lstate-current-instrs-rev! st '()))

(define (ensure-block! st)
  (unless (lstate-current-label st)
    (start-block! st (fresh-block-label! st)))
  (lstate-current-label st))

(define (emit! st op src . args)
  (ensure-block! st)
  (set-lstate-current-instrs-rev!
   st (cons (apply core-instr op src args) (lstate-current-instrs-rev st))))

(define (emit-term! st op src . args)
  (ensure-block! st)
  (define label (lstate-current-label st))
  (define instrs (reverse (lstate-current-instrs-rev st)))
  (define term (apply core-instr op src args))
  (set-lstate-blocks-rev!
   st (cons (make-core-block label instrs term #f) (lstate-blocks-rev st)))
  (set-lstate-current-label! st #f)
  (set-lstate-current-instrs-rev! st '()))

(define (new-temp-slot! st name)
  (new-slot! st 'value name))

;; ---------------------------------------------------------------------------
;; allocation and state helpers

(define (emit-safepoint! st)
  (emit! st 'safepoint #f (fresh-point! st)))

(define (emit-alloc! st size)
  ;; Returns a value-vreg containing the raw heap pointer (low tag 000).
  (define id (new-vreg! st val-type 'value "alloc"))
  (define state-slot (ensure-alloc-boundary-state-slot! st))
  (emit! st 'alloc #f (core-v id) (core-i size) (core-i 0) (core-i 0)
         (core-s state-slot))
  (core-v id))

;; Emit safepoint + bump allocation + object header store.  Returns the pointer
;; value-vreg.  Callers fill any payload fields at offsets >= 8.
(define (emit-alloc-object! st size type flags)
  (emit-safepoint! st)
  (define ptr (emit-alloc! st size))
  (emit! st 'store #f raw-type ptr (core-i 0)
         (core-i (object-header-word size type flags)))
  ptr)

(define (emit-store-field! st type ptr off value)
  (emit! st 'store #f type ptr (core-i off) value))

(define (emit-global-load! st label name)
  (define id (new-vreg! st val-type 'value name))
  (emit! st 'global-get #f (core-v id) (core-g label))
  (core-v id))

(define (emit-control-global-get! st label name)
  (emit-global-load! st label name))

(define (emit-control-global-set! st label value)
  (emit! st 'global-set #f (core-g label) value))

(define (emit-state-vreg! st kind name)
  (define id (new-vreg! st raw-type 'raw name))
  (emit! st 'state-get #f kind (core-v id))
  (core-v id))

;; Call a closure value held in a frame slot with zero or more slot args.
(define (emit-app-slots! st rator-slot arg-slots name)
  ;; Dynamic app may need the rest-list allocation slow path, which uses the
  ;; caller frame's raw alloc-boundary-state slot.
  (ensure-alloc-boundary-state-slot! st)
  (emit-safepoint! st)
  (define result-slot (new-temp-slot! st (string->symbol name)))
  (define ret-label (fresh-ret! st))
  (apply emit! st 'app #f
         (core-s result-slot) (core-s rator-slot)
         (append (map core-s arg-slots) (list ret-label)))
  result-slot)

;; ---------------------------------------------------------------------------
;; tagged constants, operands, and frame slots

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

(define (ensure-vreg! st operand type kind name)
  (cond
    [(core-operand-vreg? operand) operand]
    [(core-operand-slot? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'load #f type (core-v id) operand (core-i 0))
     (core-v id)]
    [(core-operand-imm? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'const #f (core-v id) operand)
     (core-v id)]
    [(core-operand-global? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'const #f (core-v id) operand)
     (core-v id)]
    [else (error 'scheme-lower "bad operand: ~a" operand)]))

(define (store-slot! st slot operand)
  (emit! st 'store #f val-type (core-s slot) (core-i 0) operand))

(define (load-slot! st slot type kind name)
  (define id (new-vreg! st type kind name))
  (emit! st 'load #f type (core-v id) (core-s slot) (core-i 0))
  (core-v id))

(define (raw-arg! st slot name)
  (define val-v (load-slot! st slot val-type 'value name))
  (define raw-id (new-vreg! st raw-type 'raw
                            (string->symbol (format "~a-raw" name))))
  (emit! st 'binop #f 'sar (core-v raw-id) val-v (core-i 3))
  (core-v raw-id))

(define (tag-fixnum! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "fix-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i 3))
  (define res-id (new-vreg! st val-type 'value "fix-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i 1))
  (core-v res-id))

(define (tag-bool! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "bool-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i 3))
  (define res-id (new-vreg! st val-type 'value "bool-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i 3))
  (core-v res-id))

(define (bool-eq! st a b)
  (define c-id (new-vreg! st raw-type 'raw "eq-raw"))
  (emit! st 'cmp #f 'eq (core-v c-id) a b)
  (tag-bool! st (core-v c-id)))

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
