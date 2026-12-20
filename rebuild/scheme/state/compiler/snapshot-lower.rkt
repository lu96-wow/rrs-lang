#lang racket/base

;; Scheme state machine leaf emitters: machine-state register reads and
;; bounded snapshot capture/resume/abort operations.
;;
;; These are the only remaining inline machine sequences for scheme control
;; state; lowering/policy lives in `control-lower.rkt` and future runtime
;; migration replaces them with `scheme/state/runtime` helpers.  The core ops
;; (`state-get`, `snapshot-capture`, `resume-point`, `resume-continuation`,
;; `abort-to-prompt`) are registered in the scheme backend profile schema.
;;
;; This module depends only on rt/compiler + state layout constants.

(provide emit-state-get
         emit-snapshot-capture
         emit-resume-point
         emit-resume-continuation
         emit-abort-to-prompt)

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
;; Used by control-object lowering for prompt boundary fields.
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

;; ---------------------------------------------------------------------------
;; continuation machine operations

(define (load-operand-to layout x target temp)
  (define-values (pre r) (operand->reg layout 'val x temp))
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

;; (snapshot-capture dst off top-end resume-code)
;; Allocate a snapshot stack-block from runtime-state: prefer the GC-built
;; free list (state-snapshot-free-list), otherwise bump snapshot-arena ap up
;; to lim (state-seg-arena-ap/lim).  Fill its 64B header and copy the active
;; stack slice [seg+off, seg+top-end) into the snapshot at the same offsets.
;; Reused blocks keep their original capacity in limit so GC sweep can still
;; walk the arena by block size.
(define (emit-snapshot-capture fun layout instr tid)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define off (cadr args))
  (define top-end (caddr args))
  (define resume (cadddr args))
  (define search-label (list 'snap-search-free (core-fun-label fun) tid))
  (define next-free-label (list 'snap-next-free (core-fun-label fun) tid))
  (define use-bump-label (list 'snap-use-bump (core-fun-label fun) tid))
  (define init-label (list 'snap-init (core-fun-label fun) tid))
  (define loop-label (list 'snap-copy-loop (core-fun-label fun) tid))
  (define done-label (list 'snap-copy-done (core-fun-label fun) tid))
  (define free-list-off
    (runtime-state-offset 'state-snapshot-free-list))
  (define arena-ap-off (runtime-state-offset 'state-seg-arena-ap))
  (define arena-lim-off (runtime-state-offset 'state-seg-arena-lim))
  (append
   ;; x1 = off, x2 = top-end, x3 = resume code address
   (load-operand-to layout off 'x1 'x30)
   (load-operand-to layout top-end 'x2 'x30)
   (load-operand-to layout resume 'x3 'x30)
   ;; x5 = ((world-context + scheme-runtime-state) -> state)
   (list (asm-insn 'li 'x30 (world-context-offset 'wc-scheme-runtime-state))
         (asm-insn 'add 'x5 abi-ctx 'x30)
         (asm-insn 'ld 'x5 'x5 0)
         ;; x29 = align16(top-end) = required block size
         (asm-insn 'addi 'x29 'x2 15)
         (asm-insn 'andi 'x29 'x29 -16)
         ;; Try the free list first (head at runtime-state free-list slot).
         (asm-insn 'ld 'x6 'x5 free-list-off)
         (asm-label search-label)
         (asm-insn 'beq 'x6 'x0 (asm-sym use-bump-label))
         (asm-insn 'ld 'x7 'x6 snapshot-limit-off) ; capacity / limit
         (asm-insn 'bltu 'x7 'x29 (asm-sym next-free-label))
         ;; Found: pop x6, keep capacity in x7.
         (asm-insn 'addi 'x4 'x6 0)
         (asm-insn 'ld 'x6 'x4 snapshot-free-next) ; free-list next
         (asm-insn 'sd 'x6 'x5 free-list-off)
         ;; Split a large free block when the remainder can hold a header.
         (asm-insn 'sub 'x30 'x7 'x29)      ; residual capacity
         (asm-insn 'li 'x31 snapshot-header-size)
         (asm-insn 'bltu 'x30 'x31 (asm-sym init-label))
         (asm-insn 'add 'x31 'x4 'x29)      ; residual block base
         (asm-insn 'sd 'x0 'x31 snapshot-link-off)
         (asm-insn 'sd 'x0 'x31 snapshot-owner-off)
         (asm-insn 'sd 'x30 'x31 snapshot-limit-off) ; residual limit
         (asm-insn 'sd 'x0 'x31 snapshot-used-off)
         (asm-insn 'li 'x30 snapshot-default-flags)
         (asm-insn 'sd 'x30 'x31 snapshot-flags-off)
         (asm-insn 'addi 'x7 'x31 0)        ; x7 = residual block base
         (asm-insn 'sd 'x6 'x7 snapshot-free-next) ; residual free-next
         (asm-insn 'sd 'x0 'x7 snapshot-reserved0-off)
         (asm-insn 'sd 'x0 'x7 snapshot-reserved1-off)
         (asm-insn 'sd 'x7 'x5 free-list-off) ; free head = residual block
         (asm-insn 'addi 'x7 'x29 0)        ; consumed block limit = needed size
         (asm-insn 'j (asm-sym init-label))
         (asm-label next-free-label)
         (asm-insn 'ld 'x6 'x6 snapshot-free-next)
         (asm-insn 'j (asm-sym search-label))
         ;; Free list empty: bump allocate from snapshot arena ap/lim.
         (asm-label use-bump-label)
         (asm-insn 'ld 'x6 'x5 arena-ap-off)  ; snapshot arena ap
         (asm-insn 'ld 'x7 'x5 arena-lim-off) ; snapshot arena lim
         (asm-insn 'add 'x30 'x6 'x29)
         (asm-insn 'bltu 'x7 'x30 (asm-sym scheme-snapshot-fault-label))
         (asm-insn 'sd 'x30 'x5 arena-ap-off)
         (asm-insn 'addi 'x4 'x6 0)         ; x4 = block base
         (asm-insn 'addi 'x7 'x29 0)        ; capacity = aligned size
         ;; Initialize the snapshot header.
         (asm-label init-label)
         (asm-insn 'sd 'x0 'x4 snapshot-link-off)
         (asm-insn 'sd 'x0 'x4 snapshot-owner-off) ; owner set by lowering
         (asm-insn 'sd 'x7 'x4 snapshot-limit-off) ; limit/capacity
         (asm-insn 'sd 'x2 'x4 snapshot-used-off)  ; used = top-end offset
         (asm-insn 'li 'x31 snapshot-default-flags)
         (asm-insn 'sd 'x31 'x4 snapshot-flags-off)
         (asm-insn 'sd 'x0 'x4 snapshot-free-next)
         (asm-insn 'sd 'x0 'x4 snapshot-reserved0-off)
         (asm-insn 'sd 'x0 'x4 snapshot-reserved1-off)
         ;; copy loop: x29 = src, x30 = dst, x31 = end
         (asm-insn 'add 'x29 abi-seg 'x1)
         (asm-insn 'add 'x30 'x4 'x1)
         (asm-insn 'add 'x31 'x4 'x2)
         (asm-label loop-label)
         (asm-insn 'beq 'x30 'x31 (asm-sym done-label))
         (asm-insn 'ld 'x7 'x29 0)
         (asm-insn 'sd 'x7 'x30 0)
         (asm-insn 'addi 'x29 'x29 8)
         (asm-insn 'addi 'x30 'x30 8)
         (asm-insn 'j (asm-sym loop-label))
         (asm-label done-label))
   (store-to-operand! fun layout dst 'x4)))

;; (resume-point dst-slot): store machine rv into the resume result slot.
(define (emit-resume-point fun layout instr)
  (define dst (car (core-instr-args instr)))
  (unless (core-operand-slot? dst)
    (errorf 'emit "resume-point dst must be a frame slot: ~a" dst))
  (store-to-operand! fun layout dst abi-rv))

;; (resume-continuation k value): restore bounded snapshot slice, control
;; globals from k fields, sfp=seg+top-off, rv=value, jump resume-addr.
(define (emit-resume-continuation fun layout instr tid)
  (define args (core-instr-args instr))
  (define k-op (car args))
  (define value-op (cadr args))
  (define loop-label (list 'resume-copy-loop (core-fun-label fun) tid))
  (define done-label (list 'resume-copy-done (core-fun-label fun) tid))
  (append
   ;; x1 = k pointer; x10 = delivered value
   (load-operand-to layout k-op 'x1 'x30)
   (load-operand-to layout value-op abi-rv 'x30)
   ;; Continuation value/raw fields from the single layout source.
   (list (asm-insn 'ld 'x2 'x1 continuation-stack-off) ; snapshot base
         (asm-insn 'ld 'x3 'x1 continuation-off-off)   ; off
         (asm-insn 'ld 'x4 'x1 continuation-top-off)   ; top-off
         (asm-insn 'ld 'x5 'x1 continuation-resume-off) ; resume-addr
         (asm-insn 'ld 'x6 'x2 snapshot-used-off) ; used = top-end offset
         ;; copy [snapshot+off, snapshot+used) -> [seg+off, seg+used)
         (asm-insn 'add 'x29 'x2 'x3)
         (asm-insn 'add 'x30 abi-seg 'x3)
         (asm-insn 'add 'x31 abi-seg 'x6)
         (asm-label loop-label)
         (asm-insn 'beq 'x30 'x31 (asm-sym done-label))
         (asm-insn 'ld 'x7 'x29 0)
         (asm-insn 'sd 'x7 'x30 0)
         (asm-insn 'addi 'x29 'x29 8)
         (asm-insn 'addi 'x30 'x30 8)
         (asm-insn 'j (asm-sym loop-label))
         (asm-label done-label)
         ;; sfp = seg + top-off
         (asm-insn 'add abi-sfp abi-seg 'x4)
         ;; restore prompt-chain / winders / marks from continuation fields
         (asm-insn 'la 'x30 (asm-sym control-prompt-chain-label))
         (asm-insn 'ld 'x31 'x1 continuation-prompt-chain-off)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'la 'x30 (asm-sym control-winders-label))
         (asm-insn 'ld 'x31 'x1 continuation-winders-off)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'la 'x30 (asm-sym control-marks-label))
         (asm-insn 'ld 'x31 'x1 continuation-marks-off)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'jalr 'x0 'x5 0))))

;; (abort-to-prompt prompt value): truncate sfp to prompt.sfp-off, restore
;; prompt.parent / boundary winders+marks, deliver value in rv, jump
;; prompt.resume-addr.
(define (emit-abort-to-prompt fun layout instr)
  (define args (core-instr-args instr))
  (define prompt-op (car args))
  (define value-op (cadr args))
  (append
   (load-operand-to layout prompt-op 'x1 'x30)
   (load-operand-to layout value-op abi-rv 'x30)
   (list (asm-insn 'ld 'x2 'x1 prompt-sfp-off)    ; sfp-off boundary
         (asm-insn 'ld 'x5 'x1 prompt-resume-off) ; abort resume code label
         (asm-insn 'add abi-sfp abi-seg 'x2)
         ;; prompt-chain = prompt.parent
         (asm-insn 'la 'x30 (asm-sym control-prompt-chain-label))
         (asm-insn 'ld 'x31 'x1 prompt-parent-off)
         (asm-insn 'sd 'x31 'x30 0)
         ;; winders = prompt.winders
         (asm-insn 'la 'x30 (asm-sym control-winders-label))
         (asm-insn 'ld 'x31 'x1 prompt-winders-off)
         (asm-insn 'sd 'x31 'x30 0)
         ;; marks = prompt.marks
         (asm-insn 'la 'x30 (asm-sym control-marks-label))
         (asm-insn 'ld 'x31 'x1 prompt-marks-off)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'jalr 'x0 'x5 0))))

