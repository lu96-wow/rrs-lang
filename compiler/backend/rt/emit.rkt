#lang racket/base

;; Located LIR -> RV64 assembly items and metadata descriptors.
;;
;; All ABI-specific sequences (frame setup, call/tailcall, segmented stack
;; overflow/underflow, boot/halt) live here.  The input contains no vregs.

(provide emit-located-program
         located-program->asm)

(require racket/list
         racket/match
         racket/vector
         "../../abi/api.rkt"
         "ir.rkt"
         "assign.rkt"
         "../rv64/target.rkt"
         "../rv64/frame.rkt"
         "../rv64/layout.rkt"
         "../rv64/metadata.rkt"
         "../rv64/runtime-abi.rkt"
         "../rv64/jump.rkt"
         "../rv64/asm.rkt")

(define (label-ref name) (list name))
(define (global-chain name) (list 'rt_global name))
(define (segment-cursor-chain) (list 'rt_runtime 'segment_cursor))

(define (normalize-preg-symbol x)
  (define n
    (cond
      [(preg? x) (preg-name x)]
      [(symbol? x) x]
      [else (error 'emit "not a physical register: ~s" x)]))
  (rv64-canonical-preg n))

(define (int-width t)
  (case t
    [(bool) 1]
    [(b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32 char) 32]
    [(b64 s64) 64]
    [else #f]))

(define (unsigned-int-type? t)
  (and (memq t '(bool char b8 b16 b32 b64)) #t))

;; ---------------------------------------------------------------------------
;; per-function emitter

(define (emit-function lf frame-sizes)
  (define fn (located-function-function lf))
  (define name (lir-function-name fn))
  (define nparams (lir-function-nparams fn))
  (define frame-size (located-function-frame-size lf))
  (define slot-classes (located-function-slot-classes lf))
  (define blocks (lir-function-blocks fn))
  (define call-live-map (located-function-call-live-map lf))
  (define call-save-map (located-function-call-save-map lf))
  (define exit-label (string->symbol (format "rt_exit_~a" name)))
  (define overflow-helper-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))

  (define out-rev '())
  (define (emit! . xs) (set! out-rev (cons xs out-rev)))
  (define code-map-rev '())
  (define deferred-stubs-rev '())
  (define label-counter 0)
  (define (fresh-label tag)
    (define l (string->symbol (format "rt_~a_~a_~a" name tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)
  (define (defer-stub! thunk)
    (set! deferred-stubs-rev (cons thunk deferred-stubs-rev)))

  (define (slot-off idx) (frame-slot-offset idx))

  ;; Load an operand into a register and return that register symbol.  If the
  ;; operand is already a preg, no move is emitted.
  (define (load-operand-to! op scratch)
    (cond
      [(preg? op)
       (define r (normalize-preg-symbol op))
       (if (eq? r scratch)
           r
           (begin
             (emit! (list 'addi scratch r 0))
             scratch))]
      [(imm? op)
       (emit! (list 'li scratch (imm-value op)))
       scratch]
      [(slot? op)
       (emit! (list 'ld scratch R-sfp (slot-off (slot-index op))))
       scratch]
      [else
       (error 'emit "unsupported value operand: ~s" op)]))

  (define (store-reg-to-operand! dst src-reg)
    (cond
      [(preg? dst)
       (define d (normalize-preg-symbol dst))
       (unless (eq? d src-reg)
         (emit! (list 'addi d src-reg 0)))]
      [(slot? dst)
       (emit! (list 'sd (slot-off (slot-index dst)) R-sfp src-reg))]
      [else
       (error 'emit "unsupported destination operand: ~s" dst)]))


  ;; Copy arguments to callee/current frame parameter slots.  Source operand
  ;; slots are always read from the current R-sfp, so callers must invoke this
  ;; before switching R-sfp to a new frame.
  (define (emit-args-to-frame! args frame-base)
    (for ([arg (in-vector args)] [i (in-naturals)])
      (load-operand-to! arg R-t0)
      (emit! (list 'sd (frame-param-offset i) frame-base R-t0))))

  ;; Fill a fresh segment header: newseg=base, link-reg=old/parent segment,
  ;; ur-ret-reg/ur-parent-reg=underflow record.  Clobbers R-t1 as size temp.
  (define (emit-init-segment-header! newseg link-reg ur-ret-reg ur-parent-reg)
    (emit! (list 'sd abi-segment-link-offset newseg link-reg))
    (emit! (list 'sd abi-segment-owner-offset newseg R-zero))
    (emit! (list 'li R-t1 rv64-segment-size))
    (emit! (list 'sd abi-segment-limit-offset newseg R-t1))
    (emit! (list 'sd abi-segment-used-offset newseg R-zero))
    (emit! (list 'sd abi-segment-flags-offset newseg R-zero))
    (emit! (list 'sd abi-segment-ur-ret-addr-offset newseg ur-ret-reg))
    (emit! (list 'sd abi-segment-ur-parent-sfp-offset newseg ur-parent-reg))
    (emit! (list 'sd abi-segment-reserved-offset newseg R-zero)))

  ;; Make newseg current and initialize its limit.
  (define (emit-situate-segment! newseg)
    (emit! (list 'addi R-seg newseg 0))
    (emit! (list 'li R-t0 rv64-segment-size))
    (emit! (list 'add R-slim newseg R-t0)))

  (define (emit-move! dst src)
    (cond
      [(and (slot? dst) (slot? src)
            (= (slot-index dst) (slot-index src)))
       (void)]
      [(preg? dst)
       (define d (normalize-preg-symbol dst))
       (cond
         [(preg? src)
          (define s (normalize-preg-symbol src))
          (unless (eq? d s) (emit! (list 'addi d s 0)))]
         [(imm? src) (emit! (list 'li d (imm-value src)))]
         [(slot? src) (emit! (list 'ld d R-sfp (slot-off (slot-index src))))]
         [else (error 'emit "bad mov source: ~s" src)])]
      [(slot? dst)
       (cond
         [(imm? src)
          (emit! (list 'li R-t0 (imm-value src)))
          (emit! (list 'sd (slot-off (slot-index dst)) R-sfp R-t0))]
         [(preg? src)
          (emit! (list 'sd (slot-off (slot-index dst)) R-sfp
                       (normalize-preg-symbol src)))]
         [(slot? src)
          (emit! (list 'ld R-t0 R-sfp (slot-off (slot-index src))))
          (emit! (list 'sd (slot-off (slot-index dst)) R-sfp R-t0))]
         [else (error 'emit "bad mov source: ~s" src)])]
      [else (error 'emit "bad mov destination: ~s" dst)]))

  (define (emit-param! dst index)
    (define src-off (frame-param-offset index))
    (cond
      [(preg? dst)
       (emit! (list 'ld (normalize-preg-symbol dst) R-sfp src-off))]
      [(slot? dst)
       (emit! (list 'ld R-t0 R-sfp src-off))
       (emit! (list 'sd (slot-off (slot-index dst)) R-sfp R-t0))]
      [else (error 'emit "bad param destination: ~s" dst)]))

  (define (emit-const! dst value)
    (cond
      [(preg? dst)
       (emit! (list 'li (normalize-preg-symbol dst) value))]
      [(slot? dst)
       (emit! (list 'li R-t0 value))
       (emit! (list 'sd (slot-off (slot-index dst)) R-sfp R-t0))]
      [else (error 'emit "bad const destination: ~s" dst)]))

  (define (normalize-int-result! type)
    (case type
      [(s8)
       (emit! (list 'slli R-t0 R-t0 56))
       (emit! (list 'srai R-t0 R-t0 56))]
      [(s16)
       (emit! (list 'slli R-t0 R-t0 48))
       (emit! (list 'srai R-t0 R-t0 48))]
      [(s32)
       (emit! (list 'slli R-t0 R-t0 32))
       (emit! (list 'srai R-t0 R-t0 32))]
      [(b8)
       (emit! (list 'slli R-t0 R-t0 56))
       (emit! (list 'srli R-t0 R-t0 56))]
      [(b16)
       (emit! (list 'slli R-t0 R-t0 48))
       (emit! (list 'srli R-t0 R-t0 48))]
      [(b32 char)
       (emit! (list 'slli R-t0 R-t0 32))
       (emit! (list 'srli R-t0 R-t0 32))]
      [else (void)]))

  (define (normalize-shift-count! type)
    (define w (int-width type))
    (when (and w (< w 64))
      (emit! (list 'li R-t3 (sub1 w)))
      (emit! (list 'and R-t1 R-t1 R-t3))))

  (define (emit-unop! op type dst src)
    (load-operand-to! src R-t0)
    (case op
      [(neg) (emit! (list 'sub R-t0 R-zero R-t0))]
      [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
      [(bnot) (emit! (list 'xori R-t0 R-t0 -1))]
      [else (error 'emit "unsupported unary primitive ~a" op)])
    (when (memq op '(neg bnot))
      (normalize-int-result! type))
    (store-reg-to-operand! dst R-t0))

  (define (emit-binop! op type dst a b)
    (load-operand-to! a R-t0)
    (load-operand-to! b R-t1)
    (define unsigned? (unsigned-int-type? type))
    (when (memq op '(shl shr sar))
      (normalize-shift-count! type))
    (case op
      [(+) (emit! (list 'add R-t0 R-t0 R-t1))]
      [(-) (emit! (list 'sub R-t0 R-t0 R-t1))]
      [(*) (emit! (list 'mul R-t0 R-t0 R-t1))]
      [(/) (emit! (list (if unsigned? 'divu 'div) R-t0 R-t0 R-t1))]
      [(rem) (emit! (list (if unsigned? 'remu 'rem) R-t0 R-t0 R-t1))]
      [(band land) (emit! (list 'and R-t0 R-t0 R-t1))]
      [(bor lor) (emit! (list 'or R-t0 R-t0 R-t1))]
      [(bxor) (emit! (list 'xor R-t0 R-t0 R-t1))]
      [(=) (emit! (list 'sub R-t0 R-t0 R-t1))
           (emit! (list 'sltiu R-t0 R-t0 1))]
      [(!=) (emit! (list 'sub R-t0 R-t0 R-t1))
            (emit! (list 'sltu R-t0 R-zero R-t0))]
      [(<) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t0 R-t1))]
      [(<=) (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t1 R-t0))
            (emit! (list 'xori R-t0 R-t2 1))]
      [(>) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t1 R-t0))]
      [(>=) (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t0 R-t1))
            (emit! (list 'xori R-t0 R-t2 1))]
      [(shl) (emit! (list 'sll R-t0 R-t0 R-t1))]
      [(shr) (emit! (list 'srl R-t0 R-t0 R-t1))]
      [(sar) (emit! (list 'sra R-t0 R-t0 R-t1))]
      [else (error 'emit "unsupported binary primitive ~a" op)])
    (when (memq op '(+ - * / rem band bor bxor shl shr sar))
      (normalize-int-result! type))
    (store-reg-to-operand! dst R-t0))

  ;; Emit load/store; accept scalar symbols and fall back to 8-byte access
  ;; for projected raw pointer/aggregate handles.
  (define (emit-load! type dst addr offset)
    (load-operand-to! addr R-t0)
    (define op
      (if (symbol? type)
          (case type
            [(b8 bool) 'lbu]
            [(s8) 'lb]
            [(b16) 'lhu]
            [(s16) 'lh]
            [(b32 char) 'lwu]
            [(s32) 'lw]
            [(b64 s64 addr val string bytes) 'ld]
            [else (error 'emit "unsupported load type: ~s" type)])
          'ld))
    (emit! (list op R-t0 R-t0 offset))
    (store-reg-to-operand! dst R-t0))

  (define (emit-store! type value addr offset)
    (load-operand-to! addr R-t0)
    (load-operand-to! value R-t1)
    (define op
      (if (symbol? type)
          (case type
            [(b8 s8 bool) 'sb]
            [(b16 s16) 'sh]
            [(b32 s32 char) 'sw]
            [(b64 s64 addr val string bytes) 'sd]
            [else (error 'emit "unsupported store type: ~s" type)])
          'sd))
    (emit! (list op offset R-t0 R-t1)))

  (define (emit-global-load! dst gname)
    (emit! (list 'la-pcrel R-t0 (global-chain gname)))
    (emit! (list 'ld R-t0 R-t0 0))
    (store-reg-to-operand! dst R-t0))

  (define (emit-global-store! gname src)
    (load-operand-to! src R-t0)
    (emit! (list 'la-pcrel R-t1 (global-chain gname)))
    (emit! (list 'sd 0 R-t1 R-t0)))

  (define (emit-addr-of! dst target)
    (cond
      [(symbol? target)
       (emit! (list 'la-pcrel R-t0 (label-ref target)))]
      [(global? target)
       (emit! (list 'la-pcrel R-t0 (global-chain (global-name target))))]
      [(slot? target)
       (emit! (list 'addi R-t0 R-sfp (slot-off (slot-index target))))]
      [else (error 'emit "unsupported addr-of target: ~s" target)])
    (store-reg-to-operand! dst R-t0))

  (define (emit-asm! desc)
    ;; Materialize asm-name -> physical register from located bindings.
    ;; Spilled external/temp bindings need scratch materialization; v1 rejects
    ;; them instead of silently generating wrong code.
    (define name->reg (make-hasheq))
    (for ([b (in-vector (asm-desc-binds desc))])
      (define loc (asm-binding-vreg b))
      (unless (preg? loc)
        (error 'emit
               "inline asm binding ~a did not get a register home (~s)"
               (asm-binding-name b) loc))
      (hash-set! name->reg (asm-binding-name b)
                 (normalize-preg-symbol loc)))
    (define (raw-operand o)
      (cond
        [(asm-reg? o)
         (hash-ref name->reg (asm-reg-name o)
                   (lambda ()
                     (error 'emit "unknown asm operand ~a" (asm-reg-name o))))]
        [(asm-preg? o)
         (normalize-preg-symbol (asm-preg-preg o))]
        [(asm-imm? o) (asm-imm-value o)]
        [else (error 'emit "bad raw asm operand ~s" o)]))
    (for ([ri (in-vector (asm-desc-raw-instrs desc))])
      (define op (asm-raw-instr-op ri))
      (define ops (for/list ([o (in-vector (asm-raw-instr-operands ri))])
                    (raw-operand o)))
      (cond
        [(memq op '(load store))
         (define width (car ops))
         (define base (cadr ops))
         (define offset (caddr ops))
         (define last (cadddr ops))
         (if (eq? op 'load)
             (emit! (list (case width [(1) 'lb] [(2) 'lh] [(4) 'lw]
                                             [(8) 'ld]
                                             [else (error 'emit "bad asm load width ~s" width)])
                          last base offset))
             (emit! (list (case width [(1) 'sb] [(2) 'sh] [(4) 'sw]
                                             [(8) 'sd]
                                             [else (error 'emit "bad asm store width ~s" width)])
                          offset base last)))]
        [else
         (emit! (cons op ops))])))

  ;; -------------------------------------------------------------------------
  ;; main block emission

  (emit! (list 'label (entry-label name)))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (emit! (list 'label (lir-block-label b)))
    (define instrs (lir-block-instrs b))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (match inst
        [(lir-param dst index)
         (emit-param! dst index)]
        [(lir-const dst value)
         (emit-const! dst value)]
        [(lir-mov dst src)
         (emit-move! dst src)]
        [(lir-unop op type dst src)
         (emit-unop! op type dst src)]
        [(lir-binop op type dst a b)
         (emit-binop! op type dst a b)]
        [(lir-load type dst addr offset)
         (emit-load! type dst addr offset)]
        [(lir-store type value addr offset)
         (emit-store! type value addr offset)]
        [(lir-addr-of dst target)
         (emit-addr-of! dst target)]
        [(lir-global-load dst gname)
         (emit-global-load! dst gname)]
        [(lir-global-store gname src)
         (emit-global-store! gname src)]
        [(lir-asm desc)
         (emit-asm! desc)]
        [(lir-call dst callee args)
         (define callee-frame-size
           (hash-ref frame-sizes callee
                     (lambda ()
                       (error 'emit "unknown callee ~a in ~a" callee name))))
         (define ret-l (fresh-label 'ret))
         (define overflow-l (fresh-label 'ovf))
         (define cont-l (fresh-label 'ovfc))
         (define save-pairs
           (hash-ref call-save-map (cons bi ii) '()))
         ;; Caller-save register-resident values that are live across this call.
         ;; Save before switching sfp; load after the return label restores the
         ;; caller frame (including the segmented-stack overflow path).
         (for ([p (in-list save-pairs)])
           (emit! (list 'sd (slot-off (cdr p)) R-sfp
                        (normalize-preg-symbol (car p)))))
         (emit! (list 'li R-t3 frame-size))
         (emit! (list 'add R-t2 R-sfp R-t3))
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-t2 R-t3))
         (emit! (branch-form 'blt R-slim R-t4 overflow-l))
         (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
         (emit! (list 'sd abi-frame-return-offset R-t2 R-t0))
         (emit! (list 'sub R-t1 R-sfp R-seg))
         (emit! (list 'sd abi-frame-parent-offset R-t2 R-t1))
         (emit-args-to-frame! args R-t2)
         (emit! (list 'addi R-sfp R-t2 0))
         (emit! (jump-form (entry-label callee)))
         (emit! (list 'label ret-l))
         (set! code-map-rev
               (cons (make-code-map-entry
                      ret-l
                      (hash-ref call-live-map (cons bi ii) '()))
                     code-map-rev))
         (for ([p (in-list save-pairs)])
           (emit! (list 'ld (normalize-preg-symbol (car p)) R-sfp
                        (slot-off (cdr p)))))
         (when dst
           (cond
             [(preg? dst)
              (emit! (list 'addi (normalize-preg-symbol dst) R-rv 0))]
             [(slot? dst)
              (emit! (list 'sd (slot-off (slot-index dst)) R-sfp R-rv))]
             [else (error 'emit "bad call dst: ~s" dst)]))
         (defer-stub!
          (lambda ()
            (emit! (list 'label overflow-l))
            (emit! (list 'la-pcrel R-t4 (label-ref cont-l)))
            (emit! (jump-form overflow-helper-label))
            (emit! (list 'label cont-l))
            ;; R-t1 = new segment base; R-sfp/R-seg still point at caller.
            (emit! (list 'addi R-t2 R-t1 0))
            (emit! (list 'la-pcrel R-t3 (label-ref ret-l)))
            (emit! (list 'sub R-t0 R-sfp R-seg))
            (emit-init-segment-header! R-t2 R-seg R-t3 R-t0)
            (emit-situate-segment! R-t2)
            (emit! (list 'li R-t3 abi-segment-first-frame-offset))
            (emit! (list 'add R-t3 R-t2 R-t3))
            (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
            (emit! (list 'sd abi-frame-return-offset R-t3 R-t0))
            (emit! (list 'sd abi-frame-parent-offset R-t3 R-zero))
            (emit-args-to-frame! args R-t3)
            (emit! (list 'addi R-sfp R-t3 0))
            (emit! (jump-form (entry-label callee)))))]))
    ;; terminator
    (let ([term (lir-block-term b)])
      (match term
        [(lir-jump target)
         (emit! (jump-form target))]
        [(lir-branch op a b2 true-l false-l)
         (load-operand-to! a R-t0)
         (load-operand-to! b2 R-t1)
         (emit! (branch-form op R-t0 R-t1 true-l))
         (emit! (jump-form false-l))]
        [(lir-ret value)
         (cond
           [(not value) (emit! (list 'li R-rv 0))]
           [(preg? value)
            (emit! (list 'addi R-rv (normalize-preg-symbol value) 0))]
           [(imm? value)
            (emit! (list 'li R-rv (imm-value value)))]
           [(slot? value)
            (emit! (list 'ld R-rv R-sfp (slot-off (slot-index value))))]
           [else (error 'emit "bad ret operand: ~s" value)])
         (emit! (jump-form exit-label))]
        [(lir-tailcall callee args)
         (define callee-frame-size
           (hash-ref frame-sizes callee
                     (lambda ()
                       (error 'emit "unknown tail callee ~a in ~a" callee name))))
         (define overflow-l (fresh-label 'ovf))
         (define cont-l (fresh-label 'ovfc))
         (define edge-l (fresh-label 'ovfe))
         (define join-l (fresh-label 'ovfj))
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-sfp R-t3))
         (emit! (branch-form 'blt R-slim R-t4 overflow-l))
         (emit-args-to-frame! args R-sfp)
         (emit! (jump-form (entry-label callee)))
         (defer-stub!
          (lambda ()
            (emit! (list 'label overflow-l))
            (emit! (list 'la-pcrel R-t4 (label-ref cont-l)))
            (emit! (jump-form overflow-helper-label))
            (emit! (list 'label cont-l))
            ;; R-t1 = new segment base; R-sfp/R-seg still point at caller.
            (emit! (list 'addi R-t2 R-t1 0))
            (emit! (list 'ld R-t0 R-sfp abi-frame-parent-offset))
            (emit! (branch-form 'beq R-t0 R-zero edge-l))
            (emit! (list 'addi R-t4 R-seg 0))
            (emit! (list 'ld R-t3 R-sfp abi-frame-return-offset))
            (emit! (jump-form join-l))
            (emit! (list 'label edge-l))
            (emit! (list 'ld R-t4 R-seg abi-segment-link-offset))
            (emit! (list 'ld R-t3 R-seg abi-segment-ur-ret-addr-offset))
            (emit! (list 'ld R-t0 R-seg abi-segment-ur-parent-sfp-offset))
            (emit! (list 'label join-l))
            (emit-init-segment-header! R-t2 R-t4 R-t3 R-t0)
            (emit-situate-segment! R-t2)
            (emit! (list 'li R-t1 abi-segment-first-frame-offset))
            (emit! (list 'add R-t1 R-t2 R-t1))
            (emit! (list 'sd abi-frame-return-offset R-t1 R-t3))
            (emit! (list 'sd abi-frame-parent-offset R-t1 R-zero))
            (emit-args-to-frame! args R-t1)
            (emit! (list 'addi R-sfp R-t1 0))
            (emit! (jump-form (entry-label callee)))))]
        [_ (error 'emit "unsupported terminator ~s" term)])))

  ;; deferred overflow stubs (encounter order)
  (for ([thunk (in-list (reverse deferred-stubs-rev))])
    (thunk))
  (emit! (list 'label exit-label))
  (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
  (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
  (emit! (branch-form 'beq R-t1 R-zero underflow-label))
  (emit! (list 'add R-sfp R-seg R-t1))
  (emit! (list 'jalr R-zero R-t0 0))

  (define fd (frame-desc-from-slot-classes frame-size nparams slot-classes))
  (values (append* (reverse out-rev))
          (make-code-desc name (entry-label name) fd 0
                          (reverse code-map-rev))))

;; ---------------------------------------------------------------------------
;; program / image assembly

(define (validate-located-program! functions frame-sizes)
  (define nparams-by-name
    (for/hash ([lf (in-vector functions)])
      (values (lir-function-name (located-function-function lf))
              (lir-function-nparams (located-function-function lf)))))
  (define (check-callee! callee argc caller)
    (define np
      (hash-ref nparams-by-name callee
                (lambda ()
                  (error 'emit "unknown callee ~a in ~a" callee caller))))
    (unless (= argc np)
      (error 'emit "call to ~a in ~a passes ~a args, expected ~a"
             callee caller argc np)))
  (for ([lf (in-vector functions)])
    (define fn (located-function-function lf))
    (define fname (lir-function-name fn))
    (define np (lir-function-nparams fn))
    (for ([b (in-vector (lir-function-blocks fn))])
      (for ([inst (in-vector (lir-block-instrs b))])
        (cond
          [(lir-param? inst)
           (unless (< (lir-param-index inst) np)
             (error 'emit "param index ~a out of range 0..~a in ~a"
                    (lir-param-index inst) (sub1 np) fname))]
          [(lir-call? inst)
           (check-callee! (lir-call-callee inst)
                          (vector-length (lir-call-args inst))
                          fname)]))
      (define term (lir-block-term b))
      (when (lir-tailcall? term)
        (check-callee! (lir-tailcall-callee term)
                       (vector-length (lir-tailcall-args term))
                       fname))))
  frame-sizes)

(define (emit-located-program program)
  (unless (located-program? program)
    (error 'emit "expected located-program, got ~s" program))
  (define functions (located-program-functions program))
  (define entry-name (located-program-entry program))
  (define frame-sizes
    (for/hash ([lf (in-vector functions)])
      (values (lir-function-name (located-function-function lf))
              (located-function-frame-size lf))))
  (define max-segment-frame
    (- rv64-segment-size abi-segment-first-frame-offset))
  (for ([(fname fsize) (in-hash frame-sizes)])
    (when (> fsize max-segment-frame)
      (error 'emit
             "function ~a frame size ~a exceeds segment capacity ~a"
             fname fsize max-segment-frame)))
  (validate-located-program! functions frame-sizes)
  (define fn-emits
    (for/list ([lf (in-vector functions)])
      (call-with-values (lambda () (emit-function lf frame-sizes)) list)))
  (define body-items (append* (for/list ([e (in-list fn-emits)]) (car e))))
  (define code-descs (for/list ([e (in-list fn-emits)]) (cadr e)))
  (define rodata-items
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->rich-data cd)))
     (builtin-type-desc->rich-data)))
  (define rodata-labels
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->labels cd)))
     (builtin-type-desc-labels)))

  ;; globals: static nonzero literals in data, zero/runtime-initialized in bss
  (define data-rich-rev '())
  (define data-label-rev '())
  (define bss-item-rev '())
  (define bss-label-rev '())
  (for ([g (in-vector (located-program-globals program))])
    (define lit (lir-global-literal g))
    (define chain (global-chain (lir-global-name g)))
    (if (and (exact-integer? lit) (not (zero? lit)))
        (begin
          (set! data-label-rev (cons chain data-label-rev))
          (set! data-rich-rev
                (cons (list 'b64 lit)
                      (cons (cons 'label chain)
                            (cons (list 'align 8) data-rich-rev)))))
        (begin
          (set! bss-label-rev (cons chain bss-label-rev))
          (set! bss-item-rev
                (cons (list 'reserve 8)
                      (cons (cons 'label chain) bss-item-rev))))))
  (define cursor-chain (segment-cursor-chain))
  (set! bss-label-rev (cons cursor-chain bss-label-rev))
  (set! bss-item-rev
        (cons (list 'reserve 8)
              (cons (cons 'label cursor-chain) bss-item-rev)))
  (define data-rich-data (reverse data-rich-rev))
  (define data-labels (reverse data-label-rev))
  (define bss-items (reverse bss-item-rev))
  (define bss-labels (reverse bss-label-rev))

  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  (define stack-fail-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))

  (define stack-addr rv64-boot-stack-address)
  (define stack-limit rv64-boot-stack-limit)
  (define boot-items
    `((label ,boot-label)
      (li ,R-t0 ,stack-addr)
      (sd ,abi-segment-link-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-owner-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,stack-limit)
      (sd ,abi-segment-limit-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-used-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,abi-segment-flag-bottom)
      (sd ,abi-segment-flags-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-ur-ret-addr-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-ur-parent-sfp-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-reserved-offset ,R-t0 ,R-zero)
      (la-pcrel ,R-t2 ,(label-ref halt-label))
      (sd ,rv64-boot-first-frame-offset ,R-t0 ,R-t2)
      (sd ,rv64-boot-first-frame-parent-offset ,R-t0 ,R-zero)
      (sd ,rv64-boot-initial-sfp-offset ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-boot-first-frame-offset)
      (sd ,rv64-boot-initial-parent-sfp-offset ,R-t0 ,R-t1)
      (addi ,R-seg ,R-t0 0)
      (li ,R-t1 ,stack-limit)
      (add ,R-slim ,R-seg ,R-t1)
      (addi ,R-sfp ,R-t0 ,rv64-boot-initial-sfp-offset)
      (li ,R-ctx 0)
      (li ,R-t0 ,rv64-segment-arena-start)
      (la-pcrel ,R-t1 (rt_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      ,(jump-form (entry-label entry-name))))

  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form halt-label)))

  (define overflow-ok-l 'rt_stack_overflow_ok)
  (define overflow-helper-items
    `((label ,stack-fail-label)
      (la-pcrel ,R-t0 (rt_runtime segment_cursor))
      (ld ,R-t0 ,R-t0 0)
      (li ,R-t2 ,rv64-segment-size)
      (add ,R-t3 ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-segment-arena-end)
      ,(branch-form 'bgeu R-t1 R-t3 overflow-ok-l)
      (li ,R-rv 255)
      ,(jump-form halt-label)
      (label ,overflow-ok-l)
      (la-pcrel ,R-t1 (rt_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t3)
      (addi ,R-t1 ,R-t0 0)
      (jalr ,R-zero ,R-t4 0)))

  (define underflow-helper-items
    `((label ,underflow-label)
      (ld ,R-t0 ,R-seg ,abi-segment-link-offset)
      (ld ,R-t2 ,R-seg ,abi-segment-ur-ret-addr-offset)
      (ld ,R-t3 ,R-seg ,abi-segment-ur-parent-sfp-offset)
      (addi ,R-seg ,R-t0 0)
      (ld ,R-t4 ,R-seg ,abi-segment-limit-offset)
      (add ,R-slim ,R-seg ,R-t4)
      (add ,R-sfp ,R-t0 ,R-t3)
      (jalr ,R-zero ,R-t2 0)))

  (define program-items
    (append boot-items body-items halt-items
            overflow-helper-items underflow-helper-items))
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cadr item)))
  (asm-program program-items rodata-items defined-labels rodata-labels
               data-rich-data data-labels bss-items bss-labels))

(define located-program->asm emit-located-program)
