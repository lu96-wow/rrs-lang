#lang racket/base

;; Final core IR -> asm s-exp.
;;
;; The emitter resolves slots to frame offsets and expands `call` using the
;; callee's layout.  It does not allocate registers and does not change
;; liveness.  Pseudo instructions (`li`, `la`, `j`) stay in asm for the
;; image/encoder layer.

(provide emit-fun
         emit-module)

(require racket/list
         "ir.rkt"
         "asm.rkt"
         "frame.rkt"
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

;; dst <- base + off.  Uses x31 only for the large-offset case.
(define (address+ dst base off)
  (cond
    [(zero? off) (list (asm-insn 'addi dst base 0))]
    [(fits12? off) (list (asm-insn 'addi dst base off))]
    [else (list (asm-insn 'li 'x31 off)
                (asm-insn 'add dst base 'x31))]))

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
              (list (asm-insn m d 'x27 total))
              (append (address+ 'x31 'x27 total)
                      (list (asm-insn m d 'x31 0))))]
         [else (errorf 'emit "load offset must be immediate: ~a" off)])]
      [(core-operand-preg? base)
       (define b (core-operand-preg-name base))
       (cond
         [(core-operand-imm? off)
          (define n (core-operand-imm-value off))
          (cond
            [(zero? n) (list (asm-insn m d b 0))]
            [(fits12? n) (list (asm-insn m d b n))]
            [else (append (address+ 'x31 b n)
                          (list (asm-insn m d 'x31 0)))])]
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
              (list (asm-insn m s 'x27 total))
              (append (address+ 'x31 'x27 total)
                      (list (asm-insn m s 'x31 0))))]
         [else (errorf 'emit "store offset must be immediate: ~a" off)])]
      [(core-operand-preg? base)
       (define b (core-operand-preg-name base))
       (cond
         [(core-operand-imm? off)
          (define n (core-operand-imm-value off))
          (cond
            [(zero? n) (list (asm-insn m s b 0))]
            [(fits12? n) (list (asm-insn m s b n))]
            [else (append (address+ 'x31 b n)
                          (list (asm-insn m s 'x31 0)))])]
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
        (address+ d 'x27 (+ so (core-operand-imm-value off)))]
       [(core-operand-preg? off)
        (define o (core-operand-preg-name off))
        (cond
          [(eq? d o)
           (append (address+ 'x31 'x27 so)
                   (list (asm-insn 'add d 'x31 o)))]
          [else
           (append (address+ d 'x27 so)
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

(define (addr->reg layout x scratch)
  (cond
    [(core-operand-preg? x) (core-operand-preg-name x)]
    [(core-operand-slot? x)
     (define so (slot-off! layout (core-operand-slot-id x)))
     (address+ scratch 'x27 so)
     scratch]
    [else (errorf 'emit "expected address operand, got ~a" x)]))

(define (emit-copy-bytes layout dst src n)
  (define d (addr->reg layout dst 'x31))
  (define s (addr->reg layout src 'x29))
  (append*
   (for/list ([_ (in-range n)])
     (list (asm-insn 'lbu 'x30 s 0)
           (asm-insn 'sb 'x30 d 0)
           (asm-insn 'addi s s 1)
           (asm-insn 'addi d d 1)))))

(define (emit-zero-bytes layout dst n)
  (define d (addr->reg layout dst 'x31))
  (append* (for/list ([_ (in-range n)])
             (list (asm-insn 'sb 'x0 d 0)
                   (asm-insn 'addi d d 1)))))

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
     (append (value->reg src 'x31)
             (emit-store* layout t (core-s id) (core-i 0) (core-p 'x31)))]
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
  (define params (core-fun-params callee))
  (unless (= (length rands) (length params))
    (errorf 'emit "call ~a: ~a arguments for ~a parameters"
            code-label (length rands) (length params)))
  (define self-size (frame-layout-size layout))
  (define ret-address (qualify fun ret-label))

  (define header
    (append
     (address+ 'x30 'x27 self-size)
     (list (asm-insn 'la 'x31 (asm-sym ret-address))
           (asm-insn 'sd 'x31 'x30 0)
           (asm-insn 'la 'x31 (asm-sym (list 'layout code-label)))
           (asm-insn 'sd 'x31 'x30 8)
           (asm-insn 'sub 'x31 'x27 'x23)
           (asm-insn 'sd 'x31 'x30 16))))

  (define arg-insns
    (append*
     (for/list ([rand (in-list rands)]
                [p (in-list params)]
                [i (in-naturals)])
       (define pslot (core-fun-slot-by-id callee (core-param-slot p)))
       (unless pslot
         (errorf 'emit "callee ~a parameter slot missing" code-label))
       (define ptype (core-slot-type pslot))
       (define off (or (frame-layout-param-offset callee-layout i)
                       (errorf 'emit "callee ~a has no param offset ~a"
                               code-label i)))
       (define-values (pre r)
         (operand->reg layout ptype rand 'x29))
       (define m (store-mnemonic ptype))
       (append pre
               (if (fits12? off)
                   (list (asm-insn m r 'x30 off))
                   (append (address+ 'x31 'x30 off)
                           (list (asm-insn m r 'x31 0))))))))

  (define ret-insns
    (cond
      [(not dst) '()]
      [(core-operand-preg? dst)
       (define d (core-operand-preg-name dst))
       (if (eq? d 'x10) '() (list (asm-insn 'addi d 'x10 0)))]
      [(core-operand-slot? dst)
       (define id (core-operand-slot-id dst))
       (define t (slot-type! fun id))
       (emit-store* layout t (core-s id) (core-i 0) (core-p 'x10))]
      [else (errorf 'emit "bad call dst: ~a" dst)]))

  (append header
          arg-insns
          (list (asm-insn 'addi 'x27 'x30 0)
                (asm-insn 'j (asm-sym code-label))
                (asm-label ret-address))
          ret-insns))

;; ---------------------------------------------------------------------------
;; return

(define (return-seq)
  (list (asm-insn 'ld 'x30 'x27 0)
        (asm-insn 'ld 'x31 'x27 16)
        (asm-insn 'add 'x27 'x23 'x31)
        (asm-insn 'jalr 'x0 'x30 0)))

(define (emit-ret fun layout value)
  (define t (core-fun-ret fun))
  (cond
    [(not value) (return-seq)]
    [(and t (or (type-struct? t) (type-array? t)))
     (errorf 'emit "aggregate return is not implemented yet")]
    [else
     (define pre
       (cond
         [(core-operand-preg? value)
          (define p (core-operand-preg-name value))
          (if (eq? p 'x10) '() (list (asm-insn 'addi 'x10 p 0)))]
         [(core-operand-slot? value)
          (emit-load* layout (or t 'val) (core-p 'x10) value (core-i 0))]
         [(core-operand-imm? value)
          (list (asm-insn 'li 'x10 (core-operand-imm-value value)))]
         [(core-operand-global? value)
          (list (asm-insn 'la 'x10
                          (asm-sym (core-operand-global-label value))))]
         [(core-operand-code? value)
          (list (asm-insn 'la 'x10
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
  (make-asm
   (append*
    (for/list ([f (in-list funs)])
      (emit-fun f
                (cdr (hash-ref code-info (core-fun-label f)))
                globals
                code-info)))))
