#lang racket/base

;; Located/materialized LIR -> RV64 assembly items.
;;
;; ABI details expanded here:
;;   - 16-byte raw frame headers, parameter slots at explicit byte offsets;
;;   - direct calls build callee frames after stack-limit check;
;;   - caller-save slots around calls;
;;   - segmented-stack overflow/underflow stubs;
;;   - scalar load/store, casts, arithmetic normalization, aggregate copy/zero;
;;   - global data/bss and module-init/%rt-start boot wrapper.

(provide emit-located-program
         located-program->asm)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/types.rkt"
         "ir.rkt"
         "assign.rkt"
         "frame.rkt"
         "../rv64/target.rkt"
         "../rv64/runtime-abi.rkt"
         "../rv64/jump.rkt"
         "../rv64/asm.rkt"
         "../rv64/metadata.rkt")

(define (as-name x)
  (cond
    [(symbol? x) x]
    [(string? x) (string->symbol x)]
    [else (error 'emit "label must be symbol/string, got ~s" x)]))

(define (chain name) (list (as-name name)))
(define (label-item name) (cons 'label (chain name)))

(define (int-type? t)
  (and (symbol? t) (memq t '(b8 b16 b32 b64 s8 s16 s32 s64)) #t))
(define (unsigned-int-type? t)
  (and (symbol? t) (memq t '(bool b8 b16 b32 b64)) #t))

(define (int-width-bits t)
  (case t
    [(bool b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32) 32]
    [(b64 s64) 64]
    [else 64]))

(define (load-op-for-type t)
  (if (symbol? t)
      (case t
        [(b8) 'lbu]
        [(bool) 'lbu]
        [(s8) 'lb]
        [(b16) 'lhu]
        [(s16) 'lh]
        [(b32) 'lwu]
        [(s32) 'lw]
        [(b64 s64 addr) 'ld]
        [else (error 'emit "unsupported load type: ~s" t)])
      'ld)) ; ptr/lambda-ptr/struct-pointer-like

(define (store-op-for-type t)
  (if (symbol? t)
      (case t
        [(b8 s8 bool) 'sb]
        [(b16 s16) 'sh]
        [(b32 s32) 'sw]
        [(b64 s64 addr) 'sd]
        [else (error 'emit "unsupported store type: ~s" t)])
      'sd))

(define (load-op-for-width w)
  (case w
    [(1) 'lbu]
    [(2) 'lhu]
    [(4) 'lwu]
    [(8) 'ld]
    [else (error 'emit "unsupported load width: ~a" w)]))

(define (store-op-for-width w)
  (case w
    [(1) 'sb]
    [(2) 'sh]
    [(4) 'sw]
    [(8) 'sd]
    [else (error 'emit "unsupported store width: ~a" w)]))

(define (fits-simm12? n)
  (and (exact-integer? n) (>= n -2048) (<= n 2047)))

(define (canonical-preg x)
  (rv64-canonical-preg
   (cond
     [(lir-preg? x) (lir-preg-name x)]
     [(symbol? x) x]
     [else (error 'emit "not a register: ~s" x)])))

;; ---------------------------------------------------------------------------
;; per-function emitter

(define (emit-function lf layouts)
  (define fn (located-function-function lf))
  (define fname (lir-function-name fn))
  (define fname-sym (as-name fname))
  (define nparams (lir-function-nparams fn))
  (define blocks (lir-function-blocks fn))
  (define slots (lir-function-slots fn))
  (define fl (build-frame-layout fn))
  (define frame-size (frame-layout-size fl))
  (define call-save-map (located-function-call-save-map lf))
  (define exit-label (string->symbol (format "~a__exit" fname-sym)))
  (define overflow-helper-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))

  (define out-rev '())
  (define (emit! item) (set! out-rev (cons item out-rev)))
  (define (emit-list! items) (for ([it (in-list items)]) (emit! it)))
  (define (emit-label! name) (emit! (label-item name)))

  (define deferred-rev '())
  (define (defer! thunk) (set! deferred-rev (cons thunk deferred-rev)))

  (define label-counter 0)
  (define (fresh-label tag)
    (define sym
      (string->symbol (format "~a__~a_~a" fname-sym tag label-counter)))
    (set! label-counter (add1 label-counter))
    sym)

  (define (block-label lbl)
    (string->symbol (format "~a__~a" fname-sym lbl)))

  (define (slot-off sid)
    (frame-slot-offset-of fl sid))

  (define (slot-kind sid)
    (lir-slot-kind (vector-ref slots sid)))

  ;; --- primitive address/load/store helpers --------------------------------

  (define (emit-addr-reg! dst base offset)
    (cond
      [(zero? offset)
       (unless (eq? dst base)
         (emit! (list 'addi dst base 0)))]
      [(fits-simm12? offset)
       (emit! (list 'addi dst base offset))]
      [else
       (unless (not (eq? dst base))
         (error 'emit "emit-addr-reg! cannot clobber base register ~a" base))
       (emit! (list 'li dst offset))
       (emit! (list 'add dst base dst))]))

  (define (emit-load-op! op dst base offset tmp)
    (if (fits-simm12? offset)
        (emit! (list op dst base offset))
        (begin
          (emit-addr-reg! tmp base offset)
          (emit! (list op dst tmp 0)))))

  (define (emit-store-op! op src base offset tmp)
    (if (fits-simm12? offset)
        (emit! (list op offset base src))
        (begin
          (emit-addr-reg! tmp base offset)
          (emit! (list op 0 tmp src)))))

  (define (emit-load-width! width dst base offset tmp)
    (emit-load-op! (load-op-for-width width) dst base offset tmp))

  (define (emit-store-width! width src base offset tmp)
    (emit-store-op! (store-op-for-width width) src base offset tmp))

  (define (emit-load-type! type dst base offset tmp)
    (emit-load-op! (load-op-for-type type) dst base offset tmp))

  (define (emit-store-type! type src base offset tmp)
    (emit-store-op! (store-op-for-type type) src base offset tmp))

  ;; Slot value read/write: 8-byte canonical scalar word.
  (define (load-slot-value! dst sid)
    (define off (slot-off sid))
    (if (fits-simm12? off)
        (emit! (list 'ld dst R-sfp off))
        (begin
          (emit! (list 'li dst off))
          (emit! (list 'add dst R-sfp dst))
          (emit! (list 'ld dst dst 0)))))

  (define (store-slot-value! src sid tmp)
    (define off (slot-off sid))
    (if (fits-simm12? off)
        (emit! (list 'sd off R-sfp src))
        (begin
          (emit! (list 'li tmp off))
          (emit! (list 'add tmp R-sfp tmp))
          (emit! (list 'sd 0 tmp src)))))

  (define (value-operand-to! op scratch)
    (cond
      [(lir-preg? op)
       (define r (canonical-preg op))
       (unless (eq? r scratch)
         (emit! (list 'addi scratch r 0)))
       scratch]
      [(lir-imm? op)
       (emit! (list 'li scratch (lir-imm-value op)))
       scratch]
      [(lir-slot-op? op)
       (load-slot-value! scratch (lir-slot-op-id op))
       scratch]
      [(lir-global-op? op)
       (emit! (list 'la-pcrel scratch (chain (lir-global-op-label op))))
       scratch]
      [(lir-code-ref? op)
       (emit! (list 'la-pcrel scratch
                    (chain (call-desc-label (lir-code-ref-function-id op)))))
       scratch]
      [(lir-label-op? op)
       (emit! (list 'la-pcrel scratch (chain (lir-label-op-label op))))
       scratch]
      [else
       (error 'emit "unsupported value operand: ~s" op)]))

  (define (store-value-operand! dst srcreg tmp)
    (cond
      [(lir-preg? dst)
       (define d (canonical-preg dst))
       (unless (eq? d srcreg)
         (emit! (list 'addi d srcreg 0)))]
      [(lir-slot-op? dst)
       (store-slot-value! srcreg (lir-slot-op-id dst) tmp)]
      [else
       (error 'emit "unsupported destination operand: ~s" dst)]))

  (define (address-operand-to! op scratch)
    (cond
      [(lir-preg? op)
       (define r (canonical-preg op))
       (unless (eq? r scratch)
         (emit! (list 'addi scratch r 0)))
       scratch]
      [(lir-imm? op)
       (emit! (list 'li scratch (lir-imm-value op)))
       scratch]
      [(lir-slot-op? op)
       (define sid (lir-slot-op-id op))
       (if (eq? (slot-kind sid) 'spill)
           ;; A spill slot holding a scalar pointer value: load the value.
           (load-slot-value! scratch sid)
           ;; A normal frame slot used as a place address.
           (emit-addr-reg! scratch R-sfp (slot-off sid)))
       scratch]
      [(lir-global-op? op)
       (emit! (list 'la-pcrel scratch (chain (lir-global-op-label op))))
       scratch]
      [(lir-label-op? op)
       (emit! (list 'la-pcrel scratch (chain (lir-label-op-label op))))
       scratch]
      [(lir-code-ref? op)
       (emit! (list 'la-pcrel scratch
                    (chain (call-desc-label (lir-code-ref-function-id op)))))
       scratch]
      [else
       (error 'emit "unsupported address operand: ~s" op)]))

  (define (emit-copy-bytes-regs! src-reg dst-reg size value-reg tmp-reg)
    (cond
      [(zero? size) (void)]
      [(<= size 64)
       (for ([off (in-range size)])
         (unless (fits-simm12? off)
           (error 'emit "internal copy offset too large"))
         (emit! (list 'addi tmp-reg src-reg off))
         (emit! (list 'lbu value-reg tmp-reg 0))
         (emit! (list 'addi tmp-reg dst-reg off))
         (emit! (list 'sb 0 tmp-reg value-reg)))]
      [else
       (define loop-l (fresh-label "copy"))
       (define end-l (fresh-label "copy_end"))
       (emit! (list 'li tmp-reg size))
       (emit-label! loop-l)
       (emit! (branch-form 'beq tmp-reg R-zero (chain end-l)))
       (emit! (list 'lbu value-reg src-reg 0))
       (emit! (list 'sb 0 dst-reg value-reg))
       (emit! (list 'addi src-reg src-reg 1))
       (emit! (list 'addi dst-reg dst-reg 1))
       (emit! (list 'addi tmp-reg tmp-reg -1))
       (emit! (jump-form (chain loop-l)))
       (emit-label! end-l)]))

  (define (emit-zero-bytes-regs! dst-reg size tmp-reg)
    (cond
      [(zero? size) (void)]
      [(<= size 64)
       (for ([off (in-range size)])
         (emit! (list 'sb off dst-reg R-zero)))]
      [else
       (define loop-l (fresh-label "zero"))
       (define end-l (fresh-label "zero_end"))
       (emit! (list 'li tmp-reg size))
       (emit-label! loop-l)
       (emit! (branch-form 'beq tmp-reg R-zero (chain end-l)))
       (emit! (list 'sb 0 dst-reg R-zero))
       (emit! (list 'addi dst-reg dst-reg 1))
       (emit! (list 'addi tmp-reg tmp-reg -1))
       (emit! (jump-form (chain loop-l)))
       (emit-label! end-l)]))

  ;; --- value normalization / operations ------------------------------------

  (define (normalize-int-reg! reg type)
    (case type
      [(s8)
       (emit! (list 'slli reg reg 56))
       (emit! (list 'srai reg reg 56))]
      [(s16)
       (emit! (list 'slli reg reg 48))
       (emit! (list 'srai reg reg 48))]
      [(s32)
       (emit! (list 'slli reg reg 32))
       (emit! (list 'srai reg reg 32))]
      [(b8)
       (emit! (list 'slli reg reg 56))
       (emit! (list 'srli reg reg 56))]
      [(b16)
       (emit! (list 'slli reg reg 48))
       (emit! (list 'srli reg reg 48))]
      [(b32)
       (emit! (list 'slli reg reg 32))
       (emit! (list 'srli reg reg 32))]
      [else (void)]))

  (define (emit-value-to! op scratch)
    (value-operand-to! op scratch))

  (define (emit-mov! dst src)
    (define (preg-sym o) (canonical-preg o))
    (cond
      [(and (lir-preg? dst) (lir-preg? src))
       (define d (preg-sym dst))
       (define s (preg-sym src))
       (unless (eq? d s) (emit! (list 'addi d s 0)))]
      [(and (lir-preg? dst) (lir-imm? src))
       (emit! (list 'li (preg-sym dst) (lir-imm-value src)))]
      [(and (lir-preg? dst) (lir-slot-op? src))
       (load-slot-value! (preg-sym dst) (lir-slot-op-id src))]
      [(and (lir-slot-op? dst) (lir-preg? src))
       (define s (preg-sym src))
       (define tmp (if (eq? s R-t4) R-t3 R-t4))
       (store-slot-value! s (lir-slot-op-id dst) tmp)]
      [(and (lir-slot-op? dst) (lir-imm? src))
       (emit! (list 'li R-t0 (lir-imm-value src)))
       (store-slot-value! R-t0 (lir-slot-op-id dst)
                          (if (eq? R-t0 R-t4) R-t3 R-t4))]
      [(and (lir-slot-op? dst) (lir-slot-op? src))
       (unless (= (lir-slot-op-id dst) (lir-slot-op-id src))
         (load-slot-value! R-t0 (lir-slot-op-id src))
         (store-slot-value! R-t0 (lir-slot-op-id dst) R-t4))]
      [else
       (error 'emit "unsupported mov operands: ~s -> ~s" src dst)]))

  (define (emit-param! dst index)
    (define p
      (let ([params (frame-layout-params fl)])
        (unless (and (exact-nonnegative-integer? index)
                     (< index (vector-length params)))
          (error 'emit "param index ~a out of range in ~a" index fname))
        (vector-ref params index)))
    (define ty (frame-param-type p))
    (when (rt-aggregate-type? ty)
      (error 'emit "aggregate parameter ~a cannot use lir-param directly in ~a"
             index fname))
    (emit-load-type! ty R-t0 R-sfp (frame-param-offset p) R-t4)
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-const! dst value)
    (cond
      [(lir-preg? dst)
       (emit! (list 'li (canonical-preg dst) value))]
      [(lir-slot-op? dst)
       (emit! (list 'li R-t0 value))
       (store-slot-value! R-t0 (lir-slot-op-id dst) R-t4)]
      [else (error 'emit "bad const destination: ~s" dst)]))

  (define (emit-unop! op type dst src)
    (emit-value-to! src R-t0)
    (case op
      [(neg) (emit! (list 'sub R-t0 R-zero R-t0))]
      [(bnot) (emit! (list 'xori R-t0 R-t0 -1))]
      [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
      [else (error 'emit "unsupported unary op ~a" op)])
    (when (and (memq op '(neg bnot)) (int-type? type))
      (normalize-int-reg! R-t0 type))
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-binop! op type dst a b)
    (emit-value-to! a R-t0)
    (emit-value-to! b R-t1)
    (define unsigned? (unsigned-int-type? type))
    (when (memq op '(shl shr sar))
      (define w (int-width-bits type))
      (when (< w 64)
        (emit! (list 'li R-t3 (sub1 w)))
        (emit! (list 'and R-t1 R-t1 R-t3))))
    (case op
      [(+) (emit! (list 'add R-t0 R-t0 R-t1))]
      [(-) (emit! (list 'sub R-t0 R-t0 R-t1))]
      [(*) (emit! (list 'mul R-t0 R-t0 R-t1))]
      [(/) (emit! (list (if unsigned? 'divu 'div) R-t0 R-t0 R-t1))]
      [(rem) (emit! (list (if unsigned? 'remu 'rem) R-t0 R-t0 R-t1))]
      [(band land) (emit! (list 'and R-t0 R-t0 R-t1))]
      [(bor lor) (emit! (list 'or R-t0 R-t0 R-t1))]
      [(bxor) (emit! (list 'xor R-t0 R-t0 R-t1))]
      [(=)
       (emit! (list 'sub R-t0 R-t0 R-t1))
       (emit! (list 'sltiu R-t0 R-t0 1))]
      [(!=)
       (emit! (list 'sub R-t0 R-t0 R-t1))
       (emit! (list 'sltu R-t0 R-zero R-t0))]
      [(<) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t0 R-t1))]
      [(<=)
       (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t1 R-t0))
       (emit! (list 'xori R-t0 R-t2 1))]
      [(>) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t1 R-t0))]
      [(>=)
       (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t0 R-t1))
       (emit! (list 'xori R-t0 R-t2 1))]
      [(shl) (emit! (list 'sll R-t0 R-t0 R-t1))]
      [(shr) (emit! (list 'srl R-t0 R-t0 R-t1))]
      [(sar) (emit! (list (if unsigned? 'srl 'sra) R-t0 R-t0 R-t1))]
      [else (error 'emit "unsupported binary op ~a" op)])
    (when (and (memq op '(+ - * / rem band bor bxor shl shr sar))
               (int-type? type))
      (normalize-int-reg! R-t0 type))
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-cast! op src-type dst-type dst src)
    (emit-value-to! src R-t0)
    (case op
      [(truncate zext sext)
       (when (int-type? dst-type)
         (normalize-int-reg! R-t0 dst-type))]
      [(bitcast)
       (when (int-type? dst-type)
         (normalize-int-reg! R-t0 dst-type))]
      [else (error 'emit "unsupported cast op ~a" op)])
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-load! type dst addr offset)
    (address-operand-to! addr R-t0)
    (emit-load-type! type R-t1 R-t0 offset R-t4)
    (store-value-operand! dst R-t1 R-t3))

  (define (emit-store! type value addr offset)
    (emit-value-to! value R-t1)
    (address-operand-to! addr R-t0)
    (emit-store-type! type R-t1 R-t0 offset R-t4))

  (define (emit-global-load! dst gname type)
    (emit! (list 'la-pcrel R-t0 (chain gname)))
    (emit-load-type! type R-t1 R-t0 0 R-t4)
    (store-value-operand! dst R-t1 R-t3))

  (define (emit-global-store! gname value type)
    (emit-value-to! value R-t1)
    (emit! (list 'la-pcrel R-t0 (chain gname)))
    (emit-store-type! type R-t1 R-t0 0 R-t4))

  (define (emit-addr-of! dst target)
    (cond
      [(lir-slot-op? target)
       (emit-addr-reg! R-t0 R-sfp (slot-off (lir-slot-op-id target)))]
      [(lir-global-op? target)
       (emit! (list 'la-pcrel R-t0 (chain (lir-global-op-label target))))]
      [(lir-label-op? target)
       (emit! (list 'la-pcrel R-t0 (chain (lir-label-op-label target))))]
      [(lir-code-ref? target)
       (emit! (list 'la-pcrel R-t0
                    (chain (call-desc-label (lir-code-ref-function-id target)))))]
      [else
       (error 'emit "unsupported addr-of target: ~s" target)])
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-copy-bytes-inst! dst-addr src-addr size)
    (address-operand-to! src-addr R-t1)
    (address-operand-to! dst-addr R-t4)
    (emit-copy-bytes-regs! R-t1 R-t4 size R-t0 R-t2))
  (define (emit-zero-bytes-inst! dst-addr size)
    (address-operand-to! dst-addr R-t1)
    (emit-zero-bytes-regs! R-t1 size R-t2))

  (define (emit-copy-args-to-frame! args sret callee-fl frame-base-reg)
    ;; Source frame is still R-sfp (old); frame-base-reg is the new callee frame.
    (define nargs (vector-length args))
    (for ([a (in-vector args)] [i (in-naturals)])
      (define param-off (frame-source-param-offset callee-fl i))
      (cond
        [(lir-call-arg-raw? a)
         (define op (lir-call-arg-raw-operand a))
         (define width (lir-call-arg-raw-width a))
         (value-operand-to! op R-t0)
         (emit-store-width! width R-t0 frame-base-reg param-off R-t4)]
        [(lir-call-arg-aggregate? a)
         (define op (lir-call-arg-aggregate-addr-operand a))
         (define size (lir-call-arg-aggregate-size a))
         ;; Source pointer into R-t1, destination pointer into R-t4.
         (address-operand-to! op R-t1)
         (emit-addr-reg! R-t4 frame-base-reg param-off)
         (define copy-tmp (if (eq? frame-base-reg R-t2) R-t3 R-t2))
         (emit-copy-bytes-regs! R-t1 R-t4 size R-t0 copy-tmp)]
        [else (error 'emit "invalid call arg ~s" a)]))
    (when sret
      (define sret-off (frame-sret-offset callee-fl))
      (unless sret-off
        (error 'emit "callee ~a has no hidden sret slot"
               (frame-layout-name callee-fl)))
      (value-operand-to! sret R-t0)
      (emit-store-width! 8 R-t0 frame-base-reg sret-off R-t4)))

  (define (emit-call-save! save-pairs)
    (for ([p (in-list save-pairs)])
      (define preg (rv64-canonical-preg (car p)))
      (define sid (cdr p))
      (emit-store-width! 8 preg R-sfp (slot-off sid) R-t4)))

  (define (emit-call-restore! save-pairs)
    (for ([p (in-list save-pairs)])
      (define preg (rv64-canonical-preg (car p)))
      (define sid (cdr p))
      (emit-load-width! 8 preg R-sfp (slot-off sid) R-t4)))

  ;; Dynamic call-ptr frame setup helpers.  R-t2 is the frame base and must be
  ;; preserved by the copy helpers; the target descriptor pointer is reloaded
  ;; from its operand whenever needed (caller frame is still R-sfp until the
  ;; final frame switch).  R-t3/R-t4/R-t0/R-t1 are scratch.
  (define (load-call-ptr-desc! target reg)
    (value-operand-to! target reg))

  (define (emit-desc-field-to! dst desc-reg field-index tmp)
    ;; field-index 0=entry offset, 1=frame-size, 2+i=param i offset.
    (define off (if (< field-index 2)
                    (* 8 field-index)
                    (+ 16 (* 8 (- field-index 2)))))
    (emit-load-type! 'addr dst desc-reg off tmp))

  (define (emit-copy-call-ptr-args-to-frame! target args sret frame-base-reg)
    ;; Precondition: frame-base-reg = R-t2.  Each arg's destination offset is
    ;; read from the call descriptor param table.
    (define nargs (vector-length args))
    (for ([a (in-vector args)] [i (in-naturals)])
      (load-call-ptr-desc! target R-t3)
      (emit-desc-field-to! R-t4 R-t3 (+ i 2) R-t1)
      (emit! (list 'add R-t4 frame-base-reg R-t4))
      (cond
        [(lir-call-arg-raw? a)
         (define op (lir-call-arg-raw-operand a))
         (define width (lir-call-arg-raw-width a))
         (value-operand-to! op R-t0)
         (emit-store-width! width R-t0 R-t4 0 R-t1)]
        [(lir-call-arg-aggregate? a)
         (define op (lir-call-arg-aggregate-addr-operand a))
         (define size (lir-call-arg-aggregate-size a))
         (address-operand-to! op R-t1)
         (emit-copy-bytes-regs! R-t1 R-t4 size R-t0 R-t3)]
        [else (error 'emit "invalid call arg ~s" a)]))
    (when sret
      ;; Hidden sret follows the source parameters in the descriptor table.
      (load-call-ptr-desc! target R-t3)
      (emit-desc-field-to! R-t4 R-t3 (+ nargs 2) R-t1)
      (emit! (list 'add R-t4 frame-base-reg R-t4))
      (value-operand-to! sret R-t0)
      (emit-store-width! 8 R-t0 R-t4 0 R-t1)))

  (define (emit-call-ptr-entry-and-jump! target frame-base-reg)
    ;; entry = descriptor + mem64[descriptor + 0]
    (load-call-ptr-desc! target R-t0)
    (emit! (list 'ld R-t1 R-t0 0))
    (emit! (list 'add R-t1 R-t0 R-t1))
    (emit! (list 'addi R-sfp frame-base-reg 0))
    (emit! (list 'jalr R-zero R-t1 0)))

  (define (emit-call-ptr-flow! target args sret save-pairs
                               ret-l overflow-l cont-l on-return!)
    ;; Read descriptor frame size and perform the dynamic stack check.
    (emit-call-save! save-pairs)
    (load-call-ptr-desc! target R-t0)
    (emit-desc-field-to! R-t1 R-t0 1 R-t4) ; callee frame size
    (emit-addr-reg! R-t2 R-sfp frame-size) ; new frame base
    (emit! (list 'add R-t3 R-t2 R-t1))
    (emit! (branch-form 'bltu R-slim R-t3 (chain overflow-l)))

    ;; Fast path: build callee frame at R-t2.
    (emit! (list 'la-pcrel R-t0 (chain ret-l)))
    (emit-store-width! 8 R-t0 R-t2 abi-frame-return-offset R-t4)
    (emit! (list 'sub R-t1 R-sfp R-seg))
    (emit-store-width! 8 R-t1 R-t2 abi-frame-parent-offset R-t4)
    (emit-copy-call-ptr-args-to-frame! target args sret R-t2)
    (emit-call-ptr-entry-and-jump! target R-t2)

    (emit-label! ret-l)
    (emit-call-restore! save-pairs)
    (on-return!)

    (defer!
     (lambda ()
       (emit-label! overflow-l)
       (emit! (list 'la-pcrel R-t4 (chain cont-l)))
       (emit! (jump-form (chain overflow-helper-label)))
       (emit-label! cont-l)
       ;; R-t1 = new segment base from overflow helper; old R-sfp/R-seg
       ;; still describe the caller frame/segment.
       (emit! (list 'addi R-t2 R-t1 0))
       (emit! (list 'la-pcrel R-t3 (chain ret-l)))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit-init-segment-header! R-t2 R-seg R-t3 R-t0)
       (emit-situate-segment! R-t2)
       (emit! (list 'li R-t3 abi-segment-first-frame-offset))
       (emit! (list 'add R-t2 R-t2 R-t3))
       (emit! (list 'la-pcrel R-t0 (chain ret-l)))
       (emit-store-width! 8 R-t0 R-t2 abi-frame-return-offset R-t4)
       (emit-store-width! 8 R-zero R-t2 abi-frame-parent-offset R-t4)
       (emit-copy-call-ptr-args-to-frame! target args sret R-t2)
       (emit-call-ptr-entry-and-jump! target R-t2))))

  (define (emit-call-ptr! inst bi ii)
    (define dst (lir-call-ptr-dst inst))
    (define target (lir-call-ptr-target inst))
    (define args (lir-call-ptr-args inst))
    (define sret (lir-call-ptr-sret inst))
    (define save-pairs (hash-ref call-save-map (cons bi ii) '()))
    (emit-call-ptr-flow! target args sret save-pairs
                         (fresh-label "ret")
                         (fresh-label "ovf")
                         (fresh-label "ovfc")
                         (lambda ()
                           (when dst
                             (store-value-operand! dst R-rv R-t3)))))

  (define (emit-direct-call-flow! callee args sret save-pairs
                                  ret-l overflow-l cont-l on-return!)
    (define callee-fl
      (hash-ref layouts callee
                (lambda ()
                  (error 'emit "unknown direct callee ~a in ~a" callee fname))))
    (define callee-frame-size (frame-layout-size callee-fl))

    ;; Save caller-live registers before changing sfp.
    (emit-call-save! save-pairs)

    ;; Fast-path stack check: sfp + caller_frame_size + callee_frame_size <= slim
    (emit-addr-reg! R-t2 R-sfp frame-size)
    (emit! (list 'li R-t3 callee-frame-size))
    (emit! (list 'add R-t4 R-t2 R-t3))
    (emit! (branch-form 'bltu R-slim R-t4 (chain overflow-l)))

    ;; Fast path: build callee frame at R-t2.
    (emit! (list 'la-pcrel R-t0 (chain ret-l)))
    (emit-store-width! 8 R-t0 R-t2 abi-frame-return-offset R-t4)
    (emit! (list 'sub R-t1 R-sfp R-seg))
    (emit-store-width! 8 R-t1 R-t2 abi-frame-parent-offset R-t4)
    (emit-copy-args-to-frame! args sret callee-fl R-t2)
    (emit! (list 'addi R-sfp R-t2 0))
    (emit! (jump-form (chain callee)))

    ;; Return point in caller frame.
    (emit-label! ret-l)
    (emit-call-restore! save-pairs)
    (on-return!)

    ;; Overflow stub allocated after the function body.
    (defer!
     (lambda ()
       (emit-label! overflow-l)
       (emit! (list 'la-pcrel R-t4 (chain cont-l)))
       (emit! (jump-form (chain overflow-helper-label)))
       (emit-label! cont-l)
       ;; R-t1 = new segment base; R-sfp/R-seg still old caller.
       (emit! (list 'addi R-t2 R-t1 0)) ; new segment base
       (emit! (list 'la-pcrel R-t3 (chain ret-l)))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit-init-segment-header! R-t2 R-seg R-t3 R-t0)
       (emit-situate-segment! R-t2)
       ;; Frame base at newseg + first_frame_offset.
       (emit! (list 'li R-t3 abi-segment-first-frame-offset))
       (emit! (list 'add R-t3 R-t2 R-t3))
       (emit! (list 'la-pcrel R-t0 (chain ret-l)))
       (emit-store-width! 8 R-t0 R-t3 abi-frame-return-offset R-t4)
       (emit-store-width! 8 R-zero R-t3 abi-frame-parent-offset R-t4)
       (emit-copy-args-to-frame! args sret callee-fl R-t3)
       (emit! (list 'addi R-sfp R-t3 0))
       (emit! (jump-form (chain callee))))))

  (define (emit-call! inst bi ii)
    (define dst (lir-call-dst inst))
    (emit-direct-call-flow!
     (lir-call-callee inst) (lir-call-args inst) (lir-call-sret inst)
     (hash-ref call-save-map (cons bi ii) '())
     (fresh-label "ret") (fresh-label "ovf") (fresh-label "ovfc")
     (lambda ()
       (when dst
         (store-value-operand! dst R-rv R-t3)))))

  (define (emit-init-segment-header! newseg link-reg ur-ret-reg ur-parent-reg)
    (emit-store-op! 'sd link-reg newseg abi-segment-link-offset R-t1)
    (emit-store-op! 'sd R-zero newseg abi-segment-owner-offset R-t1)
    (emit! (list 'li R-t1 rv64-segment-size))
    (emit-store-op! 'sd R-t1 newseg abi-segment-limit-offset R-t0)
    (emit-store-op! 'sd R-zero newseg abi-segment-used-offset R-t0)
    (emit-store-op! 'sd R-zero newseg abi-segment-flags-offset R-t0)
    (emit-store-op! 'sd ur-ret-reg newseg abi-segment-ur-ret-addr-offset R-t0)
    (emit-store-op! 'sd ur-parent-reg newseg abi-segment-ur-parent-sfp-offset R-t0)
    (emit-store-op! 'sd R-zero newseg abi-segment-reserved-offset R-t0))

  (define (emit-situate-segment! newseg)
    (emit! (list 'addi R-seg newseg 0))
    (emit! (list 'li R-t0 rv64-segment-size))
    (emit! (list 'add R-slim newseg R-t0)))

  (define (emit-asm-instruction! ins)
    (define op (lir-asm-instr-op ins))
    (define raw-ops (lir-asm-instr-operands ins))
    (define ops
      (for/list ([o (in-vector raw-ops)])
        (cond
          [(and (symbol? o) (riscv64-register-name? o))
           (rv64-canonical-preg o)]
          [(symbol? o) o]
          [else o])))
    (cond
      [(eq? op 'load)
       (unless (= (length ops) 4)
         (error 'emit "bad structured asm load: ~s" ops))
       (define width (car ops))
       (define base (cadr ops))
       (define offset (caddr ops))
       (define dst (cadddr ops))
       (emit! (list (case width [(1) 'lb] [(2) 'lh] [(4) 'lw]
                             [(8) 'ld]
                             [else (error 'emit "bad asm load width ~s" width)])
                    dst base offset))]
      [(eq? op 'store)
       (unless (= (length ops) 4)
         (error 'emit "bad structured asm store: ~s" ops))
       (define width (car ops))
       (define base (cadr ops))
       (define offset (caddr ops))
       (define value (cadddr ops))
       (emit! (list (case width [(1) 'sb] [(2) 'sh] [(4) 'sw]
                             [(8) 'sd]
                             [else (error 'emit "bad asm store width ~s" width)])
                    offset base value))]
      [else
       (emit! (cons op ops))]))

  ;; --- tail calls ----------------------------------------------------------

  (define (tail-args-in-place-safe? args sret)
    (define (safe-operand? op)
      (or (lir-preg? op) (lir-imm? op)))
    (and (for/and ([a (in-vector args)])
           (and (lir-call-arg-raw? a)
                (safe-operand? (lir-call-arg-raw-operand a))))
         (or (not sret) (safe-operand? sret))))

  (define (emit-tailcall-direct! inst)
    (define callee (term-tailcall-callee inst))
    (define args (term-tailcall-args inst))
    (define sret (term-tailcall-sret inst))
    (define callee-fl
      (hash-ref layouts callee
                (lambda ()
                  (error 'emit "unknown direct tailcallee ~a in ~a"
                         callee fname))))
    (if (tail-args-in-place-safe? args sret)
        ;; In-place reuse of the current frame (header stays intact); raw
        ;; register/immediate sources cannot alias the destination param slots.
        (let ([callee-frame-size (frame-layout-size callee-fl)]
              [overflow-l (fresh-label "tovf")]
              [cont-l (fresh-label "tovfc")]
              [edge-l (fresh-label "tovfe")]
              [join-l (fresh-label "tovfj")])
          ;; Stack check: sfp + callee_frame_size <= slim
          (emit! (list 'li R-t3 callee-frame-size))
          (emit! (list 'add R-t4 R-sfp R-t3))
          (emit! (branch-form 'bltu R-slim R-t4 (chain overflow-l)))
          (emit-copy-args-to-frame! args sret callee-fl R-sfp)
          (emit! (jump-form (chain callee)))
          (defer!
           (lambda ()
             (emit-label! overflow-l)
             (emit! (list 'la-pcrel R-t4 (chain cont-l)))
             (emit! (jump-form (chain overflow-helper-label)))
             (emit-label! cont-l)
             ;; R-t1 = new segment base; chain this tail call's return to the
             ;; current frame's caller (or the enclosing segment's underflow).
             (emit! (list 'addi R-t2 R-t1 0))
             (emit! (list 'ld R-t0 R-sfp abi-frame-parent-offset))
             (emit! (branch-form 'beq R-t0 R-zero (chain edge-l)))
             (emit! (list 'addi R-t4 R-seg 0))
             (emit! (list 'ld R-t3 R-sfp abi-frame-return-offset))
             (emit! (jump-form (chain join-l)))
             (emit-label! edge-l)
             (emit! (list 'ld R-t4 R-seg abi-segment-link-offset))
             (emit! (list 'ld R-t3 R-seg abi-segment-ur-ret-addr-offset))
             (emit! (list 'ld R-t0 R-seg abi-segment-ur-parent-sfp-offset))
             (emit-label! join-l)
             (emit-init-segment-header! R-t2 R-t4 R-t3 R-t0)
             (emit-situate-segment! R-t2)
             (emit! (list 'li R-t1 abi-segment-first-frame-offset))
             (emit! (list 'add R-t1 R-t2 R-t1))
             (emit-store-width! 8 R-t3 R-t1 abi-frame-return-offset R-t4)
             (emit-store-width! 8 R-zero R-t1 abi-frame-parent-offset R-t4)
             (emit-copy-args-to-frame! args sret callee-fl R-t1)
             (emit! (list 'addi R-sfp R-t1 0))
             (emit! (jump-form (chain callee))))))
        ;; Conservative fallback: ordinary call + return preserves semantics.
        (emit-direct-call-flow!
         callee args sret '()
         (fresh-label "tret") (fresh-label "tovfcall") (fresh-label "tovfcont")
         (lambda ()
           (emit! (jump-form (chain exit-label)))))))

  (define (emit-tailcall-ptr! inst)
    (define target (term-tailcall-ptr-target inst))
    (define args (term-tailcall-ptr-args inst))
    (define sret (term-tailcall-ptr-sret inst))
    ;; v1 allows the conservative indirect tailcall form: ordinary call-ptr
    ;; followed by the current function's return sequence.
    (emit-call-ptr-flow!
     target args sret '()
     (fresh-label "tret") (fresh-label "tovfcall") (fresh-label "tovfcont")
     (lambda ()
       (emit! (jump-form (chain exit-label))))))

  (define (emit-instr! inst bi ii)
    (cond
      [(lir-param? inst)
       (emit-param! (lir-param-dst inst) (lir-param-index inst))]
      [(lir-const? inst)
       (emit-const! (lir-const-dst inst) (lir-const-value inst))]
      [(lir-mov? inst)
       (emit-mov! (lir-mov-dst inst) (lir-mov-src inst))]
      [(lir-unop? inst)
       (emit-unop! (lir-unop-op inst) (lir-unop-type inst)
                   (lir-unop-dst inst) (lir-unop-src inst))]
      [(lir-binop? inst)
       (emit-binop! (lir-binop-op inst) (lir-binop-type inst)
                    (lir-binop-dst inst) (lir-binop-a inst)
                    (lir-binop-b inst))]
      [(lir-cast? inst)
       (emit-cast! (lir-cast-op inst)
                   (lir-cast-src-type inst) (lir-cast-dst-type inst)
                   (lir-cast-dst inst) (lir-cast-src inst))]
      [(lir-load? inst)
       (emit-load! (lir-load-type inst) (lir-load-dst inst)
                   (lir-load-addr inst) (lir-load-offset inst))]
      [(lir-store? inst)
       (emit-store! (lir-store-type inst) (lir-store-value inst)
                    (lir-store-addr inst) (lir-store-offset inst))]
      [(lir-global-load? inst)
       (emit-global-load! (lir-global-load-dst inst)
                          (lir-global-load-global inst)
                          (lir-global-load-type inst))]
      [(lir-global-store? inst)
       (emit-global-store! (lir-global-store-global inst)
                           (lir-global-store-value inst)
                           (lir-global-store-type inst))]
      [(lir-addr-of? inst)
       (emit-addr-of! (lir-addr-of-dst inst) (lir-addr-of-target inst))]
      [(lir-copy-bytes? inst)
       (emit-copy-bytes-inst! (lir-copy-bytes-dst-addr inst)
                              (lir-copy-bytes-src-addr inst)
                              (lir-copy-bytes-size inst))]
      [(lir-zero-bytes? inst)
       (emit-zero-bytes-inst! (lir-zero-bytes-dst-addr inst)
                              (lir-zero-bytes-size inst))]
      [(lir-call? inst)
       (emit-call! inst bi ii)]
      [(lir-call-ptr? inst)
       (emit-call-ptr! inst bi ii)]
      [(lir-asm? inst)
       (define desc (lir-asm-desc inst))
       (for ([ri (in-vector (lir-asm-descriptor-instrs desc))])
         (emit-asm-instruction! ri))]
      [else
       (error 'emit "unsupported instruction: ~s" inst)]))

  (define (emit-term! term)
    (cond
      [(term-jump? term)
       (emit! (jump-form (chain (block-label (term-jump-target term)))))]
      [(term-branch? term)
       (emit-value-to! (term-branch-a term) R-t0)
       (emit-value-to! (term-branch-b term) R-t1)
       (emit! (branch-form (term-branch-op term) R-t0 R-t1
                           (chain (block-label (term-branch-true-label term)))))
       (emit! (jump-form (chain (block-label (term-branch-false-label term)))))]
      [(term-ret? term)
       (define v (term-ret-value term))
       (if v
           (emit-value-to! v R-rv)
           (emit! (list 'li R-rv 0)))
       (emit! (jump-form (chain exit-label)))]
      [(term-unreachable? term)
       (emit! '(ebreak))]
      [(term-tailcall? term)
       (emit-tailcall-direct! term)]
      [(term-tailcall-ptr? term)
       (emit-tailcall-ptr! term)]
      [else
       (error 'emit "unsupported terminator: ~s" term)]))

  ;; -------------------------------------------------------------------------
  ;; main function emission

  (emit-label! fname-sym)
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (emit-label! (block-label (lir-block-label b)))
    (for ([inst (in-vector (lir-block-instrs b))] [ii (in-naturals)])
      (emit-instr! inst bi ii))
    (emit-term! (lir-block-term b)))

  ;; Deferred overflow stubs in encounter order.
  (for ([thunk (in-list (reverse deferred-rev))])
    (thunk))

  ;; Function return sequence.
  (emit-label! exit-label)
  (emit-call-restore! '()) ; no-op; keeps symmetry
  (emit-load-type! 'addr R-t0 R-sfp abi-frame-return-offset R-t4)
  (emit-load-type! 'addr R-t1 R-sfp abi-frame-parent-offset R-t4)
  (emit! (branch-form 'beq R-t1 R-zero (chain underflow-label)))
  (emit! (list 'add R-sfp R-seg R-t1))
  (emit! (list 'jalr R-zero R-t0 0))

  (reverse out-rev))

;; ---------------------------------------------------------------------------
;; program emission

(define (validate-located-program! functions layouts)
  (for ([lf (in-vector functions)])
    (define fn (located-function-function lf))
    (define fname (lir-function-name fn))
    (define fl (hash-ref layouts fname))
    (when (> (frame-layout-size fl) (- rv64-segment-size
                                     abi-segment-first-frame-offset))
      (error 'emit "function ~a frame size ~a exceeds segment capacity"
             fname (frame-layout-size fl)))
    (for ([b (in-vector (lir-function-blocks fn))])
      (for ([inst (in-vector (lir-block-instrs b))])
        (when (lir-call? inst)
          (unless (hash-has-key? layouts (lir-call-callee inst))
            (error 'emit "unknown callee ~a in ~a"
                   (lir-call-callee inst) fname)))))))

(define (global->rich-items g)
  (define label (as-name (lir-global-label g)))
  (define size (lir-global-size g))
  (define align (lir-global-align g))
  (define init (lir-global-init g))
  (define bytes-list
    (cond
      [(or (eq? init 'zero) (eq? init 'runtime) (not init))
       (for/list ([_ (in-range size)]) 0)]
      [(and (pair? init) (eq? (car init) 'bytes))
       (for/list ([b (in-list (cdr init))]) b)]
      [(and (pair? init) (eq? (car init) 'imm))
       (let ([v (cadr init)])
         (for/list ([i (in-range size)])
           (bitwise-and (arithmetic-shift v (- (* 8 i))) #xFF)))]
      [(exact-integer? init)
       (for/list ([i (in-range size)])
         (bitwise-and (arithmetic-shift init (- (* 8 i))) #xFF))]
      [(bytes? init)
       (for/list ([b (in-bytes init)]) b)]
      [else
       (error 'emit "unsupported global initializer for ~a: ~s" label init)]))
  (append
   (list (list 'align align)
         (list 'label label))
   (if (and (> size 0) (andmap zero? bytes-list))
       (list (list 'fill size 0))
       (list (cons 'bytes bytes-list)))))

(define (emit-located-program program)
  (unless (located-program? program)
    (error 'emit "expected located-program, got ~s" program))
  (define functions (located-program-functions program))
  (define layouts
    (for/hash ([lf (in-vector functions)])
      (define fn (located-function-function lf))
      (define fl (build-frame-layout fn))
      (values (lir-function-name fn) fl)))
  (validate-located-program! functions layouts)

  (define body-items
    (append*
     (for/list ([lf (in-vector functions)])
       (emit-function lf layouts))))

  ;; Globals split into rich data sections and hole/bss core items.
  (define data-entries
    (for/list ([g (in-vector (located-program-globals program))]
               #:when (memq (lir-global-section g) '(data rodata)))
      g))
  (define data-rich-data
    (let ([gs (filter (lambda (g) (eq? (lir-global-section g) 'data))
                      data-entries)])
      (if (null? gs)
          '()
          (append
           (list (list 'label 'rt_data_start))
           (append* (for/list ([g (in-list gs)]) (global->rich-items g)))))))
  (define data-labels
    (if (null? data-rich-data)
        '()
        (let ([gs (filter (lambda (g) (eq? (lir-global-section g) 'data))
                          data-entries)])
          (append (list (list 'rt_data_start))
                  (for/list ([g (in-list gs)])
                    (list (as-name (lir-global-label g))))))))
  (define rodata-globals
    (filter (lambda (g) (eq? (lir-global-section g) 'rodata))
            data-entries))
  (define descriptor-entries
    (for/list ([lf (in-vector functions)])
      (define fn (located-function-function lf))
      (define name (lir-function-name fn))
      (list (call-desc-label name)
            (call-desc-rich-items name name (hash-ref layouts name)))))
  (define rodata-rich-data
    (if (and (null? rodata-globals) (null? descriptor-entries))
        '()
        (append
         (list (list 'label 'rt_rodata_start))
         (append* (for/list ([g (in-list rodata-globals)])
                    (global->rich-items g)))
         (append* (for/list ([e (in-list descriptor-entries)])
                    (cadr e))))))
  (define rodata-labels
    (if (null? rodata-rich-data)
        '()
        (append
         (list (list 'rt_rodata_start))
         (for/list ([g (in-list rodata-globals)])
           (list (as-name (lir-global-label g))))
         (for/list ([e (in-list descriptor-entries)])
           (list (car e))))))

  ;; BSS: every non-data/rodata global plus the stack segment cursor.
  (define bss-globals
    (for/list ([g (in-vector (located-program-globals program))]
               #:unless (memq (lir-global-section g) '(data rodata)))
      g))
  (define bss-items
    (append
     (list (label-item 'rt_bss_start))
     (append* (for/list ([g (in-list bss-globals)])
                (define label (as-name (lir-global-label g)))
                (define size (lir-global-size g))
                (append
                 (list (list 'align (lir-global-align g))
                       (list 'label label))
                 (if (> size 0) (list (list 'reserve size)) '()))))
     (list (list 'align 8)
           (list 'label 'rt_segment_cursor)
           (list 'reserve 8)
           (list 'label 'rt_arena_cursor)
           (list 'reserve 8)
           (list 'label 'rt_bss_end))))
  (define bss-labels
    (append
     (list (list 'rt_bss_start))
     (for/list ([g (in-list bss-globals)])
       (list (as-name (lir-global-label g))))
     (list (list 'rt_segment_cursor)
           (list 'rt_arena_cursor)
           (list 'rt_bss_end))))

  ;; Boot / halt / stack helpers.
  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  (define stack-fail-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))
  (define entry-sym (as-name (located-program-entry program)))
  (define stack-addr rv64-boot-stack-address)
  (define stack-limit rv64-boot-stack-limit)

  ;; Boot must guarantee BSS is zero before %rt-start, independent of loader
  ;; behavior.  Clear [rt_bss_start, rt_bss_end).
  (define boot-bss-clear
    `((la-pcrel ,R-t2 (rt_bss_start))
      (la-pcrel ,R-t1 (rt_bss_end))
      (label rt_bss_zero_loop)
      (branch-jal beq ,R-t2 ,R-t1 (rt_bss_zero_done))
      (sb 0 ,R-t2 ,R-zero)
      (addi ,R-t2 ,R-t2 1)
      ,(jump-form (chain 'rt_bss_zero_loop))
      (label rt_bss_zero_done)))
  (define boot-items
    (append
     (list (list 'label boot-label))
     boot-bss-clear
     `((li ,R-t0 ,stack-addr)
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
      (la-pcrel ,R-t2 ,(chain halt-label))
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
      (la-pcrel ,R-t1 ,(chain 'rt_segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      (li ,R-t0 ,rv64-arena-start)
      (la-pcrel ,R-t1 ,(chain 'rt_arena_cursor))
      (sd 0 ,R-t1 ,R-t0)
      ,(jump-form (chain entry-sym)))))

  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form (chain halt-label))))

  (define overflow-ok-l 'rt_stack_overflow_ok)
  (define overflow-helper-items
    `((label ,stack-fail-label)
      (la-pcrel ,R-t0 ,(chain 'rt_segment_cursor))
      (ld ,R-t0 ,R-t0 0)
      (li ,R-t2 ,rv64-segment-size)
      (add ,R-t3 ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-segment-arena-end)
      ,(branch-form 'bgeu R-t1 R-t3 (chain overflow-ok-l))
      (li ,R-rv 255)
      ,(jump-form (chain halt-label))
      (label ,overflow-ok-l)
      (la-pcrel ,R-t1 ,(chain 'rt_segment_cursor))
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

  ;; Runtime helper subset (standard raw frame protocol: 16B header, params at
  ;; sfp+16/24/32; scratch t0..t4 only; return via the normal frame exit).
  (define (helper-exit-items)
    (list (list 'ld R-t0 R-sfp abi-frame-return-offset)
          (list 'ld R-t1 R-sfp abi-frame-parent-offset)
          (branch-form 'beq R-t1 R-zero (chain underflow-label))
          (list 'add R-sfp R-seg R-t1)
          (list 'jalr R-zero R-t0 0)))

  (define memset-items
    (append
     (list (list 'label (runtime-label 'memset))
           (list 'ld R-t0 R-sfp 32) ; n
           (list 'ld R-t1 R-sfp 16) ; dst
           (list 'ld R-t2 R-sfp 24) ; byte
           (list 'ld R-rv R-sfp 16) ; return dst
           (list 'label 'rt_memset_loop)
           (branch-form 'beq R-t0 R-zero (chain 'rt_memset_done))
           (list 'sb 0 R-t1 R-t2)
           (list 'addi R-t1 R-t1 1)
           (list 'addi R-t0 R-t0 -1)
           (jump-form (chain 'rt_memset_loop) R-t3)
           (list 'label 'rt_memset_done))
     (helper-exit-items)))

  (define memcpy-items
    (append
     (list (list 'label (runtime-label 'memcpy))
           (list 'ld R-t0 R-sfp 32) ; n
           (list 'ld R-t1 R-sfp 16) ; dst
           (list 'ld R-t2 R-sfp 24) ; src
           (list 'ld R-rv R-sfp 16) ; return dst
           (list 'label 'rt_memcpy_loop)
           (branch-form 'beq R-t0 R-zero (chain 'rt_memcpy_done))
           (list 'lbu R-t4 R-t2 0)
           (list 'sb 0 R-t1 R-t4)
           (list 'addi R-t1 R-t1 1)
           (list 'addi R-t2 R-t2 1)
           (list 'addi R-t0 R-t0 -1)
           (jump-form (chain 'rt_memcpy_loop) R-t3)
           (list 'label 'rt_memcpy_done))
     (helper-exit-items)))

  (define memmove-items
    (append
     (list (list 'label (runtime-label 'memmove))
           (list 'ld R-t0 R-sfp 32) ; n
           (list 'ld R-t1 R-sfp 16) ; dst
           (list 'ld R-t2 R-sfp 24) ; src
           (list 'ld R-rv R-sfp 16) ; return dst
           (branch-form 'beq R-t0 R-zero (chain 'rt_memmove_done))
           (branch-form 'bltu R-t1 R-t2 (chain 'rt_memmove_forward))
           (list 'add R-t3 R-t2 R-t0)
           (branch-form 'bgeu R-t1 R-t3 (chain 'rt_memmove_forward))
           ;; overlapping with dst > src: copy backward
           (list 'add R-t1 R-t1 R-t0)
           (list 'add R-t2 R-t2 R-t0)
           (list 'label 'rt_memmove_back_loop)
           (branch-form 'beq R-t0 R-zero (chain 'rt_memmove_done))
           (list 'addi R-t1 R-t1 -1)
           (list 'addi R-t2 R-t2 -1)
           (list 'lbu R-t4 R-t2 0)
           (list 'sb 0 R-t1 R-t4)
           (list 'addi R-t0 R-t0 -1)
           (jump-form (chain 'rt_memmove_back_loop) R-t3)
           (list 'label 'rt_memmove_forward)
           (list 'label 'rt_memmove_fwd_loop)
           (branch-form 'beq R-t0 R-zero (chain 'rt_memmove_done))
           (list 'lbu R-t4 R-t2 0)
           (list 'sb 0 R-t1 R-t4)
           (list 'addi R-t1 R-t1 1)
           (list 'addi R-t2 R-t2 1)
           (list 'addi R-t0 R-t0 -1)
           (jump-form (chain 'rt_memmove_fwd_loop) R-t3)
           (list 'label 'rt_memmove_done))
     (helper-exit-items)))

  (define arena-alloc-items
    (append
     (list (list 'label (runtime-label 'arena-alloc))
           (list 'ld R-t0 R-sfp 16) ; size
           (list 'addi R-t0 R-t0 7)
           (list 'andi R-t0 R-t0 -8)
           (list 'la-pcrel R-t1 (chain 'rt_arena_cursor))
           (list 'ld R-t2 R-t1 0)
           (list 'add R-t3 R-t2 R-t0)
           (list 'li R-t4 rv64-arena-end)
           (branch-form 'bgeu R-t4 R-t3 (chain 'rt_arena_alloc_ok))
           (list 'li R-rv 5)
           (jump-form (chain (runtime-label 'trap)))
           (list 'label 'rt_arena_alloc_ok)
           (list 'sd 0 R-t1 R-t3)
           (list 'addi R-rv R-t2 0))
     (helper-exit-items)
     (list (list 'label (runtime-label 'arena-alloc-slow))
           (jump-form (chain (runtime-label 'arena-alloc)) R-t3))))

  (define trap-items
    (list (list 'label (runtime-label 'trap))
          (jump-form (chain halt-label))))

  (define program-items
    (append boot-items body-items halt-items
            overflow-helper-items underflow-helper-items
            trap-items memset-items memcpy-items memmove-items
            arena-alloc-items))
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cdr item)))

  (asm-program program-items rodata-rich-data defined-labels rodata-labels
               data-rich-data data-labels bss-items bss-labels))

(define located-program->asm emit-located-program)
