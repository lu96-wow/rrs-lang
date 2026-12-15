#lang racket/base

;; Final core IR -> asm s-exp.
;;
;; The emitter resolves slots to frame offsets and expands `call` using the
;; callee's layout.  It does not allocate registers and does not change
;; liveness.  Pseudo instructions (`li`, `la`, `j`) stay in asm for the
;; image/encoder layer.

(provide emit-fun
         emit-module
         emit-module-data)

(require racket/list
         "ir.rkt"
         "asm.rkt"
         "frame.rkt"
         "registers.rkt"
         "types.rkt")

(define (errorf who fmt . args)
  (apply error who fmt args))

(define (fits12? n) (and (exact-integer? n) (<= -2048 n 2047)))

(define (preg! x who)
  (cond
    [(core-operand-preg? x) (core-operand-preg-name x)]
    [else (errorf who "expected preg, got ~a" x)]))

(define (qualify fun label)
  (list (core-fun-label fun) label))

(define (slot-off! layout id)
  (or (frame-layout-slot-offset layout id)
      (errorf 'emit "slot ~a has no frame offset" id)))

(define (slot-type! fun id)
  (define s (core-fun-slot-by-id fun id))
  (unless s (errorf 'emit "unknown slot ~a" id))
  (core-slot-type s))

(define (load-mnemonic t)
  (cond
    [(eq? t 'bool) 'lbu]
    [(type-bnum? t)
     (case (cadr t)
       [(8) (if (caddr t) 'lb 'lbu)]
       [(16) (if (caddr t) 'lh 'lhu)]
       [(32) (if (caddr t) 'lw 'lwu)]
       [(64) 'ld]
       [else (errorf 'emit "bad bnum width in ~s" t)])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (memq t '(addr val))) 'ld]
    [else (errorf 'emit "cannot load type ~s by value" t)]))

(define (store-mnemonic t)
  (cond
    [(eq? t 'bool) 'sb]
    [(type-bnum? t)
     (case (cadr t)
       [(8) 'sb] [(16) 'sh] [(32) 'sw] [(64) 'sd]
       [else (errorf 'emit "bad bnum width in ~s" t)])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (memq t '(addr val))) 'sd]
    [else (errorf 'emit "cannot store type ~s by value" t)]))

;; ---------------------------------------------------------------------------
;; addresses and memory

;; Pick an emitter scratch that does not clobber a value or base register that
;; must survive the large-offset address calculation.
(define (address-scratch-not-in avoid)
  (or (findf (lambda (r) (not (memq r avoid))) '(x31 x30 x29))
      (errorf 'emit "no address scratch register available")))

(define (address+ dst base off)
  (cond
    [(zero? off) (list (asm-insn 'addi dst base 0))]
    [(fits12? off) (list (asm-insn 'addi dst base off))]
    [(not (eq? dst base))
     (list (asm-insn 'li dst off)
           (asm-insn 'add dst base dst))]
    [else
     (define tmp (address-scratch-not-in (list dst base)))
     (list (asm-insn 'li tmp off)
           (asm-insn 'add dst base tmp))]))

;; ---------------------------------------------------------------------------
;; The real memory emitters receive the layout explicitly.

(define (emit-load* layout t dst base off)
  (define m (load-mnemonic t))
  (define d (preg! dst 'load))
  (define insns
    (cond
      [(core-operand-slot? base)
       (define so (slot-off! layout (core-operand-slot-id base)))
       (cond
         [(core-operand-imm? off)
          (define total (+ so (core-operand-imm-value off)))
          (if (fits12? total)
              (list (asm-insn m d abi-sfp total))
              (let ([sc (address-scratch-not-in (list d))])
                (append (address+ sc abi-sfp total)
                        (list (asm-insn m d sc 0)))))]
         [else (errorf 'emit "load offset must be immediate: ~a" off)])]
      [(core-operand-preg? base)
       (define b (core-operand-preg-name base))
       (cond
         [(core-operand-imm? off)
          (define n (core-operand-imm-value off))
          (cond
            [(zero? n) (list (asm-insn m d b 0))]
            [(fits12? n) (list (asm-insn m d b n))]
            [else
             (define sc (address-scratch-not-in (list d b)))
             (append (address+ sc b n)
                     (list (asm-insn m d sc 0)))])]
         [else (errorf 'emit "load offset must be immediate: ~a" off)])]
      [else (errorf 'emit "bad load base: ~a" base)]))
  (if (eq? t 'bool)
      (append insns (list (asm-insn 'andi d d 1)))
      insns))

(define (emit-store* layout t base off src)
  (define m (store-mnemonic t))
  (define-values (pre s)
    (cond
      [(core-operand-preg? src) (values '() (core-operand-preg-name src))]
      [(core-operand-slot? src)
       (values (emit-load* layout t (core-p 'x29) src (core-i 0)) 'x29)]
      [else
       (define-values (is r) (value->reg src 'x29))
       (values is r)]))
  (define body
    (cond
      [(core-operand-slot? base)
       (define so (slot-off! layout (core-operand-slot-id base)))
       (cond
         [(core-operand-imm? off)
          (define total (+ so (core-operand-imm-value off)))
          (if (fits12? total)
              (list (asm-insn m s abi-sfp total))
              (let ([sc (address-scratch-not-in (list s))])
                (append (address+ sc abi-sfp total)
                        (list (asm-insn m s sc 0)))))]
         [else (errorf 'emit "store offset must be immediate: ~a" off)])]
      [(core-operand-preg? base)
       (define b (core-operand-preg-name base))
       (cond
         [(core-operand-imm? off)
          (define n (core-operand-imm-value off))
          (cond
            [(zero? n) (list (asm-insn m s b 0))]
            [(fits12? n) (list (asm-insn m s b n))]
            [else
             (define sc (address-scratch-not-in (list s b)))
             (append (address+ sc b n)
                     (list (asm-insn m s sc 0)))])]
         [else (errorf 'emit "store offset must be immediate: ~a" off)])]
      [else (errorf 'emit "bad store base: ~a" base)]))
  (append pre body))

(define (emit-lea layout dst base off)
  (define d (preg! dst 'lea))
  (cond
    [(core-operand-slot? base)
     (define so (slot-off! layout (core-operand-slot-id base)))
     (cond
       [(core-operand-imm? off)
        (address+ d abi-sfp (+ so (core-operand-imm-value off)))]
       [(core-operand-preg? off)
        (define o (core-operand-preg-name off))
        (cond
          [(eq? d o)
           (append (address+ 'x31 abi-sfp so)
                   (list (asm-insn 'add d 'x31 o)))]
          [else
           (append (address+ d abi-sfp so)
                   (list (asm-insn 'add d d o)))])]
       [else (errorf 'emit "bad lea offset: ~a" off)])]
    [(core-operand-preg? base)
     (define b (core-operand-preg-name base))
     (cond
       [(core-operand-imm? off) (address+ d b (core-operand-imm-value off))]
       [(core-operand-preg? off)
        (list (asm-insn 'add d b (core-operand-preg-name off)))]
       [else (errorf 'emit "bad lea offset: ~a" off)])]
    [else (errorf 'emit "bad lea base: ~a" base)]))

;; ---------------------------------------------------------------------------
;; values

(define (value->reg x scratch)
  (cond
    [(core-operand-preg? x) (values '() (core-operand-preg-name x))]
    [(core-operand-imm? x)
     (values (list (asm-insn 'li scratch (core-operand-imm-value x))) scratch)]
    [(core-operand-global? x)
     (values (list (asm-insn 'la scratch
                             (asm-sym (core-operand-global-label x))))
             scratch)]
    [(core-operand-code? x)
     (values (list (asm-insn 'la scratch
                             (asm-sym (core-operand-code-label x))))
             scratch)]
    [else (errorf 'emit "expected value operand, got ~a" x)]))

(define (operand->reg layout type x scratch)
  (cond
    [(core-operand-slot? x)
     (values (emit-load* layout type (core-p scratch) x (core-i 0)) scratch)]
    [else (value->reg x scratch)]))

;; ---------------------------------------------------------------------------
;; arithmetic

(define (binop-mnemonic op)
  (case op
    [(add) 'add] [(sub) 'sub] [(*) 'mul] [(mul) 'mul]
    [(div) 'div] [(rem) 'rem] [(divu) 'divu] [(remu) 'remu]
    [(and) 'and] [(or) 'or] [(xor) 'xor]
    [(shl) 'sll] [(shr) 'srl] [(sar) 'sra]
    [else (errorf 'emit "unknown binop ~a" op)]))

(define (emit-binop op dst a b)
  (define d (preg! dst 'binop))
  (define-values (ia ra) (value->reg a 'x31))
  (define-values (ib rb) (value->reg b 'x30))
  (append ia ib (list (asm-insn (binop-mnemonic op) d ra rb))))

(define (emit-cmp cc dst a b)
  (define d (preg! dst 'cmp))
  (define-values (ia ra) (value->reg a 'x31))
  (define-values (ib rb) (value->reg b 'x30))
  (define seq
    (case cc
      [(eq) (list (asm-insn 'sub d ra rb) (asm-insn 'sltiu d d 1))]
      [(ne) (list (asm-insn 'sub d ra rb) (asm-insn 'sltu d 'x0 d))]
      [(lt) (list (asm-insn 'slt d ra rb))]
      [(ge) (list (asm-insn 'slt d ra rb) (asm-insn 'xori d d 1))]
      [(gt) (list (asm-insn 'slt d rb ra))]
      [(le) (list (asm-insn 'slt d rb ra) (asm-insn 'xori d d 1))]
      [(ltu) (list (asm-insn 'sltu d ra rb))]
      [(geu) (list (asm-insn 'sltu d ra rb) (asm-insn 'xori d d 1))]
      [(gtu) (list (asm-insn 'sltu d rb ra))]
      [(leu) (list (asm-insn 'sltu d rb ra) (asm-insn 'xori d d 1))]
      [else (errorf 'emit "unknown cmp ~a" cc)]))
  (append ia ib seq))

(define (emit-norm dst src t)
  (define d (preg! dst 'norm))
  (define s (preg! src 'norm))
  (unless (type-bnum? t)
    (errorf 'emit "norm expects bnum, got ~s" t))
  (define w (cadr t))
  (if (= w 64)
      (if (eq? d s) '() (list (asm-insn 'addi d s 0)))
      (let ([sh (- 64 w)])
        (list (asm-insn 'slli d s sh)
              (asm-insn (if (caddr t) 'srai 'srli) d d sh)))))

;; ---------------------------------------------------------------------------
;; addresses in registers

(define (addr->scratch* layout x scratch)
  ;; Compute the address into an emitter scratch register and copy it there
  ;; even when the source operand is already a register, so loops never mutate
  ;; a live coloured register.
  (cond
    [(core-operand-preg? x)
     (define r (core-operand-preg-name x))
     (values (list (asm-insn 'addi scratch r 0)) scratch)]
    [(core-operand-slot? x)
     (define so (slot-off! layout (core-operand-slot-id x)))
     (values (address+ scratch abi-sfp so) scratch)]
    [else (errorf 'emit "expected address operand, got ~a" x)]))

(define (emit-copy-bytes layout dst src n)
  (define-values (dst-pre d) (addr->scratch* layout dst 'x31))
  (define-values (src-pre s) (addr->scratch* layout src 'x29))
  (append
   dst-pre src-pre
   (append*
    (for/list ([_ (in-range n)])
      (list (asm-insn 'lbu 'x30 s 0)
            (asm-insn 'sb 'x30 d 0)
            (asm-insn 'addi s s 1)
            (asm-insn 'addi d d 1))))))

(define (emit-zero-bytes layout dst n)
  (define-values (pre d) (addr->scratch* layout dst 'x31))
  (append
   pre
   (append* (for/list ([_ (in-range n)])
              (list (asm-insn 'sb 'x0 d 0)
                    (asm-insn 'addi d d 1))))))

;; ---------------------------------------------------------------------------
;; const / mov / globals

(define (emit-const layout dst src)
  (define (value-insns scratch)
    (cond
      [(core-operand-imm? src)
       (list (asm-insn 'li scratch (core-operand-imm-value src)))]
      [(core-operand-global? src)
       (list (asm-insn 'la scratch (asm-sym (core-operand-global-label src))))]
      [(core-operand-code? src)
       (list (asm-insn 'la scratch (asm-sym (core-operand-code-label src))))]
      [else (errorf 'emit "bad const source: ~a" src)]))
  (cond
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (cond
       [(core-operand-imm? src)
        (list (asm-insn 'li d (core-operand-imm-value src)))]
       [else (value-insns d)])]
    [(core-operand-slot? dst)
     (define id (core-operand-slot-id dst))
     (define t (slot-type! (current-fun) id))
     (append (value-insns 'x31)
             (emit-store* layout t (core-s id) (core-i 0) (core-p 'x31)))]
    [else (errorf 'emit "bad const dst: ~a" dst)]))

(define current-fun (make-parameter #f))
(define current-tail-id (make-parameter 0))

(define (emit-mov layout dst src)
  (cond
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (cond
       [(core-operand-preg? src)
        (define s (core-operand-preg-name src))
        (if (eq? d s) '() (list (asm-insn 'addi d s 0)))]
       [(core-operand-imm? src)
        (list (asm-insn 'li d (core-operand-imm-value src)))]
       [(core-operand-global? src)
        (list (asm-insn 'la d (asm-sym (core-operand-global-label src))))]
       [(core-operand-code? src)
        (list (asm-insn 'la d (asm-sym (core-operand-code-label src))))]
       [else (errorf 'emit "bad mov source: ~a" src)])]
    [(core-operand-slot? dst)
     (define id (core-operand-slot-id dst))
     (define t (slot-type! (current-fun) id))
     (define-values (pre r) (value->reg src 'x31))
     (append pre
             (emit-store* layout t (core-s id) (core-i 0) (core-p r)))]
    [else (errorf 'emit "bad mov dst: ~a" dst)]))

(define (global-type! globals label)
  (or (hash-ref globals label #f)
      (errorf 'emit "unknown global ~a" label)))

(define (emit-global-get layout globals dst global)
  (define t (global-type! globals (core-operand-global-label global)))
  (define d (preg! dst 'global-get))
  (append (list (asm-insn 'la 'x31
                          (asm-sym (core-operand-global-label global))))
          (emit-load* layout t (core-p d) (core-p 'x31) (core-i 0))))

(define (emit-global-set layout globals global src)
  (define t (global-type! globals (core-operand-global-label global)))
  (define-values (pre r) (operand->reg layout t src 'x29))
  (append pre
          (list (asm-insn 'la 'x31
                          (asm-sym (core-operand-global-label global))))
          (emit-store* layout t (core-p 'x31) (core-i 0) (core-p r))))

;; ---------------------------------------------------------------------------
;; call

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
  (define nargs (length args))
  (define dst (list-ref args 0))
  (define code (list-ref args 1))
  (define rands (take (drop args 2) (- nargs 3)))
  (define ret-label (last args))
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

(define (emit-tailcall fun layout globals code-info instr)
  (define args (core-instr-args instr))
  (define code (car args))
  (define rands (cdr args))
  (define code-label (core-operand-code-label code))
  (define info (hash-ref code-info code-label #f))
  (unless info (errorf 'emit "tailcall to unknown code ~a" code-label))
  (define callee (car info))
  (define callee-layout (cdr info))
  (define tid (current-tail-id))
  (current-tail-id (add1 tid))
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
     (append stack-check fast (list (asm-label slow-label)) slow)]
    [else
     ;; Overlapping argument slots: use a normal call + return.
     (define ret-label (list 'tailret tid))
     (define call-instr
       (apply core-instr
              (append (list 'call (core-instr-src instr) #f code)
                      rands
                      (list ret-label))))
     (append (emit-call fun layout globals code-info call-instr)
             (return-seq))]))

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
     (if value
         (errorf 'emit "aggregate return must copy to sret before ret")
         (return-seq))]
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

;; ---------------------------------------------------------------------------
;; inline asm

;; The materialized asm already contains pregs, so emit only wraps each raw
;; native datum; image passes it upstream unchanged.
(define (emit-asm instr)
  (for/list ([pair (in-list (core-asm-instrs instr))])
    (asm-raw (car pair) (cadr pair))))

;; ---------------------------------------------------------------------------
;; dispatch

(define (emit-instr fun layout globals code-info instr)
  (parameterize ([current-fun fun])
    (define op (core-instr-op instr))
    (define args (core-instr-args instr))
    (define target (lambda (label) (asm-sym (qualify fun label))))
    (case op
      [(const) (emit-const layout (list-ref args 0) (list-ref args 1))]
      [(mov) (emit-mov layout (list-ref args 0) (list-ref args 1))]
      [(binop) (emit-binop (list-ref args 0) (list-ref args 1)
                           (list-ref args 2) (list-ref args 3))]
      [(cmp) (emit-cmp (list-ref args 0) (list-ref args 1)
                       (list-ref args 2) (list-ref args 3))]
      [(norm) (emit-norm (list-ref args 0) (list-ref args 1) (list-ref args 2))]
      [(lea) (emit-lea layout (list-ref args 0) (list-ref args 1) (list-ref args 2))]
      [(load) (emit-load* layout (list-ref args 0) (list-ref args 1)
                          (list-ref args 2) (list-ref args 3))]
      [(store) (emit-store* layout (list-ref args 0) (list-ref args 1)
                            (list-ref args 2) (list-ref args 3))]
      [(copy-bytes) (emit-copy-bytes layout (list-ref args 0) (list-ref args 1)
                                     (core-operand-imm-value (list-ref args 2)))]
      [(zero-bytes) (emit-zero-bytes layout (list-ref args 0)
                                     (core-operand-imm-value (list-ref args 1)))]
      [(global-get) (emit-global-get layout globals (list-ref args 0) (list-ref args 1))]
      [(global-set) (emit-global-set layout globals (list-ref args 0) (list-ref args 1))]
      [(call) (emit-call fun layout globals code-info instr)]
      [(tailcall) (emit-tailcall fun layout globals code-info instr)]
      [(jump) (list (asm-insn 'j (target (list-ref args 0))))]
      [(brz)
       (define-values (pre r) (value->reg (list-ref args 0) 'x31))
       (append pre
               (list (asm-insn 'beq r 'x0 (target (list-ref args 1)))
                     (asm-insn 'j (target (list-ref args 2)))))]
      [(brnz)
       (define-values (pre r) (value->reg (list-ref args 0) 'x31))
       (append pre
               (list (asm-insn 'bne r 'x0 (target (list-ref args 1)))
                     (asm-insn 'j (target (list-ref args 2)))))]
      [(ret) (emit-ret fun layout (list-ref args 0))]
      [(asm) (emit-asm instr)]
      [else (errorf 'emit "unknown op ~a" op)])))

;; ---------------------------------------------------------------------------
;; module

(define (emit-fun fun layout globals code-info)
  (current-tail-id 0)
  (define items (list (asm-label (core-fun-label fun))))
  (for ([b (in-list (core-fun-blocks fun))])
    (set! items
          (append items
                  (list (asm-label (qualify fun (core-block-label b))))))
    (for ([i (in-list (core-block-instrs b))])
      (set! items (append items (emit-instr fun layout globals code-info i))))
    (define t (core-block-term b))
    (when t
      (set! items (append items (emit-instr fun layout globals code-info t)))))
  items)

(define (emit-module module frame-map)
  (define globals
    (let ([h (make-hash)])
      (for ([g (in-list (core-module-globals module))])
        (hash-set! h (core-global-label g) (core-global-type g)))
      h))
  (define funs (core-module-funs module))
  (define code-info
    (let ([h (make-hash)])
      (for ([f (in-list funs)])
        (define layout (frame-map-layout frame-map (core-fun-label f)))
        (unless layout
          (errorf 'emit "no frame layout for ~a" (core-fun-label f)))
        (hash-set! h (core-fun-label f) (cons f layout)))
      h))
  (define runtime-helpers
    (list
     (asm-label 'underflow_entry)
     (asm-insn 'ld 'x30 abi-seg 40)
     (asm-insn 'ld 'x31 abi-seg 48)
     (asm-insn 'ld 'x29 abi-seg 0)
     (asm-insn 'beq 'x29 abi-zero (asm-sym 'stack-fault))
     (asm-insn 'addi abi-seg 'x29 0)
     (asm-insn 'ld 'x29 abi-seg 16)
     (asm-insn 'add abi-slim abi-seg 'x29)
     (asm-insn 'add abi-sfp abi-seg 'x31)
     (asm-insn 'jalr 'x0 'x30 0)
     (asm-label 'stack-fault)
     (asm-insn 'j (asm-sym 'stack-fault))))
  (make-asm
   (append
    (append*
     (for/list ([f (in-list funs)])
       (emit-fun f
                 (cdr (hash-ref code-info (core-fun-label f)))
                 globals
                 code-info)))
    runtime-helpers)))


;; ---------------------------------------------------------------------------
;; module global data items

(define (emit-module-data module)
  (append*
   (for/list ([g (in-list (core-module-globals module))])
     (define t (core-global-type g))
     (define init (core-global-init g))
     (define agg? (type-aggregate? t))
     (define size (if agg? (type-size t) (type-width t)))
     (define align (if agg? (type-align t) (max 1 (min 8 size))))
     (define payload
       (cond
         [agg? (list 'reserve size)]
         [(and (pair? init) (eq? (car init) 'bytes))
          (list 'bytes (apply bytes (cadr init)))]
         [(and (core-operand-imm? init)
               (exact-integer? (core-operand-imm-value init)))
          (list 'value size (core-operand-imm-value init))]
         [else (list 'reserve size)]))
     (list (list 'align align)
           (asm-label (core-global-label g))
           payload))))
