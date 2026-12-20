#lang racket/base

;; Emitter for calls, tailcalls, and returns.

(provide emit-call
         emit-tailcall
         emit-call-ptr
         emit-tailcall-ptr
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
(define (emit-overflow-prologue ur-insns segment-size header-size)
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
   (append
    (list (asm-insn 'la 'x31 (asm-sym 'underflow_entry))
          (asm-insn 'sd 'x31 'x30 0)
          (asm-insn 'sd abi-zero 'x30 8))
    (if (= header-size 24)
        (list (asm-insn 'sd abi-zero 'x30 16))
        '()))))

;; Scheme stack segments live in the immobile segment arena (the memory
;; variables scheme-seg-ap/scheme-seg-lim), not in the heap semispace that
;; occupies x25/x26.
(define (emit-scheme-overflow-prologue ur-insns segment-size header-size)
  (append
   (list
    (asm-insn 'la 'x29 (asm-sym 'scheme-seg-ap))
    (asm-insn 'ld 'x30 'x29 0)          ; old arena ap
    (asm-insn 'li 'x31 segment-size)
    (asm-insn 'add 'x31 'x30 'x31)      ; new arena ap
    (asm-insn 'la 'x29 (asm-sym 'scheme-seg-lim))
    (asm-insn 'ld 'x29 'x29 0)
    (asm-insn 'bltu 'x29 'x31 (asm-sym 'stack-fault))
    (asm-insn 'la 'x29 (asm-sym 'scheme-seg-ap))
    (asm-insn 'sd 'x31 'x29 0)
    (asm-insn 'addi 'x30 'x30 64)       ; new frame base
    (asm-insn 'sd abi-seg 'x30 -64)     ; link = parent seg
    (asm-insn 'li 'x31 segment-size)
    (asm-insn 'sd 'x31 'x30 -48)        ; segment limit
    (asm-insn 'sd abi-zero 'x30 -32))   ; flags
   ur-insns
   (append
    (list (asm-insn 'la 'x31 (asm-sym 'underflow_entry))
          (asm-insn 'sd 'x31 'x30 0)
          (asm-insn 'sd abi-zero 'x30 8))
    (if (= header-size 24)
        (list (asm-insn 'sd abi-zero 'x30 16))
        '()))))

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
  (define header-size (frame-layout-header callee-layout))
  (define scheme-fixed? (= header-size 16))
  (define slow-label (list (core-fun-label fun) 'overflow ret-label))

  (define fast-base (address+ 'x30 abi-sfp self-size))
  (define stack-check
    (append fast-base
            (list (asm-insn 'li 'x31 callee-size)
                  (asm-insn 'add 'x31 'x30 'x31)
                  (asm-insn 'bltu abi-slim 'x31
                            (asm-sym (if scheme-fixed? 'stack-fault slow-label))))))
  (define fast-header
    (if (= header-size 16)
        ;; Scheme 2-word header: SFP[0]=return address, SFP[1]=parent offset.
        (list (asm-insn 'la 'x31 (asm-sym ret-address))
              (asm-insn 'sd 'x31 'x30 0)
              (asm-insn 'sub 'x31 abi-sfp abi-seg)
              (asm-insn 'sd 'x31 'x30 8))
        ;; rt 3-word raw header: SFP[1]=no-scan marker, SFP[2]=parent offset.
        (list (asm-insn 'la 'x31 (asm-sym ret-address))
              (asm-insn 'sd 'x31 'x30 0)
              (asm-insn 'sd abi-zero 'x30 8)
              (asm-insn 'sub 'x31 abi-sfp abi-seg)
              (asm-insn 'sd 'x31 'x30 16))))
  (define arg-insns
    (emit-arg-copies layout callee callee-layout rands 'x30 code-label))

  (define slow-ur
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 -24)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 -16)))
  (define segment-size (overflow-segment-size callee-size))
  (define slow-seq
    (append (if (= header-size 16)
                (emit-scheme-overflow-prologue slow-ur segment-size header-size)
                (emit-overflow-prologue slow-ur segment-size header-size))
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

  (if scheme-fixed?
      ;; Fixed single Scheme stack: no segment allocation or underflow path.
      (append stack-check
              fast-header
              arg-insns
              (list (asm-insn 'addi abi-sfp 'x30 0)
                    (asm-insn 'j (asm-sym code-label))
                    (asm-label ret-address))
              ret-insns)
      (append stack-check
              fast-header
              arg-insns
              (list (asm-insn 'addi abi-sfp 'x30 0)
                    (asm-insn 'j (asm-sym code-label))
                    (asm-label slow-label))
              slow-seq
              (list (asm-label ret-address))
              ret-insns)))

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
     (define caller-header (frame-layout-header layout))
     (define callee-header (frame-layout-header callee-layout))
     (define scheme-fixed? (and (= caller-header 16) (= callee-header 16)))
     (define stack-check
       (list (asm-insn 'li 'x31 callee-size)
             (asm-insn 'add 'x31 abi-sfp 'x31)
             (asm-insn 'bltu abi-slim 'x31
                       (asm-sym (if scheme-fixed? 'stack-fault slow-label)))))
     (define fast
       (append
        (if (= caller-header 16)
            '() ; scheme tailcall keeps SFP[0] and SFP[1] unchanged
            (list (asm-insn 'sd abi-zero abi-sfp 8))) ; rt no-scan marker
        (emit-arg-copies layout callee callee-layout rands abi-sfp code-label)
        (list (asm-insn 'j (asm-sym code-label)))))
     (define parent-offset (- caller-header 8))
     (define slow-ur
       (list (asm-insn 'ld 'x31 abi-sfp 0)
             (asm-insn 'sd 'x31 'x30 -24)
             (asm-insn 'ld 'x31 abi-sfp parent-offset)
             (asm-insn 'sd 'x31 'x30 -16)))
     (define segment-size (overflow-segment-size callee-size))
     (define slow
       (append (if (= callee-header 16)
                   (emit-scheme-overflow-prologue slow-ur segment-size callee-header)
                   (emit-overflow-prologue slow-ur segment-size callee-header))
               (emit-arg-copies layout callee callee-layout rands 'x30 code-label)
               (emit-overflow-finish code-label segment-size)))
     (values
      (if scheme-fixed?
          (append stack-check fast)
          (append stack-check fast (list (asm-label slow-label)) slow))
      (add1 tid))]
    [(and (not aggregate-param?)
          (= (frame-layout-header layout) 16)
          (= (frame-layout-header callee-layout) 16))
     ;; Scheme static tailcall with overlapping source/destination slots:
     ;; stage arguments above both frames, then copy into callee param slots
     ;; and jump with SFP/header unchanged.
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
             (asm-insn 'bltu abi-slim 'x31 (asm-sym 'stack-fault)))
       stage
       copy
       (list (asm-insn 'j (asm-sym code-label))))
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
              (return-seq (frame-layout-header layout)))
      (add1 tid))]))

;; ---------------------------------------------------------------------------
;; return

(define (return-seq [header-size 24])
  (define parent-offset (if (= header-size 16) 8 16))
  (list (asm-insn 'ld 'x30 abi-sfp 0)
        (asm-insn 'ld 'x31 abi-sfp parent-offset)
        (asm-insn 'add abi-sfp abi-seg 'x31)
        (asm-insn 'jalr 'x0 'x30 0)))

(define (emit-ret fun layout value)
  (define t (core-fun-ret fun))
  (define header-size (frame-layout-header layout))
  (cond
    [(not value) (return-seq header-size)]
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
     (append pre (return-seq header-size))]))

;; ---------------------------------------------------------------------------
;; indirect calls through runtime function-pointer descriptors
;;
;; Descriptor layout (emitted in data):
;;   +0   entry code address
;;   +8   frame-size
;;   +16  abi param offset 0
;;   +24  abi param offset 1 ...
;; The static sig list mirrors these ABI params: (raw width) or (agg bytes).

(define (move-value-to-reg x scratch who)
  (cond
    [(core-operand-preg? x)
     (define p (core-operand-preg-name x))
     (if (eq? p scratch) '() (list (asm-insn 'addi scratch p 0)))]
    [(or (core-operand-imm? x) (core-operand-global? x)
         (core-operand-code? x))
     (define-values (ins r) (value->reg x scratch))
     (if (eq? r scratch) ins
         (append ins (list (asm-insn 'addi scratch r 0))))]
    [else (errorf who "bad value operand ~a" x)]))

(define (desc-load-ins dst desc off)
  (if (fits12? off)
      (list (asm-insn 'ld dst desc off))
      (append (address+ dst desc off)
              (list (asm-insn 'ld dst dst 0)))))

(define (raw-width->bnum w)
  (case w
    [(1) (make-bnum 8 #f)]
    [(2) (make-bnum 16 #f)]
    [(4) (make-bnum 32 #f)]
    [(8) (make-bnum 64 #f)]
    [else (errorf 'emit "bad raw call-ptr width ~a" w)]))

(define (raw-width->store w)
  (case w
    [(1) 'sb] [(2) 'sh] [(4) 'sw] [(8) 'sd]
    [else (errorf 'emit "bad raw call-ptr width ~a" w)]))

(define (emit-dynamic-arg-copies layout sig rands base desc)
  (unless (= (length sig) (length rands))
    (errorf 'emit "call-ptr sig/args mismatch"))
  (append*
   (for/list ([shape (in-list sig)]
              [rand (in-list rands)]
              [i (in-naturals)])
     (define off-ins (desc-load-ins 'x3 desc (+ 16 (* 8 i))))
     (case (car shape)
       [(raw)
        (define w (cadr shape))
        (define t (raw-width->bnum w))
        (define-values (pre r) (operand->reg layout t rand 'x29))
        (append off-ins pre
                (list (asm-insn 'add 'x2 base 'x3)
                      (asm-insn (raw-width->store w) r 'x2 0)))]
       [(agg)
        (define size (cadr shape))
        (define src-pre
          (cond
            [(core-operand-preg? rand)
             (define p (core-operand-preg-name rand))
             (if (eq? p 'x29) '()
                 (list (asm-insn 'addi 'x29 p 0)))]
            [(core-operand-slot? rand)
             ;; A spilled pointer operand keeps the address in its slot.
             (emit-load* layout addr-type (core-p 'x29) rand (core-i 0))]
            [else
             (define-values (ins r) (value->reg rand 'x29))
             (if (eq? r 'x29) ins
                 (append ins (list (asm-insn 'addi 'x29 r 0))))]))
        (append
         off-ins src-pre
         (list (asm-insn 'add 'x2 base 'x3))
         (append*
          (for/list ([_ (in-range size)])
            (list (asm-insn 'lbu 'x31 'x29 0)
                  (asm-insn 'sb 'x31 'x2 0)
                  (asm-insn 'addi 'x29 'x29 1)
                  (asm-insn 'addi 'x2 'x2 1)))))]
       [else (errorf 'emit "bad call-ptr sig shape ~a" shape)]))))

(define (emit-call-ptr-dst fun layout dst)
  (cond
    [(not dst) '()]
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (if (eq? d abi-rv) '() (list (asm-insn 'addi d abi-rv 0)))]
    [(core-operand-slot? dst)
     (define id (core-operand-slot-id dst))
     (define t (slot-type! fun id))
     (emit-store* layout t (core-s id) (core-i 0) (core-p abi-rv))]
    [else (errorf 'emit "bad call-ptr dst: ~a" dst)]))

(define (emit-call-ptr fun layout instr)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define target (cadr args))
  (define sig (caddr args))
  (define ret-label (last args))
  (define rands (drop-right (cdddr args) 1))
  (define self-size (frame-layout-size layout))
  (define ret-address (qualify fun ret-label))
  (define slow-label (list 'callptr-overflow ret-address))
  (define seg-max-label (list 'callptr-segmax ret-address))
  (define seg-cont-label (list 'callptr-segcont ret-address))
  (define target-pre (move-value-to-reg target 'x1 'call-ptr))
  (define callee-size-load (list (asm-insn 'ld 'x2 'x1 8)))
  (define fast-base (address+ 'x30 abi-sfp self-size))
  (define stack-check
    (append fast-base
            (list (asm-insn 'add 'x3 'x30 'x2)
                  (asm-insn 'bltu abi-slim 'x3 (asm-sym slow-label)))))
  (define fast-header
    (list (asm-insn 'la 'x31 (asm-sym ret-address))
          (asm-insn 'sd 'x31 'x30 0)
          (asm-insn 'sd abi-zero 'x30 8)
          (asm-insn 'sub 'x31 abi-sfp abi-seg)
          (asm-insn 'sd 'x31 'x30 16)))
  (define arg-insns
    (emit-dynamic-arg-copies layout sig rands 'x30 'x1))
  (define fast-finish
    (list (asm-insn 'addi abi-sfp 'x30 0)
          (asm-insn 'ld 'x31 'x1 0)
          (asm-insn 'add 'x31 'x1 'x31)
          (asm-insn 'jalr 'x0 'x31 0)))
  (define slow-seq
    (append
     (list
      (asm-insn 'addi 'x4 'x2 64)
      (asm-insn 'addi 'x4 'x4 15)
      (asm-insn 'andi 'x4 'x4 -16)
      (asm-insn 'li 'x3 4096)
      (asm-insn 'bltu 'x4 'x3 (asm-sym seg-max-label))
      (asm-insn 'j (asm-sym seg-cont-label))
      (asm-label seg-max-label)
      (asm-insn 'addi 'x4 'x3 0)
      (asm-label seg-cont-label)
      (asm-insn 'add 'x3 abi-seg-ap 'x4)
      (asm-insn 'bltu abi-seg-lim 'x3 (asm-sym 'stack-fault))
      (asm-insn 'addi 'x30 abi-seg-ap 64)
      (asm-insn 'addi abi-seg-ap 'x3 0)
      (asm-insn 'sd abi-seg 'x30 -64)
      (asm-insn 'sd 'x4 'x30 -48)
      (asm-insn 'sd abi-zero 'x30 -32)
      (asm-insn 'la 'x31 (asm-sym ret-address))
      (asm-insn 'sd 'x31 'x30 -24)
      (asm-insn 'sub 'x31 abi-sfp abi-seg)
      (asm-insn 'sd 'x31 'x30 -16)
      (asm-insn 'la 'x31 (asm-sym 'underflow_entry))
      (asm-insn 'sd 'x31 'x30 0)
      (asm-insn 'sd abi-zero 'x30 8)
      (asm-insn 'sd abi-zero 'x30 16))
     (emit-dynamic-arg-copies layout sig rands 'x30 'x1)
     (list
      (asm-insn 'addi abi-seg 'x30 -64)
      (asm-insn 'add 'x3 'x30 'x4)
      (asm-insn 'addi abi-slim 'x3 -64)
      (asm-insn 'addi abi-sfp 'x30 0)
      (asm-insn 'ld 'x31 'x1 0)
      (asm-insn 'add 'x31 'x1 'x31)
      (asm-insn 'jalr 'x0 'x31 0))))
  (append target-pre callee-size-load
          stack-check fast-header arg-insns fast-finish
          (list (asm-label slow-label))
          slow-seq
          (list (asm-label ret-address))
          (emit-call-ptr-dst fun layout dst)))

(define (emit-tailcall-ptr fun layout instr tid)
  (define args (core-instr-args instr))
  (define target (car args))
  (define sig (cadr args))
  (define rands (cddr args))
  (define ret-label (list 'callptr-tailret (core-fun-label fun) tid))
  (define call-instr
    (apply core-instr
           (append (list 'call-ptr (core-instr-src instr) #f target sig)
                   rands
                   (list ret-label))))
  (values
   (append (emit-call-ptr fun layout call-instr)
           (return-seq (frame-layout-header layout)))
   (add1 tid)))

