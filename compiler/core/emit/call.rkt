#lang racket/base

;; Emitter for calls, tailcalls, and returns.

(provide emit-call
         emit-tailcall
         emit-ret)

(require racket/list
         "memory.rkt"
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt")

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (overflow-segment-size callee-size)
  (max 4096 (align-up (+ 64 callee-size) 16)))

(define (emit-aggregate-arg-copy layout rand base off size who)
  ;; `rand` is an address value pointing at the caller aggregate storage.
  ;; Copy bytes into the callee param slot without mutating live arg registers.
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

;; Allocate a fresh segment from the runtime stack-segment arena (seg-ap/lim),
;; write the 64-byte segment header and the first frame header
;; (SFP[0]=underflow_entry, SFP[1]=0 no-scan marker, SFP[2]=0).  On entry,
;; x30 is not yet defined;
;; on return x30 = new frame base and x23/x24 still describe the old segment.
;; `ur-insns` fills the underflow record at -24(x30) / -16(x30).
(define (emit-overflow-prologue ur-insns segment-size)
  (append
   (list (asm-insn 'li 'x31 segment-size)
         (asm-insn 'add 'x29 abi-seg-ap 'x31)
         (asm-insn 'bltu abi-seg-lim 'x29 (asm-sym 'stack-fault))
         (asm-insn 'addi 'x30 abi-seg-ap 64)
         (asm-insn 'addi abi-seg-ap 'x29 0)
         (asm-insn 'sd abi-seg 'x30 -64)      ; link = parent seg
         (asm-insn 'li 'x31 segment-size)
         (asm-insn 'sd 'x31 'x30 -48)         ; limit
         (asm-insn 'sd abi-zero 'x30 -32))    ; flags
   ur-insns
   (list (asm-insn 'la 'x31 (asm-sym 'underflow_entry))
         (asm-insn 'sd 'x31 'x30 0)
         (asm-insn 'sd abi-zero 'x30 8)
         (asm-insn 'sd abi-zero 'x30 16))))

(define (emit-overflow-finish callee-label segment-size)
  (list (asm-insn 'addi abi-seg 'x30 -64)
        (asm-insn 'li 'x31 (- segment-size 64))
        (asm-insn 'add abi-slim 'x30 'x31)
        (asm-insn 'addi abi-sfp 'x30 0)
        (asm-insn 'j (asm-sym callee-label))))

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
  (define self-size (frame-layout-size layout))
  (define callee-size (frame-layout-size callee-layout))
  (define ret-address (qualify fun ret-label))
  (define slow-label (list (core-fun-label fun) 'overflow ret-label))

  (define fast-base (address+ 'x30 abi-sfp self-size))
  (define stack-check
    (append fast-base
            (list (asm-insn 'li 'x31 callee-size)
                  (asm-insn 'add 'x31 'x30 'x31)
                  (asm-insn 'bltu abi-slim 'x31 (asm-sym slow-label)))))
  (define fast-header
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 0)
          ;; SFP[1]: rt frame no-scan/reserved marker.  rt has no GC and does
          ;; not emit per-frame layout data.
          (asm-insn 'sd abi-zero 'x30 8)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 16)))
  (define arg-insns
    (emit-arg-copies layout callee callee-layout rands 'x30 code-label))

  (define slow-ur
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 -24)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 -16)))
  (define segment-size (overflow-segment-size callee-size))
  (define slow-seq
    (append (emit-overflow-prologue slow-ur segment-size)
            arg-insns
            (emit-overflow-finish code-label segment-size)))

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
                (asm-label slow-label))
          slow-seq
          (list (asm-label ret-address))
          ret-insns))

;; ---------------------------------------------------------------------------
;; tailcall
;;
;; Tailcall reuses the current frame in place: SFP[0] (return address) and
;; SFP[2] (parent offset) stay unchanged, SFP[1] is the rt no-scan marker, and
;; arguments are copied into the target parameter slots
;; relative to the current sfp.  If a source argument slot overlaps a target
;; parameter slot in a non-trivial way, emit falls back to an ordinary call
;; followed by return; that path is still semantically a tail call but uses a
;; fresh frame.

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
  (define slow-label (list (core-fun-label fun) 'tail-overflow tid))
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
             (asm-insn 'bltu abi-slim 'x31 (asm-sym slow-label))))
     (define fast
       (append
        (list (asm-insn 'sd abi-zero abi-sfp 8)) ; no-scan marker
        (emit-arg-copies layout callee callee-layout rands abi-sfp code-label)
        (list (asm-insn 'j (asm-sym code-label)))))
     (define slow-ur
       (list (asm-insn 'ld 'x31 abi-sfp 0)
             (asm-insn 'sd 'x31 'x30 -24)
             (asm-insn 'ld 'x31 abi-sfp 16)
             (asm-insn 'sd 'x31 'x30 -16)))
     (define segment-size (overflow-segment-size callee-size))
     (define slow
       (append (emit-overflow-prologue slow-ur segment-size)
               (emit-arg-copies layout callee callee-layout rands 'x30 code-label)
               (emit-overflow-finish code-label segment-size)))
     (values
     (append stack-check fast (list (asm-label slow-label)) slow)
     (add1 tid))]
    [else
     ;; Overlapping argument slots: use a normal call + return.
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
;; return

(define (return-seq)
  (list (asm-insn 'ld 'x30 abi-sfp 0)
        (asm-insn 'ld 'x31 abi-sfp 16)
        (asm-insn 'add abi-sfp abi-seg 'x31)
        (asm-insn 'jalr 'x0 'x30 0)))

(define (emit-ret fun layout value)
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

