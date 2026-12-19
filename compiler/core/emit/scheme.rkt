#lang racket/base

;; Emitters for scheme-specific core operations:
;;   alloc                  : bump allocate from scheme ap/lim + GC slow path
;;   state-get              : read fixed scheme machine-state registers
;;   snapshot/continuation  : bounded snapshot capture/resume/abort
;;
;; Dynamic closure calls (`app` / `app-list`) live in `emit/scheme-app.rkt`.

(provide emit-alloc
         emit-state-get
         emit-snapshot-capture
         emit-resume-point
         emit-resume-continuation
         emit-abort-to-prompt
         emit-trap
         scheme-runtime-helpers)

(require racket/list
         "memory.rkt"
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt"
         "boundary.rkt"
         (only-in "../boundary.rkt" world-context-offset))

;; Emitted only when a module contains scheme functions.  Dynamic call checks
;; and allocation failures jump here; "TRAP" is visible on the QEMU UART.
(define (emit-fatal-text label text)
  (append
   (list (asm-label label)
         (asm-insn 'li 'x31 #x10000000))
   (append*
    (for/list ([ch (in-list (string->list text))])
      (list (asm-insn 'li 'x30 (char->integer ch))
            (asm-insn 'sb 'x30 'x31 0))))
   (list (asm-insn 'li 'x17 93)
         (asm-insn 'li 'x10 0)
         (asm-insn 'ecall)
         (asm-label (list label 'spin))
         (asm-insn 'j (asm-sym (list label 'spin))))))

(define (scheme-runtime-helpers)
  (append
   (emit-fatal-text 'scheme-trap "TRAP\n")
   (emit-fatal-text 'scheme-snapshot-fault "SNAPSHOT OVERFLOW\n")))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (emit-alloc fun layout globals code-info boundary-abi instr point-label)
  ;; type/flags operands are carried for metadata/diagnostics; lower stores the
  ;; object header explicitly, so emit only allocates `size` bytes here.
  ;; Slow path calls the rt GC boundary entry with this function's raw
  ;; alloc-boundary-state slot (live-map = preceding safepoint).
  (define args (core-instr-args instr))
  (define dst (car args))
  (define size (core-operand-imm-value (cadr args)))
  (define state-op (list-ref args 4))
  (unless (core-operand-slot? state-op)
    (errorf 'emit "alloc state operand must be a frame slot: ~a" state-op))
  (define state-slot-id (core-operand-slot-id state-op))
  (define aligned (align-up size 8))
  (define slow-label (list 'alloc-slow (core-fun-label fun) point-label))
  (define done-label (list 'alloc-done (core-fun-label fun) point-label))
  (define gc-ret-label (list 'alloc-gc-ret (core-fun-label fun) point-label))
  (define lm-label (scheme-live-map-label (core-fun-label fun) point-label))
  (define gc-call
    (emit-boundary-call-sequence
     fun layout code-info boundary-abi
     '(scheme.gc gc-collect-boundary)
     state-slot-id
     lm-label
     gc-ret-label
     '()
     '(may-gc?)))
  (define alloc-seq
    (append
     (list
      (asm-insn 'li 'x30 aligned)
      (asm-insn 'add 'x31 'x26 'x30)
      (asm-insn 'bltu 'x25 'x31 (asm-sym slow-label))
      (asm-insn 'addi 'x29 'x26 0)
      (asm-insn 'addi 'x26 'x31 0)
      (asm-insn 'j (asm-sym done-label))
      (asm-label slow-label))
     gc-call
     (list
      ;; Retry once after GC; a still-full semispace is a hard heap fault.
      (asm-insn 'li 'x30 aligned)
      (asm-insn 'add 'x31 'x26 'x30)
      (asm-insn 'bltu 'x25 'x31 (asm-sym 'scheme-trap))
      (asm-insn 'addi 'x29 'x26 0)
      (asm-insn 'addi 'x26 'x31 0)
      (asm-label done-label))))
  (append
   alloc-seq
   (cond
     [(not dst) '()]
     [(core-operand-preg? dst)
      (define d (core-operand-preg-name dst))
      (if (eq? d 'x29) '() (list (asm-insn 'addi d 'x29 0)))]
     [(core-operand-slot? dst)
      (emit-store* layout 'val dst (core-i 0) (core-p 'x29))]
     [else (errorf 'emit "bad alloc dst: ~a" dst)])))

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
;; Allocate a bounded snapshot stack-block from runtime-state.snapshot-arena
;; (ap at +32, lim at +40), fill its 64B header, and copy the active stack
;; slice [seg+off, seg+top-end) into the snapshot at the same offsets.
(define (emit-snapshot-capture fun layout instr tid)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define off (cadr args))
  (define top-end (caddr args))
  (define resume (cadddr args))
  (define loop-label (list 'snap-copy-loop (core-fun-label fun) tid))
  (define done-label (list 'snap-copy-done (core-fun-label fun) tid))
  (append
   ;; x1 = off, x2 = top-end, x3 = resume code address
   (load-operand-to layout off 'x1 'x30)
   (load-operand-to layout top-end 'x2 'x30)
   (load-operand-to layout resume 'x3 'x30)
   ;; x5 = ((world-context + scheme-runtime-state) -> state)
   (list (asm-insn 'li 'x30 (world-context-offset 'scheme-runtime-state))
         (asm-insn 'add 'x5 abi-ctx 'x30)
         (asm-insn 'ld 'x5 'x5 0)
         ;; 64B runtime-state: +32 snapshot-arena-ap, +40 lim
         (asm-insn 'ld 'x6 'x5 32)
         (asm-insn 'ld 'x7 'x5 40)
         ;; size = align16(top-end)
         (asm-insn 'addi 'x29 'x2 15)
         (asm-insn 'andi 'x29 'x29 -16)
         (asm-insn 'add 'x30 'x6 'x29)
         (asm-insn 'bltu 'x7 'x30 (asm-sym 'scheme-snapshot-fault))
         (asm-insn 'sd 'x30 'x5 32)
         (asm-insn 'addi 'x4 'x6 0)
         ;; snapshot header: link/owner=0, limit=size, used=top-end,
         ;; flags=bottom|frozen=3, ur fields=0
         (asm-insn 'sd 'x0 'x4 0)
         (asm-insn 'sd 'x0 'x4 8)
         (asm-insn 'sd 'x29 'x4 16)
         (asm-insn 'sd 'x2 'x4 24)
         (asm-insn 'li 'x31 3)
         (asm-insn 'sd 'x31 'x4 32)
         (asm-insn 'sd 'x0 'x4 40)
         (asm-insn 'sd 'x0 'x4 48)
         (asm-insn 'sd 'x0 'x4 56)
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
   ;; continuation layout: +16 prompt-chain, +24 winders, +32 marks,
   ;; +48 kind, +56 stack, +64 off, +72 top-off, +80 resume.
   (list (asm-insn 'ld 'x2 'x1 56)   ; snapshot base
         (asm-insn 'ld 'x3 'x1 64)   ; off
         (asm-insn 'ld 'x4 'x1 72)   ; top-off
         (asm-insn 'ld 'x5 'x1 80)   ; resume-addr
         (asm-insn 'ld 'x6 'x2 24)   ; used = top-end offset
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
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control prompt-chain)))
         (asm-insn 'ld 'x31 'x1 16)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control winders)))
         (asm-insn 'ld 'x31 'x1 24)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control marks)))
         (asm-insn 'ld 'x31 'x1 32)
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
   (list (asm-insn 'ld 'x2 'x1 56)         ; sfp-off boundary
         (asm-insn 'ld 'x5 'x1 64)         ; abort resume code label
         (asm-insn 'add abi-sfp abi-seg 'x2)
         ;; prompt-chain = prompt.parent
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control prompt-chain)))
         (asm-insn 'ld 'x31 'x1 24)
         (asm-insn 'sd 'x31 'x30 0)
         ;; winders = prompt.winders
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control winders)))
         (asm-insn 'ld 'x31 'x1 32)
         (asm-insn 'sd 'x31 'x30 0)
         ;; marks = prompt.marks
         (asm-insn 'la 'x30 (asm-sym '(%scheme-control marks)))
         (asm-insn 'ld 'x31 'x1 40)
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'jalr 'x0 'x5 0))))

(define (emit-trap)
  (list (asm-insn 'j (asm-sym 'scheme-trap))))
