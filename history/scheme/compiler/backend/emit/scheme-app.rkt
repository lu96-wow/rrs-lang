#lang racket/base

;; Scheme dynamic closure call emission:
;;   app      : fixed arity args present in caller frame slots
;;   app-list : args packaged as a proper Scheme list (`apply`)
;;
;; Both paths share:
;;   - tag/type/dispatch (normal closure type 7 or case closure type 18);
;;   - code-desc/case-desc arity selection (fixed vs rest);
;;   - fixed/rest frame prologue and hidden-env copy;
;;   - callee entry jump and caller return-value store.
;;
;; The rest-clause path of `app` allocates a contiguous block of pair objects
;; for the rest list, using the caller's preceding safepoint live-map plus the
;; function's alloc-boundary-state slot for the GC slow path.  `app-list` never
;; allocates: rest clauses reuse the list tail directly.

(provide emit-app
         emit-app-list
         emit-tailcall-app
         emit-tailcall-app-list)

(require racket/list
         "../../../../rt/compiler/core/emit/memory.rkt"
         "layout-compat.rkt"
         "../../../../rt/compiler/core/ir.rkt"
         "../../../../rt/compiler/core/asm.rkt"
         "../../../../rt/compiler/core/frame.rkt"
         "../../../../rt/compiler/core/registers.rkt"
         "../../../../rt/compiler/core/types.rkt"
         "../../../state/compiler/gc-abi.rkt"
         "../../meta.rkt"
         "boundary.rkt")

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
    [else (list (asm-insn 'li 'x31 n)
                (asm-insn 'add dst src 'x31))]))

(define (move-operand-to-reg layout x scratch)
  (define-values (pre r) (operand->reg layout 'val x scratch))
  (if (eq? r scratch)
      pre
      (append pre (list (asm-insn 'addi scratch r 0)))))

(define (app-frame-prologue self-size ret-address)
  ;; On entry x3 = callee frame-size.  Returns x30 = new frame base with the
  ;; 2-word scheme frame header written.
  (append
   (address+ 'x30 abi-sfp self-size)
   (list (asm-insn 'add 'x4 'x30 'x3)
         (asm-insn 'bltu abi-slim 'x4 (asm-sym scheme-stack-fault-label))
         (asm-insn 'la 'x31 (asm-sym ret-address))
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'sub 'x31 abi-sfp abi-seg)
         (asm-insn 'sd 'x31 'x30 8))))

(define (app-copy-env-and-jump-insns env-loop env-done)
  ;; On entry: x1 = closure ptr, x2 = selected code-desc, x3 = first hidden
  ;; env param entry, x30 = new frame base.  Copies n-env free values from
  ;; closure+16 into the trailing callee param slots and jumps to entry.
  (append
   (list (asm-insn 'addi 'x29 'x1 scheme-closure-free-off)
         (asm-insn 'ld 'x1 'x2 scheme-cd-entry-off)
         (asm-insn 'add 'x1 'x2 'x1)
         (asm-insn 'ld 'x6 'x2 scheme-cd-n-env-off)
         (asm-insn 'beq 'x6 'x0 (asm-sym env-done))
         (asm-label env-loop)
         (asm-insn 'ld 'x31 'x3 0)
         (asm-insn 'add 'x31 'x30 'x31)
         (asm-insn 'ld 'x4 'x29 0)
         (asm-insn 'sd 'x4 'x31 0)
         (asm-insn 'addi 'x29 'x29 8)
         (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
         (asm-insn 'addi 'x6 'x6 -1)
         (asm-insn 'bne 'x6 'x0 (asm-sym env-loop))
         (asm-label env-done)
         (asm-insn 'addi abi-sfp 'x30 0)
         (asm-insn 'jalr 'x0 'x1 0))))

(define (app-dispatch-insns layout ret-address rator-op fixed-label rest-label)
  ;; On entry x6 = nargs.  Selects the effective code-desc into x2, loads
  ;; arity metadata, and branches:
  ;;   fixed: nargs == required -> x3 = frame-size, jump fixed-label
  ;;   rest : nargs >= required -> x3 = frame-size, jump rest-label
  ;; All failures trap.  x6 (nargs), x1 (closure), x2 (desc) survive.
  (define case-loop (list 'app-case-loop ret-address))
  (define case-fixed-check (list 'app-case-fixed-check ret-address))
  (define case-next (list 'app-case-next ret-address))
  (define case-found (list 'app-case-found ret-address))
  (define normal-desc (list 'app-normal-desc ret-address))
  (define call-mode (list 'app-call-mode ret-address))
  (define rest-mode (list 'app-rest-mode ret-address))
  (append
   (move-operand-to-reg layout rator-op 'x1)
   (list
    ;; low 3-bit pointer tag must be 000
    (asm-insn 'andi 'x2 'x1 7)
    (asm-insn 'bne 'x2 'x0 (asm-sym scheme-trap-label))
    ;; header type: 7 = closure, 18 = case-lambda closure
    (asm-insn 'ld 'x2 'x1 0)
    (asm-insn 'srli 'x2 'x2 16)
    (asm-insn 'li 'x3 #xffffff)
    (asm-insn 'and 'x2 'x2 'x3)
    (asm-insn 'li 'x3 scheme-type-closure)
    (asm-insn 'beq 'x2 'x3 (asm-sym normal-desc))
    (asm-insn 'li 'x3 scheme-type-case-closure)
    (asm-insn 'bne 'x2 'x3 (asm-sym scheme-trap-label))
    ;; case closure: closure+8 = case-desc; scan source-order entries
    (asm-insn 'ld 'x2 'x1 scheme-closure-code-desc-off)
    (asm-insn 'ld 'x3 'x2 scheme-case-desc-count-off)
    (asm-insn 'addi 'x31 'x2 scheme-case-desc-entries-off)
    (asm-label case-loop)
    (asm-insn 'beq 'x3 'x0 (asm-sym scheme-trap-label))
    (asm-insn 'ld 'x29 'x31 scheme-case-desc-entry-min-arity-off)
    (asm-insn 'ld 'x5 'x31 scheme-case-desc-entry-flags-off)
    (asm-insn 'beq 'x5 'x0 (asm-sym case-fixed-check))
    (asm-insn 'li 'x7 scheme-case-arity-rest)
    (asm-insn 'bne 'x5 'x7 (asm-sym scheme-trap-label))
    ;; rest entry: nargs >= min-arity
    (asm-insn 'bltu 'x6 'x29 (asm-sym case-next))
    (asm-insn 'j (asm-sym case-found))
    (asm-label case-fixed-check)
    (asm-insn 'beq 'x6 'x29 (asm-sym case-found))
    (asm-label case-next)
    (asm-insn 'addi 'x31 'x31 scheme-case-desc-entry-size)
    (asm-insn 'addi 'x3 'x3 -1)
    (asm-insn 'j (asm-sym case-loop))
    (asm-label case-found)
    (asm-insn 'ld 'x29 'x31 scheme-case-desc-entry-desc-off)
    (asm-insn 'add 'x2 'x2 'x29)       ; selected clause code-desc
    (asm-insn 'j (asm-sym call-mode))
    (asm-label normal-desc)
    (asm-insn 'ld 'x2 'x1 scheme-closure-code-desc-off)
    (asm-label call-mode)
    (asm-insn 'ld 'x3 'x2 scheme-cd-arity-flags-off)
    (asm-insn 'ld 'x4 'x2 scheme-cd-required-arity-off)
    (asm-insn 'li 'x5 scheme-case-arity-rest)
    (asm-insn 'beq 'x3 'x5 (asm-sym rest-mode))
    (asm-insn 'bne 'x3 'x0 (asm-sym scheme-trap-label))
    ;; fixed clause: nargs == required
    (asm-insn 'bne 'x6 'x4 (asm-sym scheme-trap-label))
    (asm-insn 'ld 'x3 'x2 scheme-cd-frame-size-off)
    (asm-insn 'j (asm-sym fixed-label))
    (asm-label rest-mode)
    (asm-insn 'bltu 'x6 'x4 (asm-sym scheme-trap-label))
    (asm-insn 'ld 'x3 'x2 scheme-cd-frame-size-off)
    (asm-insn 'j (asm-sym rest-label)))))

(define (app-return-insns layout dst)
  (cond
    [(not dst) '()]
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (if (eq? d abi-rv) '() (list (asm-insn 'addi d abi-rv 0)))]
    [(core-operand-slot? dst)
     (emit-store* layout 'val dst (core-i 0) (core-p abi-rv))]
    [else (errorf 'emit "bad app result operand: ~a" dst)]))

(define (app-alloc-state-slot-id fun)
  (or (for/first ([sl (in-list (core-fun-slots fun))]
                  #:when (and (eq? (core-slot-kind sl) 'raw)
                              (equal? (core-slot-name sl)
                                      "alloc-boundary-state")))
        (core-slot-id sl))
      (errorf 'emit
              "scheme app in ~a has no raw alloc-boundary-state slot"
              (core-fun-label fun))))

(define (emit-app fun layout globals code-info boundary-abi point-label instr)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define rator (cadr args))
  (define ret-label (last args))
  (define rants (drop-right (cddr args) 1))
  (define nargs (length rants))
  (define self-size (frame-layout-size layout))
  (define ret-address (qualify fun ret-label))

  ;; Scheme lowering emits app rator/arguments as frame slots; the rest path
  ;; relies on this for GC-safe argument access and restart after GC.
  (unless (core-operand-slot? rator)
    (errorf 'emit "scheme app rator must be a frame slot: ~a" rator))
  (for ([r (in-list rants)])
    (unless (core-operand-slot? r)
      (errorf 'emit "scheme app argument must be a frame slot: ~a" r)))

  (define restart-label (list 'app-restart ret-address))
  (define fixed-label (list 'app-fixed-path ret-address))
  (define rest-label (list 'app-rest-path ret-address))
  (define state-slot-id (app-alloc-state-slot-id fun))
  (unless point-label
    (errorf 'emit "scheme app in ~a has no preceding safepoint"
            (core-fun-label fun)))
  (define lm-label
    (scheme-live-map-label (core-fun-label fun) point-label))
  (define arg-table-label
    (scheme-app-args-label (core-fun-label fun) ret-label))

  (define fixed-path
    (append
     (list (asm-label fixed-label))
     (app-frame-prologue self-size ret-address)
     (list (asm-insn 'ld 'x4 'x2 scheme-cd-frame-layout-off)
           (asm-insn 'add 'x4 'x2 'x4))
     (append*
      (for/list ([arg (in-list rants)] [i (in-naturals)])
        (append
         (move-operand-to-reg layout arg 'x29)
         (append
          (load-word 'x31 'x4
                     (+ scheme-fl-params-off
                        (* scheme-fl-param-entry-size i)))
          (list (asm-insn 'add 'x31 'x30 'x31)
                (asm-insn 'sd 'x29 'x31 0))))))
     (add-imm 'x3 'x4
              (+ scheme-fl-params-off
                 (* scheme-fl-param-entry-size nargs)))
     (app-copy-env-and-jump-insns
      (list 'app-env-loop ret-address 'fixed)
      (list 'app-env-done ret-address 'fixed))))

  (define gc-slow-label (list 'app-rest-gc-slow ret-address))
  (define gc-ret-label (list 'app-rest-gc-ret ret-address))
  (define rest-build-label (list 'app-rest-build ret-address))
  (define rest-no-alloc-label (list 'app-rest-no-alloc ret-address))
  (define rest-ready-label (list 'app-rest-ready ret-address))
  (define build-loop-label (list 'app-rest-build-loop ret-address))
  (define req-loop-label (list 'app-rest-req-loop ret-address))
  (define req-done-label (list 'app-rest-req-done ret-address))

  (define gc-seq
    (emit-boundary-call-sequence
     fun layout code-info boundary-abi
     gc-boundary-label
     state-slot-id lm-label gc-ret-label
     '() '(may-gc?)
     gc-boundary-state-param))

  (define rest-path
    (append
     (list (asm-label rest-label))
     (app-frame-prologue self-size ret-address)
     (list
      ;; k = nargs - required (dispatch preserved x6 nargs)
      (asm-insn 'ld 'x4 'x2 scheme-cd-required-arity-off)
      (asm-insn 'sub 'x5 'x6 'x4)
      (asm-insn 'beq 'x5 'x0 (asm-sym rest-no-alloc-label))
      ;; Allocate 24*k bytes as one contiguous block of k pair objects.
      (asm-insn 'li 'x29 24)
      (asm-insn 'mul 'x7 'x5 'x29)
      (asm-insn 'add 'x31 'x26 'x7)
      (asm-insn 'bltu 'x25 'x31 (asm-sym gc-slow-label))
      (asm-insn 'addi 'x3 'x26 0)        ; block base
      (asm-insn 'addi 'x26 'x31 0)       ; bump ap
      (asm-insn 'j (asm-sym rest-build-label))
      (asm-label gc-slow-label))
     gc-seq
     (list (asm-insn 'j (asm-sym restart-label))
           (asm-label rest-build-label)
           ;; x7 = pair pointer for last extra arg = block + 24*(k-1)
           (asm-insn 'addi 'x7 'x5 -1)
           (asm-insn 'li 'x29 24)
           (asm-insn 'mul 'x7 'x7 'x29)
           (asm-insn 'add 'x7 'x3 'x7)
           ;; x3 = arg-offset table entry for index nargs-1
           (asm-insn 'la 'x3 (asm-sym arg-table-label))
           (asm-insn 'li 'x29
                     (+ scheme-app-args-entries-off
                        (* scheme-app-args-entry-size (sub1 nargs))))
           (asm-insn 'add 'x3 'x3 'x29)
           (asm-insn 'li 'x4 scheme-null-immediate)   ; tail
           (asm-insn 'li 'x31 scheme-pair-header-word)
           (asm-label build-loop-label)
           (asm-insn 'ld 'x29 'x3 0)
           (asm-insn 'add 'x29 abi-sfp 'x29)
           (asm-insn 'ld 'x29 'x29 0)
           (asm-insn 'sd 'x31 'x7 0)                  ; pair header
           (asm-insn 'sd 'x29 'x7 8)                  ; car
           (asm-insn 'sd 'x4 'x7 16)                  ; cdr = tail
           (asm-insn 'addi 'x4 'x7 0)                 ; tail = pair
           (asm-insn 'addi 'x7 'x7 -24)
           (asm-insn 'addi 'x3 'x3 (- scheme-app-args-entry-size))
           (asm-insn 'addi 'x5 'x5 -1)
           (asm-insn 'bne 'x5 'x0 (asm-sym build-loop-label))
           (asm-insn 'j (asm-sym rest-ready-label))
           (asm-label rest-no-alloc-label)
           (asm-insn 'li 'x4 scheme-null-immediate)
           (asm-label rest-ready-label)
           ;; x4 = rest head.  Copy required args 0..m-1.
           (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
           (asm-insn 'add 'x3 'x2 'x3)
           (asm-insn 'addi 'x3 'x3 scheme-fl-params-off)
           (asm-insn 'la 'x6 (asm-sym arg-table-label))
           (asm-insn 'addi 'x6 'x6 scheme-app-args-entries-off)
           (asm-insn 'ld 'x5 'x2 scheme-cd-required-arity-off)
           (asm-label req-loop-label)
           (asm-insn 'beq 'x5 'x0 (asm-sym req-done-label))
           (asm-insn 'ld 'x31 'x6 0)
           (asm-insn 'add 'x31 abi-sfp 'x31)
           (asm-insn 'ld 'x31 'x31 0)
           (asm-insn 'ld 'x29 'x3 0)
           (asm-insn 'add 'x29 'x30 'x29)
           (asm-insn 'sd 'x31 'x29 0)
           (asm-insn 'addi 'x6 'x6 scheme-app-args-entry-size)
           (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
           (asm-insn 'addi 'x5 'x5 -1)
           (asm-insn 'j (asm-sym req-loop-label))
           (asm-label req-done-label)
           ;; x3 now points at param[m] = rest slot.
           (asm-insn 'ld 'x31 'x3 0)
           (asm-insn 'add 'x31 'x30 'x31)
           (asm-insn 'sd 'x4 'x31 0)
           (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size))
     (app-copy-env-and-jump-insns
      (list 'app-env-loop ret-address 'rest)
      (list 'app-env-done ret-address 'rest))))

  (append
   (list (asm-label restart-label)
         (asm-insn 'li 'x6 nargs))
   (app-dispatch-insns layout ret-address rator fixed-label rest-label)
   fixed-path
   rest-path
   (list (asm-label ret-address))
   (app-return-insns layout dst)))

(define (emit-app-list fun layout instr)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define rator (cadr args))
  (define list-op (caddr args))
  (define ret-label (last args))
  (define self-size (frame-layout-size layout))
  (define ret-address (qualify fun ret-label))
  (unless (core-operand-slot? rator)
    (errorf 'emit "scheme app-list rator must be a frame slot: ~a" rator))
  (unless (core-operand-slot? list-op)
    (errorf 'emit "scheme app-list args list must be a frame slot: ~a" list-op))

  (define count-loop (list 'app-list-count-loop ret-address))
  (define count-done (list 'app-list-count-done ret-address))
  (define fixed-label (list 'app-list-fixed-path ret-address))
  (define rest-label (list 'app-list-rest-path ret-address))
  (define fixed-loop (list 'app-list-fixed-loop ret-address))
  (define fixed-copy-done (list 'app-list-fixed-copy-done ret-address))
  (define rest-req-loop (list 'app-list-rest-req-loop ret-address))
  (define rest-no-req (list 'app-list-rest-no-req ret-address))

  ;; Count/validate proper pair list; x6 = argc.
  (define count-insns
    (append
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'li 'x6 0)
      (asm-label count-loop)
      (asm-insn 'li 'x7 scheme-null-immediate)
      (asm-insn 'beq 'x5 'x7 (asm-sym count-done))
      (asm-insn 'andi 'x29 'x5 7)
      (asm-insn 'bne 'x29 'x0 (asm-sym scheme-trap-label))
      (asm-insn 'ld 'x29 'x5 0)
      (asm-insn 'srli 'x29 'x29 16)
      (asm-insn 'li 'x31 #xffffff)
      (asm-insn 'and 'x29 'x29 'x31)
      (asm-insn 'li 'x31 scheme-type-pair)
      (asm-insn 'bne 'x29 'x31 (asm-sym scheme-trap-label))
      (asm-insn 'ld 'x5 'x5 16)
      (asm-insn 'addi 'x6 'x6 1)
      (asm-insn 'j (asm-sym count-loop))
      (asm-label count-done))))

  (define fixed-path
    (append
     (list (asm-label fixed-label))
     (app-frame-prologue self-size ret-address)
     (list
      (asm-insn 'ld 'x4 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x4 'x2 'x4)
      (asm-insn 'addi 'x3 'x4 scheme-fl-params-off))
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'beq 'x6 'x0 (asm-sym fixed-copy-done))
      (asm-label fixed-loop)
      (asm-insn 'ld 'x29 'x5 8)          ; car
      (asm-insn 'ld 'x31 'x3 0)          ; param offset
      (asm-insn 'add 'x31 'x30 'x31)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'ld 'x5 'x5 16)          ; cdr
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'bne 'x6 'x0 (asm-sym fixed-loop))
      (asm-label fixed-copy-done))
     (app-copy-env-and-jump-insns
      (list 'app-list-fixed-env-loop ret-address)
      (list 'app-list-fixed-env-done ret-address))))

  (define rest-path
    (append
     (list (asm-label rest-label))
     (app-frame-prologue self-size ret-address)
     (list
      (asm-insn 'ld 'x4 'x2 scheme-cd-required-arity-off))
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x3 'x2 'x3)
      (asm-insn 'addi 'x3 'x3 scheme-fl-params-off)
      (asm-insn 'beq 'x4 'x0 (asm-sym rest-no-req))
      (asm-label rest-req-loop)
      (asm-insn 'ld 'x29 'x5 8)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 'x30 'x31)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'ld 'x5 'x5 16)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x4 'x4 -1)
      (asm-insn 'bne 'x4 'x0 (asm-sym rest-req-loop))
      (asm-label rest-no-req)
      ;; x5 = rest tail; x3 points at param[m] = rest slot.
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 'x30 'x31)
      (asm-insn 'sd 'x5 'x31 0)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size))
     (app-copy-env-and-jump-insns
      (list 'app-list-rest-env-loop ret-address)
      (list 'app-list-rest-env-done ret-address))))

  (append count-insns
          (app-dispatch-insns layout ret-address rator fixed-label rest-label)
          fixed-path
          rest-path
          (list (asm-label ret-address))
          (app-return-insns layout dst)))

;; ---------------------------------------------------------------------------
;; dynamic fixed-arity tailcall
;;
;; `tailcall-app` reuses the current scheme frame for fixed-arity callees:
;; arguments are staged above max(caller-size, callee-size), copied into the
;; callee param slots relative to the unchanged SFP, hidden env values are
;; copied from the closure, and control jumps to the selected code-desc entry.
;; Rest-arity callees (which may allocate a rest list) fall back to an ordinary
;; `app` call followed by return, preserving semantics without frame growth for
;; the common fixed-arity loop/closures.

(define (copy-operand-to-temp layout arg off)
  (define-values (pre r) (operand->reg layout 'val arg 'x29))
  (define move (if (eq? r 'x29) '() (list (asm-insn 'addi 'x29 r 0))))
  (define store
    (if (fits12? off)
        (list (asm-insn 'sd 'x29 'x7 off))
        (list (asm-insn 'li 'x31 off)
              (asm-insn 'add 'x31 'x7 'x31)
              (asm-insn 'sd 'x29 'x31 0))))
  (append pre move store))

(define (emit-tailcall-app fun layout globals code-info boundary-abi point-label instr)
  (define args (core-instr-args instr))
  (define rator (car args))
  (define ret-label (last args))
  (define rants (drop-right (cdr args) 1))
  (define nargs (length rants))
  (define self-size (frame-layout-size layout))
  (define prefix (qualify fun (list 'tailapp ret-label)))
  (define dispatch-start (qualify fun (list 'tailapp-dispatch ret-label)))
  (define fixed-label (qualify fun (list 'tailapp-fixed ret-label)))
  (define rest-label (qualify fun (list 'tailapp-rest ret-label)))
  (define fixed-env-loop (qualify fun (list 'tailapp-env-loop ret-label 'fixed)))
  (define fixed-env-done (qualify fun (list 'tailapp-env-done ret-label 'fixed)))
  (define rest-env-loop (qualify fun (list 'tailapp-env-loop ret-label 'rest)))
  (define rest-env-done (qualify fun (list 'tailapp-env-done ret-label 'rest)))
  (define rest-gc-slow (qualify fun (list 'tailapp-gc-slow ret-label)))
  (define rest-gc-ret (qualify fun (list 'tailapp-gc-ret ret-label)))
  (define rest-build (qualify fun (list 'tailapp-rest-build ret-label)))
  (define rest-no-alloc (qualify fun (list 'tailapp-rest-no-alloc ret-label)))
  (define rest-ready (qualify fun (list 'tailapp-rest-ready ret-label)))
  (define rest-build-loop (qualify fun (list 'tailapp-rest-build-loop ret-label)))
  (define rest-stage-loop (qualify fun (list 'tailapp-rest-stage-loop ret-label)))
  (define rest-stage-done (qualify fun (list 'tailapp-rest-stage-done ret-label)))
  (define rest-copy-loop (qualify fun (list 'tailapp-rest-copy-loop ret-label)))
  (define rest-copy-done (qualify fun (list 'tailapp-rest-copy-done ret-label)))

  (define (temp-setup tag)
    (define use-self (qualify fun (list 'tailapp-use-self ret-label tag)))
    (define have-max (qualify fun (list 'tailapp-have-max ret-label tag)))
    (append
     (list
      ;; x1=closure, x2=code-desc, x3=callee frame-size.
      ;; x7 = SFP + max(self-size, callee-size); check temp_end <= slim.
      (asm-insn 'li 'x29 self-size)
      (asm-insn 'bltu 'x3 'x29 (asm-sym use-self))
      (asm-insn 'addi 'x30 'x3 0)
      (asm-insn 'j (asm-sym have-max))
      (asm-label use-self)
      (asm-insn 'addi 'x30 'x29 0)
      (asm-label have-max)
      (asm-insn 'add 'x7 abi-sfp 'x30)
      (asm-insn 'li 'x31 (* 8 nargs))
      (asm-insn 'add 'x31 'x7 'x31)
      (asm-insn 'bltu abi-slim 'x31 (asm-sym scheme-stack-fault-label)))))

  (define (env-copy-and-jump env-loop env-done)
    (append
     (list
      (asm-insn 'addi 'x29 'x1 scheme-closure-free-off)
      (asm-insn 'ld 'x6 'x2 scheme-cd-n-env-off)
      (asm-insn 'beq 'x6 'x0 (asm-sym env-done))
      (asm-label env-loop)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'ld 'x4 'x29 0)
      (asm-insn 'sd 'x4 'x31 0)
      (asm-insn 'addi 'x29 'x29 8)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'bne 'x6 'x0 (asm-sym env-loop))
      (asm-label env-done)
      (asm-insn 'ld 'x1 'x2 scheme-cd-entry-off)
      (asm-insn 'add 'x1 'x2 'x1)
      (asm-insn 'jalr 'x0 'x1 0))))

  (define fixed-path
    (append
     (list (asm-label fixed-label))
     (temp-setup 'fixed)
     ;; stage all argument values outside both caller and callee frames
     (append*
      (for/list ([r (in-list rants)] [i (in-naturals)])
        (copy-operand-to-temp layout r (* 8 i))))
     (list
      (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x3 'x2 'x3)
      (asm-insn 'addi 'x3 'x3 scheme-fl-params-off))
     ;; copy staged args into callee param slots relative to SFP
     (append*
      (for/list ([i (in-range nargs)])
        (append
         (load-word 'x31 'x3 (* i scheme-fl-param-entry-size))
         (list (asm-insn 'add 'x31 abi-sfp 'x31))
         (load-word 'x29 'x7 (* i 8))
         (list (asm-insn 'sd 'x29 'x31 0)))))
     (add-imm 'x3 'x3 (* nargs scheme-fl-param-entry-size))
     (env-copy-and-jump fixed-env-loop fixed-env-done)))

  (unless point-label
    (errorf 'emit "scheme tailcall-app in ~a has no preceding safepoint"
            (core-fun-label fun)))
  (define state-slot-id (app-alloc-state-slot-id fun))
  (define lm-label
    (scheme-live-map-label (core-fun-label fun) point-label))
  (define arg-table-label
    (scheme-app-args-label (core-fun-label fun) ret-label))
  (define gc-seq
    (emit-boundary-call-sequence
     fun layout code-info boundary-abi
     gc-boundary-label
     state-slot-id lm-label rest-gc-ret
     '() '(may-gc?)
     gc-boundary-state-param))

  (define rest-path
    (append
     (list (asm-label rest-label))
     ;; Build the rest list before touching the current frame: GC slow path
     ;; must see the intact caller frame and restart dispatch after moving.
     (list
      (asm-insn 'ld 'x4 'x2 scheme-cd-required-arity-off)
      (asm-insn 'sub 'x5 'x6 'x4)
      (asm-insn 'beq 'x5 'x0 (asm-sym rest-no-alloc))
      (asm-insn 'li 'x29 24)
      (asm-insn 'mul 'x7 'x5 'x29)
      (asm-insn 'add 'x31 'x26 'x7)
      (asm-insn 'bltu 'x25 'x31 (asm-sym rest-gc-slow))
      (asm-insn 'addi 'x3 'x26 0)
      (asm-insn 'addi 'x26 'x31 0)
      (asm-insn 'j (asm-sym rest-build))
      (asm-label rest-gc-slow))
     gc-seq
     (list
      (asm-insn 'j (asm-sym dispatch-start))
      (asm-label rest-build)
      (asm-insn 'addi 'x7 'x5 -1)
      (asm-insn 'li 'x29 24)
      (asm-insn 'mul 'x7 'x7 'x29)
      (asm-insn 'add 'x7 'x3 'x7)
      (asm-insn 'la 'x3 (asm-sym arg-table-label))
      (asm-insn 'li 'x29
                (+ scheme-app-args-entries-off
                   (* scheme-app-args-entry-size (sub1 nargs))))
      (asm-insn 'add 'x3 'x3 'x29)
      (asm-insn 'li 'x4 scheme-null-immediate)
      (asm-insn 'li 'x31 scheme-pair-header-word)
      (asm-label rest-build-loop)
      (asm-insn 'ld 'x29 'x3 0)
      (asm-insn 'add 'x29 abi-sfp 'x29)
      (asm-insn 'ld 'x29 'x29 0)
      (asm-insn 'sd 'x31 'x7 0)
      (asm-insn 'sd 'x29 'x7 8)
      (asm-insn 'sd 'x4 'x7 16)
      (asm-insn 'addi 'x4 'x7 0)
      (asm-insn 'addi 'x7 'x7 -24)
      (asm-insn 'addi 'x3 'x3 (- scheme-app-args-entry-size))
      (asm-insn 'addi 'x5 'x5 -1)
      (asm-insn 'bne 'x5 'x0 (asm-sym rest-build-loop))
      (asm-insn 'j (asm-sym rest-ready))
      (asm-label rest-no-alloc)
      (asm-insn 'li 'x4 scheme-null-immediate)
      (asm-label rest-ready))
     ;; reload callee frame size and stage required args above both frames
     (list (asm-insn 'ld 'x3 'x2 scheme-cd-frame-size-off))
     (temp-setup 'rest)
     (list
      (asm-insn 'ld 'x6 'x2 scheme-cd-required-arity-off)
      (asm-insn 'la 'x5 (asm-sym arg-table-label))
      (asm-insn 'addi 'x5 'x5 scheme-app-args-entries-off)
      (asm-insn 'li 'x30 0)
      (asm-label rest-stage-loop)
      (asm-insn 'beq 'x6 'x0 (asm-sym rest-stage-done))
      (asm-insn 'ld 'x31 'x5 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'ld 'x29 'x31 0)
      (asm-insn 'add 'x31 'x7 'x30)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'addi 'x5 'x5 scheme-app-args-entry-size)
      (asm-insn 'addi 'x30 'x30 8)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'j (asm-sym rest-stage-loop))
      (asm-label rest-stage-done))
     ;; copy staged required args into param slots; then store rest head
     (list
      (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x3 'x2 'x3)
      (asm-insn 'addi 'x3 'x3 scheme-fl-params-off)
      (asm-insn 'ld 'x6 'x2 scheme-cd-required-arity-off)
      (asm-insn 'addi 'x30 'x7 0)
      (asm-label rest-copy-loop)
      (asm-insn 'beq 'x6 'x0 (asm-sym rest-copy-done))
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'ld 'x29 'x30 0)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x30 'x30 8)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'j (asm-sym rest-copy-loop))
      (asm-label rest-copy-done)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'sd 'x4 'x31 0)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size))
     (env-copy-and-jump rest-env-loop rest-env-done)))

  (append
   (list (asm-label dispatch-start)
         (asm-insn 'li 'x6 nargs))
   (app-dispatch-insns layout prefix rator fixed-label rest-label)
   fixed-path
   rest-path))

;; ---------------------------------------------------------------------------
;; dynamic tailcall with argument list (`apply` in tail position)
;;
;; `tailcall-app-list` validates/counts the proper list, dispatches the closure
;; exactly like `app-list`, and reuses the current scheme frame.  Fixed-arity
;; callees copy every list element into param slots; rest-arity callees copy
;; `required` elements and store the remaining list tail into the rest slot
;; (no allocation/GC on either path).  The list pointer stays in a register
;; while caller frame slots are overwritten.

(define (emit-tailcall-app-list fun layout instr)
  (define args (core-instr-args instr))
  (define rator (car args))
  (define list-op (cadr args))
  (define ret-label (last args))
  (unless (core-operand-slot? rator)
    (errorf 'emit "scheme tailcall-app-list rator must be a frame slot: ~a"
            rator))
  (unless (core-operand-slot? list-op)
    (errorf 'emit "scheme tailcall-app-list args list must be a frame slot: ~a"
            list-op))
  (define prefix (qualify fun (list 'tailapplist ret-label)))
  (define count-loop (qualify fun (list 'tailapplist-count-loop ret-label)))
  (define count-done (qualify fun (list 'tailapplist-count-done ret-label)))
  (define fixed-label (qualify fun (list 'tailapplist-fixed ret-label)))
  (define rest-label (qualify fun (list 'tailapplist-rest ret-label)))
  (define fixed-loop (qualify fun (list 'tailapplist-fixed-loop ret-label)))
  (define fixed-done (qualify fun (list 'tailapplist-fixed-done ret-label)))
  (define rest-loop (qualify fun (list 'tailapplist-rest-loop ret-label)))
  (define rest-done (qualify fun (list 'tailapplist-rest-done ret-label)))
  (define fixed-env-loop (qualify fun (list 'tailapplist-env-loop ret-label 'fixed)))
  (define fixed-env-done (qualify fun (list 'tailapplist-env-done ret-label 'fixed)))
  (define rest-env-loop (qualify fun (list 'tailapplist-env-loop ret-label 'rest)))
  (define rest-env-done (qualify fun (list 'tailapplist-env-done ret-label 'rest)))

  (define (env-copy-and-jump env-loop env-done)
    (append
     (list
      (asm-insn 'addi 'x29 'x1 scheme-closure-free-off)
      (asm-insn 'ld 'x6 'x2 scheme-cd-n-env-off)
      (asm-insn 'beq 'x6 'x0 (asm-sym env-done))
      (asm-label env-loop)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'ld 'x4 'x29 0)
      (asm-insn 'sd 'x4 'x31 0)
      (asm-insn 'addi 'x29 'x29 8)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'bne 'x6 'x0 (asm-sym env-loop))
      (asm-label env-done)
      (asm-insn 'ld 'x1 'x2 scheme-cd-entry-off)
      (asm-insn 'add 'x1 'x2 'x1)
      (asm-insn 'jalr 'x0 'x1 0))))

  (define count-insns
    (append
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'li 'x6 0)
      (asm-label count-loop)
      (asm-insn 'li 'x7 scheme-null-immediate)
      (asm-insn 'beq 'x5 'x7 (asm-sym count-done))
      (asm-insn 'andi 'x29 'x5 7)
      (asm-insn 'bne 'x29 'x0 (asm-sym scheme-trap-label))
      (asm-insn 'ld 'x29 'x5 0)
      (asm-insn 'srli 'x29 'x29 16)
      (asm-insn 'li 'x31 #xffffff)
      (asm-insn 'and 'x29 'x29 'x31)
      (asm-insn 'li 'x31 scheme-type-pair)
      (asm-insn 'bne 'x29 'x31 (asm-sym scheme-trap-label))
      (asm-insn 'ld 'x5 'x5 16)
      (asm-insn 'addi 'x6 'x6 1)
      (asm-insn 'j (asm-sym count-loop))
      (asm-label count-done))))

  (define (frame-check)
    (list (asm-insn 'add 'x31 abi-sfp 'x3)
          (asm-insn 'bltu abi-slim 'x31 (asm-sym scheme-stack-fault-label))))

  (define fixed-path
    (append
     (list (asm-label fixed-label))
     (frame-check)
     (list
      (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x3 'x2 'x3)
      (asm-insn 'addi 'x3 'x3 scheme-fl-params-off))
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'beq 'x6 'x0 (asm-sym fixed-done))
      (asm-label fixed-loop)
      (asm-insn 'ld 'x29 'x5 8)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'ld 'x5 'x5 16)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x6 'x6 -1)
      (asm-insn 'bne 'x6 'x0 (asm-sym fixed-loop))
      (asm-label fixed-done))
     (env-copy-and-jump fixed-env-loop fixed-env-done)))

  (define rest-path
    (append
     (list (asm-label rest-label))
     (frame-check)
     (list (asm-insn 'ld 'x4 'x2 scheme-cd-required-arity-off))
     (move-operand-to-reg layout list-op 'x5)
     (list
      (asm-insn 'ld 'x3 'x2 scheme-cd-frame-layout-off)
      (asm-insn 'add 'x3 'x2 'x3)
      (asm-insn 'addi 'x3 'x3 scheme-fl-params-off)
      (asm-insn 'beq 'x4 'x0 (asm-sym rest-done))
      (asm-label rest-loop)
      (asm-insn 'ld 'x29 'x5 8)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'sd 'x29 'x31 0)
      (asm-insn 'ld 'x5 'x5 16)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size)
      (asm-insn 'addi 'x4 'x4 -1)
      (asm-insn 'bne 'x4 'x0 (asm-sym rest-loop))
      (asm-label rest-done)
      (asm-insn 'ld 'x31 'x3 0)
      (asm-insn 'add 'x31 abi-sfp 'x31)
      (asm-insn 'sd 'x5 'x31 0)
      (asm-insn 'addi 'x3 'x3 scheme-fl-param-entry-size))
     (env-copy-and-jump rest-env-loop rest-env-done)))

  (append count-insns
          (app-dispatch-insns layout prefix rator fixed-label rest-label)
          fixed-path
          rest-path))
