#lang racket/base

;; Shared scheme lowering-state kit (compiler-side state for core IR emission).
;;
;; Owns the per-function `lstate`, vreg/slot/block bookkeeping, core instruction
;; emission helpers, control-global labels, and scheme lowering typed helpers.
;; It is part of scheme/state/compiler so state lowering (control/continuation/
;; snapshot/roots) can emit core IR without depending back on scheme/compiler.
;;
;; Language-specific literal/environment helpers stay in
;; `scheme/compiler/lower/state.rkt`, which re-exports everything here.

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
         finish-core-fun!
         control-prompt-chain-label control-winders-label
         control-marks-label control-next-tag-label
         control-compose-targets-label
         ensure-vreg! store-slot! load-slot!
         raw-arg! tag-fixnum! tag-bool! bool-eq!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "layout.rkt")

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

;; Finish a lowered scheme core function: ensure a return terminator and
;; package vregs/slots/blocks.  Shared by expression/closure lowering and
;; roots-lower's module-init orchestration.
(define (finish-core-fun! st label name params ret meta src)
  (unless (eq? ret terminated)
    (emit-term! st 'ret #f ret))
  (define blocks (reverse (lstate-blocks-rev st)))
  (make-core-fun label name params val-type
                 (reverse (lstate-vregs-rev st))
                 (reverse (lstate-slots-rev st))
                 'entry blocks src meta))

;; ---------------------------------------------------------------------------
;; typed operands and frame slots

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
  (emit! st 'binop #f 'sar (core-v raw-id) val-v (core-i scheme-tag-bits))
  (core-v raw-id))

(define (tag-fixnum! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "fix-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i scheme-tag-bits))
  (define res-id (new-vreg! st val-type 'value "fix-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i scheme-fixnum-tag))
  (core-v res-id))

(define (tag-bool! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "bool-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i scheme-tag-bits))
  (define res-id (new-vreg! st val-type 'value "bool-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i scheme-immediate-tag))
  (core-v res-id))

(define (bool-eq! st a b)
  (define c-id (new-vreg! st raw-type 'raw "eq-raw"))
  (emit! st 'cmp #f 'eq (core-v c-id) a b)
  (tag-bool! st (core-v c-id)))

