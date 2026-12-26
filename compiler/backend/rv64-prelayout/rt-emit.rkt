#lang racket/base

;; Pre-RA rt LIR -> typed pcode + data/metadata.
;;
;; This is the pre-layout emitter for the rt backend.  It never reads located
;; LIR operands: every vreg access is emitted as a fixed-size phome-load/store,
;; and control transfers are emitted as typed pbranch/pjal items.  Branch
;; relaxation and home allocation then run before lowering to ordinary asm.

(provide (struct-out emit-unit)
         (struct-out prelayout-program)
         emit-prelayout-program)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "../rt/ir.rkt"
         "../rt/frame.rkt"
         "../rv64/target.rkt"
         "../rv64/runtime-abi.rkt"
         "../rv64/jump.rkt"
         "../rv64/asm.rkt"
         "../rv64/metadata.rkt"
         "ir.rkt"
         "convert.rkt"
         "rt-frame.rkt")

(define current-emit-loc (make-parameter #f))

(define (emit-error fmt . args)
  (rt-error 'rt-emit (apply format fmt args)
            (or (current-emit-loc) (origin 'rt-emit 'unknown #f))))

(define (as-name x)
  (cond
    [(symbol? x) x]
    [(string? x) (string->symbol x)]
    [else (emit-error "label must be symbol/string, got ~s" x)]))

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
        [else (emit-error "unsupported load type: ~s" t)])
      'ld)) ; ptr/lambda-ptr/struct-pointer-like

(define (store-op-for-type t)
  (if (symbol? t)
      (case t
        [(b8 s8 bool) 'sb]
        [(b16 s16) 'sh]
        [(b32 s32) 'sw]
        [(b64 s64 addr) 'sd]
        [else (emit-error "unsupported store type: ~s" t)])
      'sd))

(define (load-op-for-width w)
  (case w
    [(1) 'lbu]
    [(2) 'lhu]
    [(4) 'lwu]
    [(8) 'ld]
    [else (emit-error "unsupported load width: ~a" w)]))

(define (store-op-for-width w)
  (case w
    [(1) 'sb]
    [(2) 'sh]
    [(4) 'sw]
    [(8) 'sd]
    [else (emit-error "unsupported store width: ~a" w)]))

(define (fits-simm12? n)
  (rv64-fits-s12? n))

(define (canonical-preg x)
  (rv64-canonical-preg
   (cond
     [(lir-preg? x) (lir-preg-name x)]
     [(symbol? x) x]
     [else (emit-error "not a register: ~s" x)])))

;; A unit is one independently allocated code region (one function or a
;; platform snippet group).  Blocks from all units are concatenated for
;; layout/relaxation, then split back into units for home allocation.
(struct emit-unit
  (kind            ; 'function | 'platform
   name
   code            ; pcode with this unit's blocks
   forced-slot-pvs ; list of namespaced pvregs forced to frame slots
   slot-offsets)   ; hash namespaced pvreg -> preplanned byte offset
  #:transparent)

(struct prelayout-program
  (units
   code
   frame-layouts          ; hash fn-name -> pre-frame frame-layout
   rodata-rich-data
   defined-labels
   rodata-labels
   data-rich-data
   data-labels
   bss-items
   bss-labels
   source-map)
  #:transparent)

(define (emitted-item->pitem it)
  (if (pitem? it)
      it
      (external-item->pitem it)))

(define (raw-items->unit-code items)
  ;; Convert raw emitted items (possibly mixed with pcode home accesses) and
  ;; promote leading labels to the block head so layout can place the block.
  (define pitems (for/list ([it (in-list items)]) (emitted-item->pitem it)))
  (define-values (heads rest)
    (let loop ([xs pitems] [acc '()])
      (cond
        [(and (pair? xs) (plabel? (car xs)))
         (loop (cdr xs) (cons (plabel-path (car xs)) acc))]
        [else (values (reverse acc) xs)])))
  (pcode (list (pblock heads rest)) '()))

(define (pcode-defined-labels code)
  (append*
   (for/list ([b (in-list (pcode-blocks code))])
     (append
      (for/list ([lbl (in-list (pblock-labels b))]) lbl)
      (for/list ([it (in-list (pblock-items b))]
                 #:when (plabel? it))
        (plabel-path it))))))

;; Source-map context captured by deferred stubs at their original site.
(struct emit-context (block item loc) #:transparent)

;; ---------------------------------------------------------------------------
;; per-function emitter

(define (emit-function fn plan layouts)
  (define fname (lir-function-name fn))
  (define fn-loc (or (lir-function-loc fn)
                     (origin 'rt-emit 'function #f)))
  (define fname-sym (as-name fname))
  (define nparams (lir-function-nparams fn))
  (define blocks (lir-function-blocks fn))
  (define slots (lir-function-slots fn))
  (define fl (pre-frame-plan-frame-layout plan))
  (define frame-size (frame-layout-size fl))
  (define home-start-offset
    (if (> (lir-function-nvregs fn) 0)
        (pre-frame-home-offset plan 0)
        frame-size))
  ;; Values live across calls/asm are forced to slots by allocation, so no
  ;; allocation-dependent save/restore list is emitted around a call.
  (define call-save-map (hash))
  (define (fn-pv vid) (pvreg-for-vreg plan vid))
  (define exit-label (string->symbol (format "~a__exit" fname-sym)))
  (define overflow-helper-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))

  (define out-rev '())
  (define (emit! item) (set! out-rev (cons item out-rev)))
  (define (emit-list! items) (for ([it (in-list items)]) (emit! it)))
  (define (emit-label! name) (emit! (label-item name)))

  (define deferred-rev '())
  (define source-entries-rev '())
  (define source-counter 0)
  (define current-src-context (emit-context 'entry #f fn-loc))

  (define (emit-source-anchor! block item loc)
    (define l (or loc fn-loc))
    (define anchor
      (string->symbol (format "rt_src_~a_~a" fname-sym source-counter)))
    (set! source-counter (add1 source-counter))
    (emit-label! anchor)
    (set! source-entries-rev
          (cons (source-map-entry anchor fname block item l)
                source-entries-rev)))

  (define (defer! thunk)
    (define ctx current-src-context)
    (set! deferred-rev
          (cons (lambda ()
                  (when ctx
                    (emit-source-anchor! (emit-context-block ctx)
                                         (emit-context-item ctx)
                                         (emit-context-loc ctx)))
                  (parameterize ([current-emit-loc
                                  (and ctx (emit-context-loc ctx))])
                    (thunk)))
                deferred-rev)))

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
         (emit-error "emit-addr-reg! cannot clobber base register ~a" base))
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
      [(lir-vreg? op)
       (emit! (phome-load (fn-pv (lir-vreg-id op)) scratch))
       scratch]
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
       (emit-error "unsupported value operand: ~s" op)]))

  (define (store-value-operand! dst srcreg tmp)
    (cond
      [(lir-vreg? dst)
       (emit! (phome-store (fn-pv (lir-vreg-id dst)) srcreg))]
      [(lir-preg? dst)
       (define d (canonical-preg dst))
       (unless (eq? d srcreg)
         (emit! (list 'addi d srcreg 0)))]
      [(lir-slot-op? dst)
       (store-slot-value! srcreg (lir-slot-op-id dst) tmp)]
      [else
       (emit-error "unsupported destination operand: ~s" dst)]))

  (define (address-operand-to! op scratch)
    (cond
      [(lir-vreg? op)
       (emit! (phome-load (fn-pv (lir-vreg-id op)) scratch))
       scratch]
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
       (emit-error "unsupported address operand: ~s" op)]))

  (define (emit-copy-bytes-regs! src-reg dst-reg size value-reg tmp-reg)
    (cond
      [(zero? size) (void)]
      [(<= size 64)
       (for ([off (in-range size)])
         (unless (fits-simm12? off)
           (emit-error "internal copy offset too large"))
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
      ;; same-vreg move is a no-op regardless of eventual home.
      [(and (lir-vreg? dst) (lir-vreg? src)
            (= (lir-vreg-id dst) (lir-vreg-id src)))
       (void)]
      [(lir-vreg? dst)
       (value-operand-to! src R-t0)
       (emit! (phome-store (fn-pv (lir-vreg-id dst)) R-t0))]
      [(lir-slot-op? dst)
       (unless (and (lir-slot-op? src)
                    (= (lir-slot-op-id dst) (lir-slot-op-id src)))
         (value-operand-to! src R-t0)
         (store-slot-value! R-t0 (lir-slot-op-id dst) R-t4))]
      [(and (lir-preg? dst) (lir-preg? src))
       (define d (preg-sym dst))
       (define s (preg-sym src))
       (unless (eq? d s) (emit! (list 'addi d s 0)))]
      [(and (lir-preg? dst) (lir-imm? src))
       (emit! (list 'li (preg-sym dst) (lir-imm-value src)))]
      [(and (lir-preg? dst) (lir-slot-op? src))
       (load-slot-value! (preg-sym dst) (lir-slot-op-id src))]
      [(and (lir-preg? dst)
            (or (lir-global-op? src) (lir-label-op? src) (lir-code-ref? src)))
       (value-operand-to! src (preg-sym dst))]
      [else
       (emit-error "unsupported mov operands: ~s -> ~s" src dst)]))

  (define (emit-param! dst index)
    (define p
      (let ([params (frame-layout-params fl)])
        (unless (and (exact-nonnegative-integer? index)
                     (< index (vector-length params)))
          (emit-error "param index ~a out of range in ~a" index fname))
        (vector-ref params index)))
    (define ty (frame-param-type p))
    (when (rt-aggregate-type? ty)
      (emit-error "aggregate parameter ~a cannot use lir-param directly in ~a"
             index fname))
    (emit-load-type! ty R-t0 R-sfp (frame-param-offset p) R-t4)
    (store-value-operand! dst R-t0 R-t3))

  (define (emit-const! dst value)
    (cond
      [(lir-vreg? dst)
       (emit! (list 'li R-t0 value))
       (emit! (phome-store (fn-pv (lir-vreg-id dst)) R-t0))]
      [(lir-preg? dst)
       (emit! (list 'li (canonical-preg dst) value))]
      [(lir-slot-op? dst)
       (emit! (list 'li R-t0 value))
       (store-slot-value! R-t0 (lir-slot-op-id dst) R-t4)]
      [else (emit-error "bad const destination: ~s" dst)]))

  (define (emit-unop! op type dst src)
    (emit-value-to! src R-t0)
    (case op
      [(neg) (emit! (list 'sub R-t0 R-zero R-t0))]
      [(bnot) (emit! (list 'xori R-t0 R-t0 -1))]
      [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
      [else (emit-error "unsupported unary op ~a" op)])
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
      [else (emit-error "unsupported binary op ~a" op)])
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
      [else (emit-error "unsupported cast op ~a" op)])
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
       (emit-error "unsupported addr-of target: ~s" target)])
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
        [else (emit-error "invalid call arg ~s" a)]))
    (when sret
      (define sret-off (frame-sret-offset callee-fl))
      (unless sret-off
        (emit-error "callee ~a has no hidden sret slot"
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
    ;; Each arg's destination offset is read from the call descriptor param
    ;; table.  Aggregate copies use R-t3 as copy tmp, so callers with aggregate
    ;; args must pass R-t2 as frame-base-reg; raw/sret-only callers may use any
    ;; register (including R-sfp / R-t2).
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
        [else (emit-error "invalid call arg ~s" a)]))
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
                  (emit-error "unknown direct callee ~a in ~a" callee fname))))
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

  ;; Shared overflow stub for in-place tail calls.  The overflow helper leaves
  ;; the new segment base in R-t1; this code links the new segment's first
  ;; frame back to the current frame's caller (or the enclosing segment
  ;; underflow record), then invokes FINISH! with the first-frame base register.
  (define (emit-tail-overflow-stub! overflow-l cont-l edge-l join-l
                                    frame-base-reg finish!)
    (emit-label! overflow-l)
    (emit! (list 'la-pcrel R-t4 (chain cont-l)))
    (emit! (jump-form (chain overflow-helper-label)))
    (emit-label! cont-l)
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
    (emit! (list 'add frame-base-reg R-t2 R-t1))
    (emit-store-width! 8 R-t3 frame-base-reg abi-frame-return-offset R-t4)
    (emit-store-width! 8 R-zero frame-base-reg abi-frame-parent-offset R-t4)
    (finish!))

  (define (asm-binding-name b)
    (cond
      [(lir-asm-in? b) (lir-asm-in-asm-name b)]
      [(lir-asm-out? b) (lir-asm-out-asm-name b)]
      [(lir-asm-inout? b) (lir-asm-inout-asm-name b)]
      [(lir-asm-temp? b) (lir-asm-temp-asm-name b)]
      [else (emit-error "invalid asm binding: ~s" b)]))

  (define (asm-binding-vreg b)
    (cond
      [(lir-asm-in? b) (lir-asm-in-vreg b)]
      [(lir-asm-out? b) (lir-asm-out-vreg b)]
      [(lir-asm-inout? b) (lir-asm-inout-vreg b)]
      [(lir-asm-temp? b) (lir-asm-temp-vreg b)]
      [else (emit-error "invalid asm binding: ~s" b)]))

  (define (emit-pre-asm! desc)
    (define binds (lir-asm-descriptor-bindings desc))
    (define fixed (lir-asm-descriptor-fixed desc))
    (define fixed-reg-by-vreg (make-hash))
    (define used-regs '())
    (for ([fr (in-vector fixed)])
      (define p (rv64-canonical-preg (lir-asm-fixed-preg fr)))
      (define v (lir-asm-fixed-vreg fr))
      (unless (lir-vreg? v)
        (emit-error "fixed asm temp must be a vreg: ~s" v))
      (hash-set! fixed-reg-by-vreg (lir-vreg-id v) p)
      (set! used-regs (cons p used-regs)))
    (define name->reg (make-hasheq))
    (define pre-loads '())
    (define post-stores '())
    (for ([b (in-vector binds)])
      (define nm (asm-binding-name b))
      (define v (asm-binding-vreg b))
      (unless (lir-vreg? v)
        (emit-error "asm binding must reference a vreg: ~s" b))
      (define vid (lir-vreg-id v))
      (define fixed-p (hash-ref fixed-reg-by-vreg vid #f))
      (cond
        [fixed-p
         ;; Fixed pins are only legal on temps by asm-analysis; internal temp
         ;; has no home load/store.
         (hash-set! name->reg nm fixed-p)]
        [else
         (define scratch
           (for/first ([r (in-list rv64-emitter-scratch-registers)]
                       #:unless (member r used-regs))
             r))
         (unless scratch
           (emit-error
            "not enough emitter scratch registers for inline asm binding ~a in ~a"
            nm fname))
         (set! used-regs (cons scratch used-regs))
         (hash-set! name->reg nm scratch)
         (when (and (not (lir-asm-temp? b))
                    (or (lir-asm-in? b) (lir-asm-inout? b)))
           (set! pre-loads (cons (phome-load (fn-pv vid) scratch) pre-loads)))
         (when (and (not (lir-asm-temp? b))
                    (or (lir-asm-out? b) (lir-asm-inout? b)))
           (set! post-stores (cons (phome-store (fn-pv vid) scratch) post-stores)))]))
    (for ([it (in-list (reverse pre-loads))]) (emit! it))
    (define (rewrite-op o)
      (cond
        [(symbol? o)
         (cond
           [(hash-has-key? name->reg o) (hash-ref name->reg o)]
           [(memq o '(x0 zero)) 'zero]
           [else o])]
        [else o]))
    (for ([ri (in-vector (lir-asm-descriptor-instrs desc))])
      (define raw-ops (lir-asm-instr-operands ri))
      (define mapped
        (for/vector ([o (in-vector raw-ops)]) (rewrite-op o)))
      (emit-asm-instruction!
       (lir-asm-instr (lir-asm-instr-op ri) mapped (lir-asm-instr-loc ri))))
    (for ([it (in-list (reverse post-stores))]) (emit! it)))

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
         (emit-error "bad structured asm load: ~s" ops))
       (define width (car ops))
       (define base (cadr ops))
       (define offset (caddr ops))
       (define dst (cadddr ops))
       (emit! (list (case width [(1) 'lb] [(2) 'lh] [(4) 'lw]
                             [(8) 'ld]
                             [else (emit-error "bad asm load width ~s" width)])
                    dst base offset))]
      [(eq? op 'store)
       (unless (= (length ops) 4)
         (emit-error "bad structured asm store: ~s" ops))
       (define width (car ops))
       (define base (cadr ops))
       (define offset (caddr ops))
       (define value (cadddr ops))
       (emit! (list (case width [(1) 'sb] [(2) 'sh] [(4) 'sw]
                             [(8) 'sd]
                             [else (emit-error "bad asm store width ~s" width)])
                    offset base value))]
      [else
       (emit! (cons op ops))]))

  ;; --- tail calls ----------------------------------------------------------

  (define (tail-args-in-place-safe? args sret)
    (define (safe-operand? op)
      (or (lir-preg? op) (lir-imm? op) (lir-vreg? op)))
    (and (for/and ([a (in-vector args)])
           (and (lir-call-arg-raw? a)
                (safe-operand? (lir-call-arg-raw-operand a))))
         (or (not sret) (safe-operand? sret))))

  (define (callee-param-write-end callee-fl)
    ;; In-place tailcall writes callee params over the current param area.
    ;; Vreg operands live in preplanned home slots appended after all original
    ;; slots, so they are safe only if the callee param area stops before the
    ;; first home slot.
    (define params (frame-layout-params callee-fl))
    (define param-end
      (for/fold ([end 0]) ([p (in-vector params)])
        (max end (+ (frame-param-offset p) (frame-param-width p)))))
    (define sret-end
      (let ([off (frame-sret-offset callee-fl)])
        (if off (+ off 8) 0)))
    (max param-end sret-end))

  (define (emit-tailcall-direct! inst)
    (define callee (term-tailcall-callee inst))
    (define args (term-tailcall-args inst))
    (define sret (term-tailcall-sret inst))
    (define callee-fl
      (hash-ref layouts callee
                (lambda ()
                  (emit-error "unknown direct tailcallee ~a in ~a"
                         callee fname))))
    (if (and (tail-args-in-place-safe? args sret)
             (<= (callee-param-write-end callee-fl) home-start-offset))
        ;; In-place reuse of the current frame (header stays intact); raw
        ;; register/immediate/vreg-home sources cannot alias destination params.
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
             (emit-tail-overflow-stub!
              overflow-l cont-l edge-l join-l R-t1
              (lambda ()
                (emit-copy-args-to-frame! args sret callee-fl R-t1)
                (emit! (list 'addi R-sfp R-t1 0))
                (emit! (jump-form (chain callee))))))))
        ;; Conservative fallback: ordinary call + return preserves semantics.
        (emit-direct-call-flow!
         callee args sret '()
         (fresh-label "tret") (fresh-label "tovfcall") (fresh-label "tovfcont")
         (lambda ()
           (emit! (jump-form (chain exit-label)))))))

  (define (call-args-param-write-end args sret)
    ;; Matches raw frame param packing: source args in order at natural
    ;; size/align starting at the 16-byte header, then optional hidden sret.
    (define cursor abi-frame-header-bytes)
    (for ([a (in-vector args)])
      (define-values (size align)
        (cond
          [(lir-call-arg-raw? a)
           (values (lir-call-arg-raw-width a)
                   (lir-call-arg-raw-align a))]
          [else
           (values (lir-call-arg-aggregate-size a)
                   (lir-call-arg-aggregate-align a))]))
      (set! cursor (align-up cursor (max 1 align)))
      (set! cursor (+ cursor size)))
    (when sret
      (set! cursor (align-up cursor 8))
      (set! cursor (+ cursor 8)))
    cursor)

  (define (emit-tailcall-ptr! inst)
    (define target (term-tailcall-ptr-target inst))
    (define args (term-tailcall-ptr-args inst))
    (define sret (term-tailcall-ptr-sret inst))
    (define target-safe? (or (lir-preg? target) (lir-imm? target)
                             (lir-vreg? target)))
    (if (and target-safe?
             (tail-args-in-place-safe? args sret)
             (<= (call-args-param-write-end args sret) home-start-offset))
        ;; In-place reuse with runtime descriptor frame size/param offsets.
        (let ([overflow-l (fresh-label "tpovf")]
              [cont-l (fresh-label "tpovfc")]
              [edge-l (fresh-label "tpovfe")]
              [join-l (fresh-label "tpovfj")])
          (load-call-ptr-desc! target R-t0)
          (emit-desc-field-to! R-t1 R-t0 1 R-t4) ; frame size
          (emit! (list 'add R-t3 R-sfp R-t1))
          (emit! (branch-form 'bltu R-slim R-t3 (chain overflow-l)))
          (emit-copy-call-ptr-args-to-frame! target args sret R-sfp)
          (emit-call-ptr-entry-and-jump! target R-sfp)
          (defer!
           (lambda ()
             (emit-tail-overflow-stub!
              overflow-l cont-l edge-l join-l R-t2
              (lambda ()
                (emit-copy-call-ptr-args-to-frame! target args sret R-t2)
                (emit-call-ptr-entry-and-jump! target R-t2))))))
        ;; Conservative fallback for aggregate/slot/aliasing arguments:
        ;; ordinary indirect call followed by the current return sequence.
        (emit-call-ptr-flow!
         target args sret '()
         (fresh-label "tret") (fresh-label "tovfcall") (fresh-label "tovfcont")
         (lambda ()
           (emit! (jump-form (chain exit-label)))))))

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
       (emit-pre-asm! (lir-asm-desc inst))]
      [else
       (emit-error "unsupported instruction: ~s" inst)]))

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
       (emit-error "unsupported terminator: ~s" term)]))

  ;; -------------------------------------------------------------------------
  ;; main function emission

  (emit-label! fname-sym)
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define blbl (lir-block-label b))
    (emit-label! (block-label blbl))
    (for ([inst (in-vector (lir-block-instrs b))] [ii (in-naturals)])
      (define iloc (or (lir-instruction-loc inst) fn-loc))
      (set! current-src-context (emit-context blbl ii iloc))
      (parameterize ([current-emit-loc iloc])
        (emit-source-anchor! blbl ii iloc)
        (emit-instr! inst bi ii)))
    (define term (lir-block-term b))
    (define tloc (or (lir-terminator-loc term) fn-loc))
    (set! current-src-context (emit-context blbl 'term tloc))
    (parameterize ([current-emit-loc tloc])
      (emit-source-anchor! blbl 'term tloc)
      (emit-term! term)))

  ;; Deferred overflow stubs in encounter order.
  (for ([thunk (in-list (reverse deferred-rev))])
    (parameterize ([current-emit-loc fn-loc])
      (thunk)))

  ;; Function return sequence.
  (set! current-src-context (emit-context 'exit 'exit fn-loc))
  (parameterize ([current-emit-loc fn-loc])
    (emit-source-anchor! 'exit 'exit fn-loc))
  (emit-label! exit-label)
  (emit-load-type! 'addr R-t0 R-sfp abi-frame-return-offset R-t4)
  (emit-load-type! 'addr R-t1 R-sfp abi-frame-parent-offset R-t4)
  (emit! (branch-form 'beq R-t1 R-zero (chain underflow-label)))
  (emit! (list 'add R-sfp R-seg R-t1))
  (emit! (list 'jalr R-zero R-t0 0))

  (values (reverse out-rev) (reverse source-entries-rev)))

;; ---------------------------------------------------------------------------
;; program emission

(define (validate-prelayout-program! functions layouts)
  (for ([fn (in-vector functions)])
    (define fname (lir-function-name fn))
    (define fl (hash-ref layouts fname))
    (parameterize ([current-emit-loc
                    (or (lir-function-loc fn)
                        (origin 'rt-emit 'function #f))])
      (when (> (frame-layout-size fl) (- rv64-segment-size
                                       abi-segment-first-frame-offset))
        (emit-error "function ~a frame size ~a exceeds segment capacity"
                    fname (frame-layout-size fl)))
      (for ([b (in-vector (lir-function-blocks fn))])
        (for ([inst (in-vector (lir-block-instrs b))])
          (when (lir-call? inst)
            (unless (hash-has-key? layouts (lir-call-callee inst))
              (parameterize ([current-emit-loc
                              (or (lir-instruction-loc inst)
                                  (lir-function-loc fn))])
                (emit-error "unknown callee ~a in ~a"
                            (lir-call-callee inst) fname)))))))))

(define (global->rich-items g)
  (parameterize ([current-emit-loc
                  (or (lir-global-loc g)
                      (origin 'rt-emit 'global #f))])
    (global->rich-items/impl g)))

(define (global->rich-items/impl g)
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
       (emit-error "unsupported global initializer for ~a: ~s" label init)]))
  (append
   (list (list 'align align)
         (list 'label label))
   (if (and (> size 0) (andmap zero? bytes-list))
       (list (list 'fill size 0))
       (list (cons 'bytes bytes-list)))))

(define (unit-slot-offsets plan)
  (define n (vector-length (pre-frame-plan-home-offsets plan)))
  (for/hash ([vid (in-range n)])
    (define pv (pvreg-for-vreg plan vid))
    (values pv (pre-frame-home-offset plan vid))))

(define (make-unit kind name raw-items plan)
  (define code (raw-items->unit-code raw-items))
  (define forced-pvs
    (if plan
        (for/list ([vid (in-list (pre-frame-plan-forced-slot-ids plan))])
          (pvreg-for-vreg plan vid))
        '()))
  (define offsets (if plan (unit-slot-offsets plan) (hash)))
  (emit-unit kind name code forced-pvs offsets))

(define (emit-prelayout-program program plans)
  (unless (lir-program? program)
    (emit-error "expected lir-program, got ~s" program))
  (define functions (lir-program-functions program))
  (define layouts
    (for/hash ([fn (in-vector functions)])
      (define plan (hash-ref plans (lir-function-name fn)
                              (lambda ()
                                (emit-error "missing pre-frame plan for ~a"
                                            (lir-function-name fn)))))
      (values (lir-function-name fn) (pre-frame-plan-frame-layout plan))))
  (validate-prelayout-program! functions layouts)

  (define emitted-parts
    (for/list ([fn (in-vector functions)])
      (define plan (hash-ref plans (lir-function-name fn)))
      (define-values (items entries) (emit-function fn plan layouts))
      (list items entries plan fn)))
  (define body-items (append* (map car emitted-parts)))
  (define body-source-entries (append* (map cadr emitted-parts)))
  (define function-units
    (for/list ([part (in-list emitted-parts)])
      (make-unit 'function (lir-function-name (cadddr part))
                 (car part) (caddr part))))

  ;; Globals split into rich data sections and hole/bss core items.
  (define data-globals
    (for/list ([g (in-vector (lir-program-globals program))]
               #:when (eq? (lir-global-section g) 'data))
      g))
  (define rodata-globals
    (for/list ([g (in-vector (lir-program-globals program))]
               #:when (eq? (lir-global-section g) 'rodata))
      g))
  (define data-rich-data
    (if (null? data-globals)
        '()
        (append
         (list (list 'label 'rt_data_start))
         (append* (for/list ([g (in-list data-globals)])
                    (global->rich-items g))))))
  (define data-labels
    (if (null? data-rich-data)
        '()
        (append (list (list 'rt_data_start))
                (for/list ([g (in-list data-globals)])
                  (list (as-name (lir-global-label g)))))))
  (define descriptor-entries
    (for/list ([fn (in-vector functions)])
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
    (for/list ([g (in-vector (lir-program-globals program))]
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
           (list 'label 'rt_bss_end))))
  (define bss-labels
    (append
     (list (list 'rt_bss_start))
     (for/list ([g (in-list bss-globals)])
       (list (as-name (lir-global-label g))))
     (list (list 'rt_segment_cursor)
           (list 'rt_bss_end))))

  ;; Boot / halt / stack helpers.
  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  (define stack-fail-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))
  (define entry-sym (as-name (lir-program-entry program)))
  (define stack-addr rv64-boot-stack-address)
  (define stack-limit rv64-boot-stack-limit)

  ;; Boot must guarantee BSS is zero before %rt-start, independent of loader
  ;; behavior.  Clear [rt_bss_start, rt_bss_end).
  (define boot-bss-clear
    `((la-pcrel ,R-t2 (rt_bss_start))
      (la-pcrel ,R-t1 (rt_bss_end))
      (label rt_bss_zero_loop)
      ,(branch-form 'beq R-t2 R-t1 (chain 'rt_bss_zero_done))
      (sb 0 ,R-t2 ,R-zero)
      (addi ,R-t2 ,R-t2 1)
      ,(jump-form (chain 'rt_bss_zero_loop))
      (label rt_bss_zero_done)))
  (define platform-origin
    (lambda (tag) (origin 'rt-platform tag #f)))
  (define boot-items
    (append
     (list (list 'label 'rt_src_platform_boot))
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
      ,(jump-form (chain entry-sym)))))

  (define halt-items
    `((label rt_src_platform_halt)
      (label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form (chain halt-label))))

  (define overflow-ok-l 'rt_stack_overflow_ok)
  (define overflow-helper-items
    `((label rt_src_platform_overflow)
      (label ,stack-fail-label)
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
    `((label rt_src_platform_underflow)
      (label ,underflow-label)
      (ld ,R-t0 ,R-seg ,abi-segment-link-offset)
      (ld ,R-t2 ,R-seg ,abi-segment-ur-ret-addr-offset)
      (ld ,R-t3 ,R-seg ,abi-segment-ur-parent-sfp-offset)
      (addi ,R-seg ,R-t0 0)
      (ld ,R-t4 ,R-seg ,abi-segment-limit-offset)
      (add ,R-slim ,R-seg ,R-t4)
      (add ,R-sfp ,R-t0 ,R-t3)
      (jalr ,R-zero ,R-t2 0)))

  (define boot-unit
    (make-unit 'platform 'rt-platform-boot boot-items #f))
  (define tail-items
    (append halt-items overflow-helper-items underflow-helper-items))
  (define tail-unit
    (make-unit 'platform 'rt-platform-tail tail-items #f))
  (define units
    (append (list boot-unit) function-units (list tail-unit)))
  (define code
    (pcode
     (append* (for/list ([u (in-list units)])
                (pcode-blocks (emit-unit-code u))))
     '()))
  (define defined-labels
    (append* (for/list ([u (in-list units)])
               (pcode-defined-labels (emit-unit-code u)))))

  (define source-map
    (list->vector
     (append
      (list (source-map-entry 'rt_src_platform_boot 'platform 'boot 'platform
                              (platform-origin 'boot)))
      body-source-entries
      (list (source-map-entry 'rt_src_platform_halt 'platform 'halt 'platform
                              (platform-origin 'halt))
            (source-map-entry 'rt_src_platform_overflow 'platform
                              'stack-overflow 'platform
                              (platform-origin 'stack-overflow))
            (source-map-entry 'rt_src_platform_underflow 'platform
                              'stack-underflow 'platform
                              (platform-origin 'stack-underflow))))))
  (prelayout-program units code layouts
                     rodata-rich-data defined-labels rodata-labels
                     data-rich-data data-labels bss-items bss-labels
                     source-map))
