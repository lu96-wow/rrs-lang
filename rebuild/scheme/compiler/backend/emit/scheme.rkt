#lang racket/base

;; Emitters for scheme-specific core operations:
;;   alloc                  : bump allocate from scheme ap/lim + GC slow path
;;   trap/runtime-helpers   : scheme-local fatal helpers
;;
;; Minimal machine leaf ops (state-get/resume-point/resume-jump) live in
;; `scheme/state/compiler/snapshot-lower.rkt` (re-exported here for handlers);
;; snapshot allocation/copy/restore are rt state helpers.
;; Dynamic closure calls (`app` / `app-list`) live in `emit/scheme-app.rkt`.

(provide emit-alloc
         emit-trap
         scheme-runtime-helpers
         (all-from-out "../../../state/compiler/snapshot-lower.rkt"))

(require racket/list
         "../../../../rt/compiler/core/emit/memory.rkt"
         "../../../../rt/compiler/core/ir.rkt"
         "../../../../rt/compiler/core/asm.rkt"
         "../../../../rt/compiler/core/frame.rkt"
         "../../../../rt/compiler/core/registers.rkt"
         "../../../../rt/compiler/core/types.rkt"
         "boundary.rkt"
         "../../../state/compiler/gc-abi.rkt"
         "../../../state/compiler/snapshot-lower.rkt"
         "../../meta.rkt")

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
   (emit-fatal-text scheme-stack-fault-label "STACK OVERFLOW\n")
   (emit-fatal-text scheme-trap-label "TRAP\n")
   (emit-fatal-text scheme-snapshot-fault-label "SNAPSHOT OVERFLOW\n")))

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
     gc-boundary-label
     state-slot-id
     lm-label
     gc-ret-label
     '()
     '(may-gc?)
     gc-boundary-state-param))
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
      (asm-insn 'bltu 'x25 'x31 (asm-sym scheme-trap-label))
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

(define (emit-trap)
  (list (asm-insn 'j (asm-sym scheme-trap-label))))
