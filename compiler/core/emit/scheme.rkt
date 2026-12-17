#lang racket/base

;; Emitters for scheme-specific core operations:
;;   alloc : bump allocate `size` bytes from scheme ap/lim (x26/x25)
;;   app   : dynamic closure call (tag/type/arity checks, closure free capture
;;           copy, 2-word frame build, fast + overflow slow path)

(provide emit-alloc
         emit-app
         emit-state-get
         scheme-runtime-helpers)

(require racket/list
         "memory.rkt"
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt"
         "boundary.rkt")

;; Emitted only when a module contains scheme functions.  Dynamic call checks
;; and allocation failures jump here; "TRAP" is visible on the QEMU UART.
(define (scheme-runtime-helpers)
  (list
   (asm-label 'scheme-trap)
   (asm-insn 'li 'x31 #x10000000)
   (asm-insn 'li 'x30 84) (asm-insn 'sb 'x30 'x31 0) ; T
   (asm-insn 'li 'x30 82) (asm-insn 'sb 'x30 'x31 0) ; R
   (asm-insn 'li 'x30 65) (asm-insn 'sb 'x30 'x31 0) ; A
   (asm-insn 'li 'x30 80) (asm-insn 'sb 'x30 'x31 0) ; P
   (asm-insn 'li 'x30 10) (asm-insn 'sb 'x30 'x31 0) ; newline
   (asm-insn 'li 'x17 93)
   (asm-insn 'li 'x10 0)
   (asm-insn 'ecall)
   (asm-label 'scheme-trap-spin)
   (asm-insn 'j (asm-sym 'scheme-trap-spin))))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (load-word dst base off)
  (if (fits12? off)
      (list (asm-insn 'ld dst base off))
      (list (asm-insn 'li dst off)
            (asm-insn 'add dst base dst)
            (asm-insn 'ld dst dst 0))))

(define (add-imm dst src n)
  (cond
    [(zero? n) (list (asm-insn 'addi dst src 0))]
    [(fits12? n) (list (asm-insn 'addi dst src n))]
    [else (list (asm-insn 'li dst n)
                (asm-insn 'add dst src dst))]))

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
(define (emit-state-get kind dst)
  (define d (preg! dst 'state-get))
  (case kind
    [(seg) (list (asm-insn 'addi d abi-seg 0))]
    [(sfp-off) (list (asm-insn 'sub d abi-sfp abi-seg))]
    [(slim) (list (asm-insn 'addi d abi-slim 0))]
    [else (errorf 'emit "bad state-get kind: ~a" kind)]))

;; ---------------------------------------------------------------------------
;; dynamic closure call

(define (move-operand-to-reg layout x scratch)
  (define-values (pre r) (operand->reg layout 'val x scratch))
  (if (eq? r scratch)
      pre
      (append pre (list (asm-insn 'addi scratch r 0)))))

(define (app-copy-and-finish layout desc-reg rants ret-address tag finish-insns)
  ;; On entry: x1 = closure ptr, x2 = code-desc ptr, x30 = new frame base.
  ;; x4 is loaded with the frame-layout ptr, x3 is the env copy loop counter.
  (define loop-label (list 'app-env-loop ret-address tag))
  (define done-label (list 'app-env-done ret-address tag))
  (define arg-insns
    (append*
     (for/list ([arg (in-list rants)] [i (in-naturals)])
       (define param-entry-offset (+ 40 (* 32 i)))
       (append
        (move-operand-to-reg layout arg 'x29)
        ;; x29 = arg value; x31 = param offset loaded from frame-layout
        (load-word 'x31 'x4 param-entry-offset)
        (list (asm-insn 'add 'x31 'x30 'x31)
              (asm-insn 'sd 'x29 'x31 0))))))
  (append
   ;; x4 = desc + frame-layout offset (position independent)
   (list (asm-insn 'ld 'x4 desc-reg 16)
         (asm-insn 'add 'x4 desc-reg 'x4))
   arg-insns
   ;; Prepare free-field copy: x29 = closure+16, x1 = entry code address,
   ;; x3 = n-env, x4 = first hidden env param entry.
   (list (asm-insn 'addi 'x29 'x1 16)
         (asm-insn 'ld 'x1 desc-reg 0)
         (asm-insn 'add 'x1 desc-reg 'x1)
         (asm-insn 'ld 'x3 desc-reg 32))
   (add-imm 'x4 'x4 (+ 40 (* 32 (length rants))))
   (list (asm-insn 'beq 'x3 'x0 (asm-sym done-label))
         (asm-label loop-label)
         (asm-insn 'ld 'x31 'x4 0)      ; param slot offset
         (asm-insn 'add 'x31 'x30 'x31)
         (asm-insn 'ld 'x2 'x29 0)      ; closure free value
         (asm-insn 'sd 'x2 'x31 0)
         (asm-insn 'addi 'x29 'x29 8)
         (asm-insn 'addi 'x4 'x4 32)
         (asm-insn 'addi 'x3 'x3 -1)
         (asm-insn 'bne 'x3 'x0 (asm-sym loop-label))
         (asm-label done-label))
   finish-insns))

(define (emit-app fun layout instr)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define rator (cadr args))
  (define ret-label (last args))
  (define rants (drop-right (cddr args) 1))
  (define nargs (length rants))
  (define self-size (frame-layout-size layout))
  (define ret-address (qualify fun ret-label))
  (define slow-label (list 'app-slow ret-address))
  (define size-ok-label (list 'app-segmax-ok ret-address))

  ;; --- checks: value tag 000, closure type 7, arity, then read frame size ---
  (define check-insns
    (append
     (move-operand-to-reg layout rator 'x1)
     ;; low 3-bit pointer tag must be 000
     (list (asm-insn 'andi 'x2 'x1 7)
           (asm-insn 'bne 'x2 'x0 (asm-sym 'scheme-trap))
           ;; header type field must be 7 (closure)
           (asm-insn 'ld 'x2 'x1 0)
           (asm-insn 'srli 'x2 'x2 16)
           (asm-insn 'li 'x3 #xffffff)
           (asm-insn 'and 'x2 'x2 'x3)
           (asm-insn 'li 'x3 7)
           (asm-insn 'bne 'x2 'x3 (asm-sym 'scheme-trap))
           ;; desc = closure[1]
           (asm-insn 'ld 'x2 'x1 8)
           ;; arity = desc.n-param at +24
           (asm-insn 'ld 'x3 'x2 24)
           (asm-insn 'li 'x4 nargs)
           (asm-insn 'bne 'x3 'x4 (asm-sym 'scheme-trap))
           ;; callee frame-size at desc+8
           (asm-insn 'ld 'x3 'x2 8))))

  ;; --- fast path: fit in current segment, write 2-word header, copy args ---
  (define fast-stack-check
    (append
     (address+ 'x30 abi-sfp self-size)
     (list (asm-insn 'add 'x4 'x30 'x3)
           (asm-insn 'bltu abi-slim 'x4 (asm-sym slow-label)))))

  (define fast-header
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 0)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 8)))

  (define fast-copy
    (app-copy-and-finish layout 'x2 rants ret-address 'fast
                         (list (asm-insn 'addi abi-sfp 'x30 0)
                               (asm-insn 'jalr 'x0 'x1 0))))

  ;; --- slow path: allocate a fresh scheme segment, underflow record + frame ---
  (define slow-insns
    (append
     (list
      ;; segment size = align16(max(4096, 64 + callee-size))
      (asm-insn 'addi 'x4 'x3 64)
      (asm-insn 'addi 'x4 'x4 15)
      (asm-insn 'andi 'x4 'x4 -16)
      (asm-insn 'li 'x31 4096)
      (asm-insn 'bgeu 'x4 'x31 (asm-sym size-ok-label))
      (asm-insn 'addi 'x4 'x31 0)
      (asm-label size-ok-label)
      ;; scheme stack segments come from the immobile segment arena, not the
      ;; GC semispace (x26/x25 are the heap ap/lim).
      (asm-insn 'la 'x29 (asm-sym 'scheme-seg-ap))
      (asm-insn 'ld 'x30 'x29 0)
      (asm-insn 'add 'x31 'x30 'x4)
      (asm-insn 'la 'x29 (asm-sym 'scheme-seg-lim))
      (asm-insn 'ld 'x29 'x29 0)
      (asm-insn 'bltu 'x29 'x31 (asm-sym 'stack-fault))
      (asm-insn 'la 'x29 (asm-sym 'scheme-seg-ap))
      (asm-insn 'sd 'x31 'x29 0)
      (asm-insn 'addi 'x30 'x30 64)
      (asm-insn 'sd abi-seg 'x30 -64)
      (asm-insn 'sd 'x4 'x30 -48)
      (asm-insn 'sd 'x0 'x30 -32)
      (asm-insn 'la 'x31 (asm-sym ret-address))
      (asm-insn 'sd 'x31 'x30 -24)
      (asm-insn 'sub 'x31 abi-sfp abi-seg)
      (asm-insn 'sd 'x31 'x30 -16)
      (asm-insn 'la 'x31 (asm-sym 'underflow_entry))
      (asm-insn 'sd 'x31 'x30 0)
      (asm-insn 'sd 'x0 'x30 8))
     (app-copy-and-finish layout 'x2 rants ret-address 'slow
                          (list (asm-insn 'addi abi-seg 'x30 -64)
                                (asm-insn 'ld 'x31 abi-seg 16)
                                (asm-insn 'add abi-slim abi-seg 'x31)
                                (asm-insn 'addi abi-sfp 'x30 0)
                                (asm-insn 'jalr 'x0 'x1 0)))))

  ;; --- return point: store rv into caller dst slot / reg ---
  (define ret-insns
    (cond
      [(not dst) '()]
      [(core-operand-preg? dst)
       (define d (core-operand-preg-name dst))
       (if (eq? d abi-rv) '() (list (asm-insn 'addi d abi-rv 0)))]
      [(core-operand-slot? dst)
       (emit-store* layout 'val dst (core-i 0) (core-p abi-rv))]
      [else (errorf 'emit "bad app dst: ~a" dst)]))

  (append check-insns
          fast-stack-check
          fast-header
          fast-copy
          (list (asm-label slow-label))
          slow-insns
          (list (asm-label ret-address))
          ret-insns))
