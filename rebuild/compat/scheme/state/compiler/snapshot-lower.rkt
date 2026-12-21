#lang racket/base

;; Scheme state machine leaf emitters.
;;
;; Snapshot allocation/copy and continuation/abort state restoration now live
;; in `scheme/state/runtime/snapshot.rt` and are reached through ordinary leaf
;; boundary calls emitted by `control-lower.rkt`.  This module owns only the
;; minimal registered leaf machine operations that cannot be expressed as rt
;; source helpers:
;;   - `state-get`: read a fixed scheme machine-state register;
;;   - `resume-point`: store machine rv into the resumed result slot;
;;   - `resume-jump`: deliver rv and jump to the resume code address returned
;;     by the snapshot runtime helper.
;;
;; The core ops are registered in the scheme backend profile schema.

(provide emit-state-get
         emit-resume-point
         emit-resume-jump)

(require "../../../rt/compiler/core/emit/memory.rkt"
         "../../../rt/compiler/core/ir.rkt"
         "../../../rt/compiler/core/asm.rkt"
         "../../../rt/compiler/core/frame.rkt"
         "../../../rt/compiler/core/registers.rkt"
         "../../../rt/compiler/core/types.rkt"
         "layout.rkt"
         "lowering-state.rkt"
         "meta.rkt")

;; Read a fixed scheme machine-state register into a destination register.
;; Used by state lowering for prompt boundary fields.
(define (emit-state-get kind dst layout)
  (define d (preg! dst 'state-get))
  (case kind
    [(seg) (list (asm-insn 'addi d abi-seg 0))]
    [(sfp-off) (list (asm-insn 'sub d abi-sfp abi-seg))]
    [(slim) (list (asm-insn 'addi d abi-slim 0))]
    [(top-end)
     (list (asm-insn 'sub d abi-sfp abi-seg)
           (asm-insn 'li 'x31 (frame-layout-size layout))
           (asm-insn 'add d d 'x31))]
    [else (errorf 'emit "bad state-get kind: ~a" kind)]))

(define (load-operand-to layout type x target temp)
  (define-values (pre r) (operand->reg layout type x temp))
  (append pre
          (if (eq? r target)
              '()
              (list (asm-insn 'addi target r 0)))))

(define (store-to-operand! fun layout dst reg)
  (cond
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (if (eq? d reg) '() (list (asm-insn 'addi d reg 0)))]
    [(core-operand-slot? dst)
     (define t (slot-type! fun (core-operand-slot-id dst)))
     (emit-store* layout t dst (core-i 0) (core-p reg))]
    [else (errorf 'emit "bad result operand: ~a" dst)]))

;; (resume-point dst-slot): store machine rv into the resume result slot.
(define (emit-resume-point fun layout instr)
  (define dst (car (core-instr-args instr)))
  (unless (core-operand-slot? dst)
    (errorf 'emit "resume-point dst must be a frame slot: ~a" dst))
  (store-to-operand! fun layout dst abi-rv))

;; (resume-jump resume-code): reload the delivered value published by the
;; snapshot runtime helper in the per-process context and jump to the dynamic
;; scheme resume code address.  The snapshot helper has already restored
;; control globals and published the target scheme sfp into the context; the
;; boundary return path reloaded the scheme roles.
(define (emit-resume-jump fun layout instr)
  (define args (core-instr-args instr))
  (define resume-op (car args))
  (define value-seq
    (list (asm-insn 'ld abi-rv abi-ctx
                    (world-context-offset 'wc-rt-rv))))
  (define jump-seq
    (let-values ([(pre r) (operand->reg layout raw-type resume-op 'x29)])
      (append pre
              (list (asm-insn 'jalr 'x0 r 0)))))
  (append value-seq jump-seq))
