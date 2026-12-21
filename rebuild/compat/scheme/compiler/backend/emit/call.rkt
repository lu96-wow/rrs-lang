#lang racket/base

;; Scheme emit handlers for direct calls, tailcalls, and returns.
;;
;; Scheme has its own call ABI, distinct from rt:
;;   - 16-byte (2-word) frame header: SFP[0]=return address, SFP[1]=parent offset;
;;   - one fixed single Scheme stack (no rt segmented-stack underflow path);
;;   - dynamic closure calls use scheme `app`/`app-list`, not rt function-pointer
;;     descriptors (`call-ptr`/`tailcall-ptr` are rt-only ops and are intentionally
;;     absent from the scheme backend profile).
;;
;; Direct calls are only to statically known Scheme code labels (`call`/`tailcall`);
;; runtime helpers are reached through explicit `boundary-call` instructions.

(provide emit-call
         emit-tailcall
         emit-ret)

(require racket/list
         "../../../../rt/compiler/core/emit/memory.rkt"
         "../../../../rt/compiler/core/ir.rkt"
         "../../../../rt/compiler/core/asm.rkt"
         "../../../../rt/compiler/core/frame.rkt"
         "../../../../rt/compiler/core/registers.rkt"
         "../../../../rt/compiler/core/types.rkt"
         "../../meta.rkt")

(define (emit-aggregate-arg-copy layout rand base off size who)
  (define-values (pre r0) (operand->reg layout 'addr rand 'x29))
  (define pre*
    (if (eq? r0 'x29)
        pre
        (append pre (list (asm-insn 'addi 'x29 r0 0)))))
  (define dest-setup (address+ 'x31 base off))
  (append
   pre* dest-setup
   (append*
    (for/list ([_ (in-range size)])
      (list (asm-insn 'lbu 'x5 'x29 0)
            (asm-insn 'sb 'x5 'x31 0)
            (asm-insn 'addi 'x29 'x29 1)
            (asm-insn 'addi 'x31 'x31 1))))))

(define (emit-arg-copies layout callee callee-layout rands base who)
  (define params (core-fun-params callee))
  (unless (= (length rands) (length params))
    (errorf who "~a arguments for ~a parameters"
            (length rands) (length params)))
  (append*
   (for/list ([rand (in-list rands)]
              [p (in-list params)]
              [i (in-naturals)])
     (define pslot (core-fun-slot-by-id callee (core-param-slot p)))
     (unless pslot
       (errorf who "callee ~a parameter slot missing" (core-fun-label callee)))
     (define ptype (core-slot-type pslot))
     (define off (or (frame-layout-param-offset callee-layout i)
                     (errorf who "callee ~a has no param offset ~a"
                             (core-fun-label callee) i)))
     (cond
       [(type-aggregate? ptype)
        (emit-aggregate-arg-copy layout rand base off (type-size ptype) who)]
       [else
        (define-values (pre r)
          (operand->reg layout ptype rand 'x29))
        (define m (store-mnemonic ptype))
        (append pre
                (if (fits12? off)
                    (list (asm-insn m r base off))
                    (append (address+ 'x31 base off)
                            (list (asm-insn m r 'x31 0)))))]))))

(define (check-scheme-header who label layout)
  (unless (= (frame-layout-header layout) 16)
    (errorf who "~a target ~a has non-scheme frame header ~a"
            who label (frame-layout-header layout))))

(define (emit-call fun layout globals code-info instr)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define code (cadr args))
  (define ret-label (last args))
  (define rands (drop-right (cddr args) 1))
  (define code-label (core-operand-code-label code))
  (define info (hash-ref code-info code-label #f))
  (unless info (errorf 'emit "call to unknown code ~a" code-label))
  (define callee (car info))
  (define callee-layout (cdr info))
  (check-scheme-header 'emit-call code-label callee-layout)
  (define self-size (frame-layout-size layout))
  (define callee-size (frame-layout-size callee-layout))
  (define ret-address (qualify fun ret-label))

  (define fast-base (address+ 'x30 abi-sfp self-size))
  (define stack-check
    (append fast-base
            (list (asm-insn 'li 'x31 callee-size)
                  (asm-insn 'add 'x31 'x30 'x31)
                  (asm-insn 'bltu abi-slim 'x31
                            (asm-sym scheme-stack-fault-label)))))
  (define fast-header
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 0)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 8)))
  (define arg-insns
    (emit-arg-copies layout callee callee-layout rands 'x30 code-label))

  (define ret-insns
    (cond
      [(not dst) '()]
      [(core-operand-preg? dst)
       (define d (core-operand-preg-name dst))
       (if (eq? d abi-rv) '() (list (asm-insn 'addi d abi-rv 0)))]
      [(core-operand-slot? dst)
       (define id (core-operand-slot-id dst))
       (define t (slot-type! fun id))
       (emit-store* layout t (core-s id) (core-i 0) (core-p abi-rv))]
      [else (errorf 'emit "bad call dst: ~a" dst)]))

  (append stack-check
          fast-header
          arg-insns
          (list (asm-insn 'addi abi-sfp 'x30 0)
                (asm-insn 'j (asm-sym code-label))
                (asm-label ret-address))
          ret-insns))

;; ---------------------------------------------------------------------------
;; tailcall

(define (tailcall-overlap-safe? fun layout callee callee-layout rands)
  (define params (core-fun-params callee))
  (unless (= (length rands) (length params))
    (errorf 'emit "tailcall: ~a arguments for ~a parameters"
            (length rands) (length params)))
  (define dests
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define pslot (core-fun-slot-by-id callee (core-param-slot p)))
      (unless pslot
        (errorf 'emit "tailcall callee ~a parameter slot missing"
                (core-fun-label callee)))
      (define ptype (core-slot-type pslot))
      (define off (or (frame-layout-param-offset callee-layout i)
                      (errorf 'emit "tailcall callee ~a has no param offset ~a"
                              (core-fun-label callee) i)))
      (list i off (type-size ptype))))
  (for/and ([rand (in-list rands)] [i (in-naturals)])
    (cond
      [(not (core-operand-slot? rand)) #t]
      [else
       (define sid (core-operand-slot-id rand))
       (define so (or (frame-layout-slot-offset layout sid)
                      (errorf 'emit "tailcall source slot ~a has no offset" sid)))
       (define sw (type-size (slot-type! fun sid)))
       (for/and ([d (in-list dests)])
         (define-values (j do dw) (values (car d) (cadr d) (caddr d)))
         (define overlaps?
           (and (< so (+ do dw))
                (< do (+ so sw))))
         (or (not overlaps?)
             (and (= i j) (= so do) (= sw dw))))])))

(define (emit-tailcall fun layout globals code-info instr tid)
  (define args (core-instr-args instr))
  (define code (car args))
  (define rands (cdr args))
  (define code-label (core-operand-code-label code))
  (define info (hash-ref code-info code-label #f))
  (unless info (errorf 'emit "tailcall to unknown code ~a" code-label))
  (define callee (car info))
  (define callee-layout (cdr info))
  (check-scheme-header 'emit-tailcall code-label callee-layout)
  (check-scheme-header 'emit-tailcall (core-fun-label fun) layout)
  (define aggregate-param?
    (for/or ([p (in-list (core-fun-params callee))])
      (define sl (core-fun-slot-by-id callee (core-param-slot p)))
      (and sl (type-aggregate? (core-slot-type sl)))))
  (cond
    [(and (not aggregate-param?)
          (tailcall-overlap-safe? fun layout callee callee-layout rands))
     (define callee-size (frame-layout-size callee-layout))
     (define stack-check
       (list (asm-insn 'li 'x31 callee-size)
             (asm-insn 'add 'x31 abi-sfp 'x31)
             (asm-insn 'bltu abi-slim 'x31
                       (asm-sym scheme-stack-fault-label))))
     ;; Scheme tailcall keeps the current 2-word header unchanged (SFP[0]
     ;; return address and SFP[1] parent offset).
     (define fast
       (append
        (emit-arg-copies layout callee callee-layout rands abi-sfp code-label)
        (list (asm-insn 'j (asm-sym code-label)))))
     (values (append stack-check fast) (add1 tid))]
    [(not aggregate-param?)
     ;; Overlapping source/destination slots: stage arguments above both frames,
     ;; then copy into callee param slots and jump with SFP/header unchanged.
     (define self-size (frame-layout-size layout))
     (define callee-size (frame-layout-size callee-layout))
     (define temp-off (max self-size callee-size))
     (define temp-end (+ temp-off (* 8 (length rands))))
     (define (store-x29-at off)
       (append (address+ 'x31 abi-sfp off)
               (list (asm-insn 'sd 'x29 'x31 0))))
     (define (load-x29-at off)
       (append (address+ 'x31 abi-sfp off)
               (list (asm-insn 'ld 'x29 'x31 0))))
     (define (load-rand-to-x29 rand)
       (define-values (pre r) (operand->reg layout 'val rand 'x29))
       (if (eq? r 'x29)
           pre
           (append pre (list (asm-insn 'addi 'x29 r 0)))))
     (define params (core-fun-params callee))
     (define stage
       (append*
        (for/list ([rand (in-list rands)] [i (in-naturals)])
          (append (load-rand-to-x29 rand)
                  (store-x29-at (+ temp-off (* 8 i)))))))
     (define copy
       (append*
        (for/list ([p (in-list params)] [i (in-naturals)])
          (define off
            (or (frame-layout-param-offset callee-layout i)
                (errorf 'emit "tailcall callee ~a has no param offset ~a"
                        (core-fun-label callee) i)))
          (append (load-x29-at (+ temp-off (* 8 i)))
                  (store-x29-at off)))))
     (values
      (append
       (list (asm-insn 'li 'x31 temp-end)
             (asm-insn 'add 'x31 abi-sfp 'x31)
             (asm-insn 'bltu abi-slim 'x31
                       (asm-sym scheme-stack-fault-label)))
       stage
       copy
       (list (asm-insn 'j (asm-sym code-label))))
      (add1 tid))]
    [else
     ;; Aggregate params fall back to an ordinary call + return.
     (define ret-label (list 'tailret tid))
     (define call-instr
       (apply core-instr
              (append (list 'call (core-instr-src instr) #f code)
                      rands
                      (list ret-label))))
     (values
      (append (emit-call fun layout globals code-info call-instr)
              (return-seq))
      (add1 tid))]))

;; ---------------------------------------------------------------------------
;; return (scheme 2-word header: SFP[0]=ret, SFP[1]=parent offset)

(define (return-seq)
  (list (asm-insn 'ld 'x30 abi-sfp 0)
        (asm-insn 'ld 'x31 abi-sfp 8)
        (asm-insn 'add abi-sfp abi-seg 'x31)
        (asm-insn 'jalr 'x0 'x30 0)))

(define (emit-ret fun layout value)
  (check-scheme-header 'emit-ret (core-fun-label fun) layout)
  (define t (core-fun-ret fun))
  (cond
    [(not value) (return-seq)]
    [(and t (or (type-struct? t) (type-array? t)))
     (errorf 'emit "aggregate return must copy to sret before ret")]
    [else
     (define pre
       (cond
         [(core-operand-preg? value)
          (define p (core-operand-preg-name value))
          (if (eq? p abi-rv) '() (list (asm-insn 'addi abi-rv p 0)))]
         [(core-operand-slot? value)
          (emit-load* layout (or t 'val) (core-p abi-rv) value (core-i 0))]
         [(core-operand-imm? value)
          (list (asm-insn 'li abi-rv (core-operand-imm-value value)))]
         [(core-operand-global? value)
          (list (asm-insn 'la abi-rv
                          (asm-sym (core-operand-global-label value))))]
         [(core-operand-code? value)
          (list (asm-insn 'la abi-rv
                          (asm-sym (core-operand-code-label value))))]
         [else (errorf 'emit "bad ret value: ~a" value)]))
     (append pre (return-seq))]))
