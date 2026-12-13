#lang racket/base

;; 最终 MIR -> native datum。
;;
;; 输入已经 finalize：操作数只有 preg / frame / imm / label / sym / type。
;; asm raw 操作数通过 name->preg 映射后交给 #:asm-native 展开。

(provide emit-mir-code
         emit-mir-module
         mir-native-insns-size)

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../layout/api.rkt"
         "../backend/native.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-emit fmt args))

(define (fits12? n) (and (exact-integer? n) (<= -2048 n 2047)))

(define (li-or-addi r n)
  (if (fits12? n) (list (list 'addi r 'x0 n)) (list (list 'li r n))))

(define (plus r base n)
  (cond
    [(zero? n) (list (list 'addi r base 0))]
    [(fits12? n) (list (list 'addi r base n))]
    [else (append (li-or-addi r n) (list (list 'add r r base)))]))

(define (load-mnemonic t)
  (cond
    [(type-bool? t) 'lbu]
    [(int-type? t)
     (case (bnum-width t)
       [(8) (if (bnum-signed? t) 'lb 'lbu)]
       [(16) (if (bnum-signed? t) 'lh 'lhu)]
       [(32) (if (bnum-signed? t) 'lw 'lwu)]
       [(64) 'ld]
       [else (errorf "bad integer width in ~a" (type->string t))])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (type-value? t)) 'ld]
    [else (errorf "cannot load aggregate/unsupported type by value: ~a" (type->string t))]))

(define (store-mnemonic t)
  (cond
    [(type-bool? t) 'sb]
    [(int-type? t)
     (case (bnum-width t)
       [(8) 'sb]
       [(16) 'sh]
       [(32) 'sw]
       [(64) 'sd]
       [else (errorf "bad integer width in ~a" (type->string t))])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (type-value? t)) 'sd]
    [else (errorf "cannot store aggregate/unsupported type by value: ~a" (type->string t))]))

(define (normalize-reg r t)
  (cond
    [(type-bool? t) (list (list 'andi r r 1))]
    [(and (int-type? t) (< (bnum-width t) 64))
     (define w (bnum-width t))
     (define sh (- 64 w))
     (list (list 'slli r r sh)
           (list (if (bnum-signed? t) 'srai 'srli) r r sh))]
    [else '()]))

(define (preg! x where)
  (cond
    [(m-preg? x) (m-preg-p x)]
    [else (errorf "~a: expected preg, got ~a" where x)]))

(define (label-chain c id) (append (mir-code-label c) (list 'l id)))

;; 代码符号 -> 该 code 的最终帧大小。由 emit-mir-code 参数化（RA10）。
(define current-code-size
  (make-parameter (lambda (sym) (errorf "unknown code size: ~a" sym))))

;; 把值操作数装进一个寄存器。imm / 帧大小使用给定 scratch。
(define (value->reg x scratch)
  (cond
    [(m-preg? x) (values '() (m-preg-p x))]
    [(m-imm? x) (values (li-or-addi scratch (m-imm-n x)) scratch)]
    [(m-code-size? x) (values (li-or-addi scratch ((current-code-size) (m-code-size-sym x)))
                              scratch)]
    [else (errorf "expected value operand, got ~a" x)]))

(define (frame-slot! x where)
  (cond
    [(m-frame? x) (m-frame-slot x)]
    [else (errorf "~a: expected frame operand, got ~a" where x)]))

(define (emit-frame-address dst base-slot off #:scratch [scratch 'x31])
  ;; dst <- s11 + slot.off + off
  (define base (slot-off base-slot))
  (cond
    [(m-imm? off)
     (plus dst 's11 (+ base (m-imm-n off)))]
    [(m-preg? off)
     (append (plus dst 's11 base)
             (list (list 'add dst dst (m-preg-p off))))]
    [else (errorf "bad frame offset: ~a" off)]))

(define (emit-load t dst base off #:scratch [scratch 'x31])
  (define m (load-mnemonic t))
  (define d (preg! dst 'load))
  (define insns
    (cond
      [(m-frame? base)
       (define slot (m-frame-slot base))
       (cond
         [(m-imm? off)
          (define total (+ (slot-off slot) (m-imm-n off)))
          (if (<= -2048 total 2047)
              (list (list m d 's11 total))
              (append (plus scratch 's11 total) (list (list m d scratch 0))))]
         [(m-preg? off)
          (append (emit-frame-address scratch slot off #:scratch scratch)
                  (list (list m d scratch 0)))]
         [else (errorf "bad load offset: ~a" off)])]
      [(m-preg? base)
       (define b (m-preg-p base))
       (cond
         [(m-imm? off)
          (define n (m-imm-n off))
          (cond
            [(zero? n) (list (list m d b 0))]
            [(fits12? n) (list (list m d b n))]
            [else (append (plus scratch b n) (list (list m d scratch 0)))])]
         [(m-preg? off)
          (list (list 'add scratch b (m-preg-p off))
                (list m d scratch 0))]
         [else (errorf "bad load offset: ~a" off)])]
      [else (errorf "bad load base: ~a" base)]))
  (if (type-bool? t) (append insns (normalize-reg d t)) insns))

(define (emit-store t base off src #:scratch [scratch 'x31])
  (define m (store-mnemonic t))
  (define s (preg! src 'store))
  (cond
    [(m-frame? base)
     (define slot (m-frame-slot base))
     (cond
       [(m-imm? off)
        (define total (+ (slot-off slot) (m-imm-n off)))
        (if (<= -2048 total 2047)
            (list (list m total 's11 s))
            (append (plus scratch 's11 total) (list (list m 0 scratch s))))]
       [(m-preg? off)
        (append (emit-frame-address scratch slot off #:scratch scratch)
                (list (list m 0 scratch s)))]
       [else (errorf "bad store offset: ~a" off)])]
    [(m-preg? base)
     (define b (m-preg-p base))
     (cond
       [(m-imm? off)
        (define n (m-imm-n off))
        (cond
          [(zero? n) (list (list m 0 b s))]
          [(fits12? n) (list (list m n b s))]
          [else (append (plus scratch b n) (list (list m 0 scratch s)))])]
       [(m-preg? off)
        (list (list 'add scratch b (m-preg-p off))
              (list m 0 scratch s))]
       [else (errorf "bad store offset: ~a" off)])]
    [else (errorf "bad store base: ~a" base)]))

(define (return-seq)
  (list (list 'ld 'x30 's11 0)
        (list 'ld 'x31 's11 16)
        (list 'add 's11 's7 'x31)
        (list 'jalr 'x0 'x30 0)))

(define (emit-li c dst src image has-image?)
  (define d (preg! dst 'li))
  (cond
    [(m-imm? src) (li-or-addi d (m-imm-n src))]
    [(m-label? src)
     (list (list 'la-pcrel d (label-chain c (m-label-id src))))]
    [(m-sym? src)
     (define s (m-sym-s src))
     (cond
       [(and (pair? s) (eq? (car s) 'layout))
        (unless has-image? (errorf "layout symbol used without image"))
        (define sym (and image (lookup-symbol image (cadr s))))
        (define addr
          (if sym
              (case (caddr s)
                [(addr) (layout-symbol-addr sym)]
                [(end) (or (layout-symbol-end sym)
                           (errorf "layout symbol ~a has no end" (cadr s)))]
                [(size) (layout-symbol-size sym)]
                [(align) (layout-symbol-align sym)]
                [else (errorf "bad layout constant kind: ~a" (caddr s))])
              0))
        ;; 固定 40B，保持 measure/encode 一致。
        (define insn (list 'li d addr))
        (define n (instruction-size insn #:word-size 'rv64))
        (append (list insn) (make-list (quotient (- 40 n) 4) '(nop)))]
       [(and (pair? s) (eq? (car s) 'entry))
        (list (list 'la-pcrel d (cdr s)))]
       [(and (pair? s) (eq? (car s) 'image))
        (unless has-image? (errorf "image symbol used without image"))
        (define addr
          (if image
              (or (layout-symbol-address image (cdr s))
                  (errorf "image symbol not found: ~a" (cdr s)))
              0))
        (define n (instruction-size (list 'li d addr) #:word-size 'rv64))
        (append (list (list 'li d addr)) (make-list (quotient (- 40 n) 4) '(nop)))]
       [else (list (list 'la-pcrel d s))])]
    [else (errorf "bad li source: ~a" src)]))

;; 立即数形式：只列 riscv-compiler 有编码的（addi/andi/ori/xori/slli/srli/srai）。
;; 没有立即数形式（mul/div/rem）或超出 12 位时退回“li + 寄存器形式”，
;; 由 riscv-compiler 的 li 展开负责。
(define (imm-mnemonic op)
  (case op
    [(add) 'addi] [(and) 'andi] [(or) 'ori] [(xor) 'xori]
    [(shl) 'slli] [(shr) 'srli] [(sar) 'srai]
    [else #f]))

;; 带立即数时实际写进指令的值；#f = 这条指令不能用立即数形式。
(define (imm-field op n)
  (case op
    [(shl shr sar) (and (<= 0 n 63) n)]
    [else (and (fits12? n) n)]))

(define (emit-binop op dst a b)
  (define d (preg! dst 'binop))
  (define m
    (case op
      [(add) 'add] [(sub) 'sub] [(*) 'mul] [(mul) 'mul]
      [(div) 'div] [(rem) 'rem] [(divu) 'divu] [(remu) 'remu]
      [(and) 'and] [(or) 'or] [(xor) 'xor]
      [(shl) 'sll] [(shr) 'srl] [(sar) 'sra]
      [else (errorf "unknown binop ~a" op)]))
  (define mn (imm-mnemonic op))
  (cond
    ;; sub 没有立即数形式，但 sub x, k = addi x, -k。
    [(and (eq? op 'sub) (m-imm? b) (fits12? (- (m-imm-n b))))
     (emit-binop-with-imm 'addi dst a (- (m-imm-n b)))]
    [(and mn (m-imm? b) (imm-field op (m-imm-n b)))
     (emit-binop-with-imm mn dst a (m-imm-n b))]
    ;; 交换律：add/and/or/xor 的常量在左侧时同样能用立即数形式。
    [(and mn (memq op '(add and or xor)) (m-imm? a) (imm-field op (m-imm-n a)))
     (emit-binop-with-imm mn dst b (m-imm-n a))]
    [else
     (define-values (ia ra) (value->reg a 'x31))
     (define-values (ib rb) (value->reg b 'x30))
     (append ia ib (list (list m d ra rb)))]))

(define (emit-binop-with-imm mn dst x n)
  (define d (preg! dst 'binop))
  (define-values (ix rx) (value->reg x 'x31))
  (append ix (list (list mn d rx n))))

(define (emit-cmp cc dst a b)
  (define d (preg! dst 'cmp))
  (define-values (ia ra) (value->reg a 'x31))
  (define-values (ib rb) (value->reg b 'x30))
  (define seq
    (case cc
      [(eq) (list (list 'sub d ra rb) (list 'sltiu d d 1))]
      [(ne) (list (list 'sub d ra rb) (list 'sltu d 'x0 d))]
      [(lt) (list (list 'slt d ra rb))]
      [(ge) (list (list 'slt d ra rb) (list 'xori d d 1))]
      [(gt) (list (list 'slt d rb ra))]
      [(le) (list (list 'slt d rb ra) (list 'xori d d 1))]
      [(ltu) (list (list 'sltu d ra rb))]
      [(geu) (list (list 'sltu d ra rb) (list 'xori d d 1))]
      [(gtu) (list (list 'sltu d rb ra))]
      [(leu) (list (list 'sltu d rb ra) (list 'xori d d 1))]
      [else (errorf "unknown cmp ~a" cc)]))
  (append ia ib seq))

(define (emit-norm dst src t)
  (define d (preg! dst 'norm))
  (define s (preg! src 'norm))
  (define w (bnum-width t))
  (unless (and w (memq w '(8 16 32 64)))
    (errorf "norm expects bnum type, got ~a" t))
  (if (= w 64)
      (if (eq? d s) '() (list (list 'addi d s 0)))
      (let ([sh (- 64 w)])
        (list (list 'slli d s sh)
              (list (if (bnum-signed? t) 'srai 'srli) d d sh)))))

(define (emit-copy-bytes dst src n)
  (define d (preg! dst 'copy-bytes))
  (define s (preg! src 'copy-bytes))
  (append*
   (for/list ([off (in-range n)])
     (list (list 'lbu 'x31 s off)
           (list 'sb off d 'x31)))))

(define (emit-zero-bytes dst n)
  (define d (preg! dst 'zero-bytes))
  (append* (for/list ([off (in-range n)]) (list (list 'sb off d 'x0)))))

(define (rewrite-asm-datum x name->preg)
  (cond
    [(symbol? x) (or (hash-ref name->preg x #f) x)]
    [(pair? x) (cons (rewrite-asm-datum (car x) name->preg)
                     (rewrite-asm-datum (cdr x) name->preg))]
    [(vector? x) (for/vector ([y (in-vector x)]) (rewrite-asm-datum y name->preg))]
    [else x]))

(define (emit-asm instrs name->vreg asm-native)
  (define name->preg
    (for/hash ([(name v) (in-hash name->vreg)])
      (values name (preg! v 'asm))))
  (append*
   (for/list ([ai (in-list instrs)])
     (asm-native (rewrite-asm-datum (asm-instr-datum ai) name->preg)))))

(define (emit-ret c value ty)
  (cond
    [(not value) (return-seq)]
    [(and ty (or (type-struct? ty) (type-array? ty)))
     (define v (frame-slot! value 'ret-aggregate))
     (define ps (mir-code-param-slots c))
     (define sret (and (pair? ps) (last ps)))
     (unless sret (errorf "aggregate return without sret"))
     ;; x30 = sret pointer, x31 = source address, x29 = byte temp
     (append
      (list (list 'ld 'x30 's11 (slot-off sret)))
      (plus 'x31 's11 (slot-off v))
      (append*
       (for/list ([off (in-range (type-size ty))])
         (list (list 'lbu 'x29 'x31 off)
               (list 'sb off 'x30 'x29))))
      (return-seq))]
    [else
     (define insns
       (cond
         [(m-preg? value)
          (define p (m-preg-p value))
          (if (eq? p 'a0) '() (list (list 'addi 'a0 p 0)))]
         [(m-frame? value)
          (emit-load ty 'a0 value (m-imm 0))]
         [else (errorf "bad ret value: ~a" value)]))
     (append insns (return-seq))]))

(define (emit-instr c i by-global by-sym desc-of image has-image? asm-native)
  (define op (mir-instr-op i))
  (define args (mir-instr-args i))
  (case op
    [(li) (emit-li c (list-ref args 0) (list-ref args 1) image has-image?)]
    [(mov)
     (define d (preg! (list-ref args 0) 'mov))
     (define s (preg! (list-ref args 1) 'mov))
     (if (eq? d s) '() (list (list 'addi d s 0)))]
    [(binop) (emit-binop (list-ref args 0) (list-ref args 1) (list-ref args 2) (list-ref args 3))]
    [(cmp) (emit-cmp (list-ref args 0) (list-ref args 1) (list-ref args 2) (list-ref args 3))]
    [(norm) (emit-norm (list-ref args 0) (list-ref args 1) (m-type-t (list-ref args 2)))]
    [(lea)
     (define d (preg! (list-ref args 0) 'lea))
     (define base (list-ref args 1))
     (define off (list-ref args 2))
     (cond
       [(m-frame? base)
        (emit-frame-address d (m-frame-slot base) off #:scratch 'x31)]
       [(m-preg? base)
        (define b (m-preg-p base))
        (cond
          [(m-imm? off) (plus d b (m-imm-n off))]
          [(m-preg? off) (list (list 'add d b (m-preg-p off)))]
          [else (errorf "bad lea offset: ~a" off)])]
       [else (errorf "bad lea base: ~a" base)])]
    [(lea-frame)
     (define d (preg! (list-ref args 0) 'lea-frame))
     (define slot (frame-slot! (list-ref args 1) 'lea-frame))
     (plus d 's11 (slot-off slot))]
    [(load)
     (emit-load (m-type-t (list-ref args 0)) (list-ref args 1)
                (list-ref args 2) (list-ref args 3))]
    [(store)
     (emit-store (m-type-t (list-ref args 0)) (list-ref args 1)
                 (list-ref args 2) (list-ref args 3))]
    [(copy-bytes)
     (emit-copy-bytes (list-ref args 0) (list-ref args 1) (m-imm-n (list-ref args 2)))]
    [(zero-bytes)
     (emit-zero-bytes (list-ref args 0) (m-imm-n (list-ref args 1)))]
    [(label)
     (list (i-label (m-label-id (car args)) (mir-instr-src i)))]
    [(jump)
     (list (list 'jal 'x0 (label-chain c (m-label-id (car args)))))]
    [(brz)
     (define a (preg! (list-ref args 0) 'brz))
     (list (list 'beq (label-chain c (m-label-id (list-ref args 1))) a 'x0))]
    [(brnz)
     (define a (preg! (list-ref args 0) 'brnz))
     (list (list 'bne (label-chain c (m-label-id (list-ref args 1))) a 'x0))]
    [(call-jump)
     (define t (car args))
     (cond
       [(m-sym? t) (list (list 'jump-auipc-jalr 'x0 'x31 (m-sym-s t)))]
       [(m-preg? t) (list (list 'jalr 'x0 (m-preg-p t) 0))]
       [else (errorf "bad call-jump target: ~a" t)])]
    [(tailjump)
     (define t (car args))
     (cond
       [(m-sym? t) (list (list 'jump-auipc-jalr 'x0 'x31 (m-sym-s t)))]
       [(m-preg? t) (list (list 'jalr 'x0 (m-preg-p t) 0))]
       [else (errorf "bad tailjump target: ~a" t)])]
    [(ret) (emit-ret c (list-ref args 0) (and (m-type? (list-ref args 1)) (m-type-t (list-ref args 1))))]
    [(asm)
     (match-define (list instrs name->vreg uses defs clobbers) args)
     (emit-asm instrs name->vreg asm-native)]
    [(asm-start asm-end safepoint) '()]
    [(save restore) (errorf "save/restore must not reach MIR emit")]
    [else (errorf "unknown MIR op in emit: ~a" op)]))

(define (mir-native-insns-size insns)
  (for/sum ([i (in-list insns)] #:unless (i-label? i))
    (instruction-size i #:word-size 'rv64)))

(define (emit-mir-code c by-global by-sym desc-of image has-image?
                       #:asm-native [asm-native #f])
  (define (code-size-of sym)
    (cond
      [(and (hash? by-sym) (hash-has-key? by-sym sym))
       (frame-layout-size (mir-code-layout (hash-ref by-sym sym)))]
      [(eq? sym (mir-code-sym c)) (frame-layout-size (mir-code-layout c))]
      [else (errorf "unknown code size for ~a" sym)]))
  (parameterize ([current-code-size code-size-of])
    (emit-mir-code* c by-global by-sym desc-of image has-image? #:asm-native asm-native)))

(define (emit-mir-code* c by-global by-sym desc-of image has-image?
                        #:asm-native [asm-native #f])
  (define asm-fn
    (or asm-native
        (lambda (datum) (errorf "asm instruction needs #:asm-native: ~a" datum))))
  (define body-rev '())
  (define marks-rev '())
  (define offset 0)
  (for ([b (in-list (mir-code-blocks c))])
    ;; 每个 block head 需要 native label；与旧 backend 的 bir-code-instrs 一致。
    (define head-label (i-label (mir-block-label b) (mir-block-src b)))
    (set! body-rev (append body-rev (list head-label)))
    (define instrs (mir-block-instrs b))
    (for ([i (in-list instrs)] [ordinal (in-naturals)])
      (define ins (emit-instr c i by-global by-sym desc-of image has-image? asm-fn))
      (set! body-rev (append body-rev ins))
      (define lines
        (let loop ([xs ins] [rel 0] [out '()])
          (cond
            [(null? xs) (reverse out)]
            [(i-label? (car xs)) (loop (cdr xs) rel out)]
            [else
             (define n (instruction-size (car xs) #:word-size 'rv64))
             (loop (cdr xs) (+ rel n)
                   (cons (native-line rel (car xs) (mir-instr-src i)) out))])))
      (set! marks-rev
            (cons (list (mir-code-label c) i ordinal offset (mir-instr-src i) lines)
                  marks-rev))
      (set! offset (+ offset (mir-native-insns-size ins))))
    (define t (mir-block-term b))
    (when t
      (define ins (emit-instr c t by-global by-sym desc-of image has-image? asm-fn))
      (set! body-rev (append body-rev ins))
      (define lines
        (let loop ([xs ins] [rel 0] [out '()])
          (cond
            [(null? xs) (reverse out)]
            [(i-label? (car xs)) (loop (cdr xs) rel out)]
            [else
             (define n (instruction-size (car xs) #:word-size 'rv64))
             (loop (cdr xs) (+ rel n)
                   (cons (native-line rel (car xs) (mir-instr-src t)) out))])))
      (set! marks-rev
            (cons (list (mir-code-label c) t 'term offset (mir-instr-src t) lines)
                  marks-rev))
      (set! offset (+ offset (mir-native-insns-size ins)))))

  (values body-rev (reverse marks-rev)))

(define (emit-mir-module m by-global by-sym desc-of image has-image?
                         #:asm-native [asm-native #f])
  (append*
   (for/list ([c (in-list (mir-module-codes m))])
     (define-values (ins marks)
       (emit-mir-code c by-global by-sym desc-of image has-image?
                      #:asm-native asm-native))
     ins)))
