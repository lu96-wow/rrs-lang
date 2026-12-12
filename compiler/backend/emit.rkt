#lang racket/base

;; backend/emit：BIR -> RV64 native 指令。
;;
;; 只读 machine-code 的 slot-allocation；不计算 liveness/着色。
;; i-spill/i-reload 永远访问帧槽；普通 slot-load/store 按当前指令处 home 选择路径。

(provide (struct-out native-line)
         emit-bir-code
         emit-asm-lines
         emit-bir
         segments->blocks
         native-insns-size
         native-lines
         asm-spill-load
         asm-spill-store)

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../layout/api.rkt")

(define (errorf fmt . args) (apply error 'backend-emit fmt args))

;; 立即数（changes/0010 §3）
(define UNDEFINED 35)

;; emit 内部的一条 native 指令：所属 BIR 指令内的相对偏移 + 指令 datum + source。
;; marks 的 lines 用这个结构，而不是弱类型 tuple；编码边界仍然只消费 datum。
(struct native-line (rel datum src) #:transparent)

(define (kind->segment-kind k)
  (case k
    [(text) 'code]
    [(bss) 'hole]
    [else 'data]))

(define (module->key path kind) (list path kind))

(define (path-list p) (if (symbol? p) (list p) p))

;; ---------------------------------------------------------------------------
;; 小工具

(define (fits12? n) (and (exact-integer? n) (<= -2048 n 2047)))

(define (li-or-addi r n)
  (if (fits12? n) (list (list 'addi r 'x0 n)) (list (list 'li r n))))

(define (plus r base n)                       ; r ← base + n
  (cond
    [(zero? n) (list (list 'addi r base 0))]
    [(fits12? n) (list (list 'addi r base n))]
    [else (append (li-or-addi r n) (list (list 'add r r base)))]))

;; 当前函数的 BIR 槽 -> 物理寄存器 home（由 bir/slot-regs.rkt 计算）。
;; #f 表示所有槽按内存处理。
(define current-slot-regs (make-parameter #f))

;; 当前 BIR 指令处的 home 表；#f 回退到 current-slot-regs。
;; 表里 slot -> #f 表示该 interval 走帧槽。
(define current-instr-homes (make-parameter #f))

(define (slot-global-home s)
  (define regs (current-slot-regs))
  (and regs (hash-ref regs s #f)))

(define (slot-home-in homes s)
  (if homes
      (hash-ref homes s #f)
      (slot-global-home s)))

(define (slot-home s)
  (slot-home-in (current-instr-homes) s))

(define (load-mnemonic t)
  (cond
    [(type-bool? t) 'lbu]
    [(int-type? t)
     (case (bnum-width t)
       [(8)  (if (bnum-signed? t) 'lb  'lbu)]
       [(16) (if (bnum-signed? t) 'lh  'lhu)]
       [(32) (if (bnum-signed? t) 'lw  'lwu)]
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

;; 把寄存器里的值按 t 规范化到 64 位规范值。
;; 用于 home 寄存器写回，以及 bool 从外部内存 load 后的收口。
(define (normalize-reg r t)
  (cond
    [(type-bool? t) (list (list 'andi r r 1))]
    [(and (int-type? t) (< (bnum-width t) 64))
     (define w (bnum-width t))
     (define sh (- 64 w))
     (list (list 'slli r r sh)
           (list (if (bnum-signed? t) 'srai 'srli) r r sh))]
    [else '()]))

(define (slot-load-mem-at r base s)
  (define m (load-mnemonic (slot-type s)))
  (define off (slot-off s))
  (define insns
    (cond
      [(fits12? off) (list (list m r base off))]
      [(eq? r base)
       ;; 大偏移且 r 同时是 base：先把地址算到 t6，再加载。
       (append (li-or-addi 't6 off)
               (list (list 'add r base 't6)
                     (list m r r 0)))]
      [else (append (plus r base off) (list (list m r r 0)))]))
  (if (type-bool? (slot-type s))
      (append insns (normalize-reg r (slot-type s)))
      insns))

(define (slot-store-mem-at base s r)          ; r 不得是 t6（大偏移内存路径）
  (when (eq? r 't6)
    (errorf "slot-store: value register t6 conflicts with address scratch"))
  (define m (store-mnemonic (slot-type s)))
  (define off (slot-off s))
  (cond
    [(fits12? off) (list (list m off base r))]
    [else (append (plus 't6 base off) (list (list m 0 't6 r)))]))

(define (slot-load-mem r s) (slot-load-mem-at r 's11 s))
(define (slot-store-mem s r) (slot-store-mem-at 's11 s r))

;; asm vreg frame spill 使用的纯内存 load/store（不看 instr-homes）。
;; asm-region/lower 用它们把 spill slot 与 scratch 之间搬运。
(define (asm-spill-load r s) (slot-load-mem r s))
(define (asm-spill-store s r) (slot-store-mem s r))

(define (slot-load r s)
  (define p (slot-home s))
  (cond
    [(and p (eq? p r)) '()]
    [p (list (list 'addi r p 0))]
    [else (slot-load-mem r s)]))

(define (slot-store s r)
  (define p (slot-home s))
  (cond
    [p
     ;; home 永远保存规范化后的 64 位值。
     (append (if (eq? p r) '() (list (list 'addi p r 0)))
             (normalize-reg p (slot-type s)))]
    [else (slot-store-mem s r)]))

;; 调用者写 callee 参数槽：base 是目标帧基址，s 是 callee 的参数 slot。
(define (slot-load-at r base s) (slot-load-mem-at r base s))
(define (slot-store-at base s r) (slot-store-mem-at base s r))

;; 目标地址已经在寄存器 addr 里时使用。
(define (load-scalar-at r addr t)
  (define insns (list (list (load-mnemonic t) r addr 0)))
  (if (type-bool? t) (append insns (normalize-reg r t)) insns))

(define (store-scalar-at addr t r)
  (list (list (store-mnemonic t) 0 addr r)))


;; ---------------------------------------------------------------------------
;; 块切分：跳转目标必须是块头

(define (segments->blocks entry-label instrs)
  (define (label-chain id) (append entry-label (list 'l id)))
  (define (mk head items) (cons 'block (cons (list head) items)))
  (define instrs*
    (if (and (pair? instrs) (i-label? (car instrs)))
        (cons (list 'jal 'x0 (label-chain (i-label-id (car instrs)))) instrs)
        instrs))
  (let loop ([is instrs*] [cur '()] [cur-head entry-label] [out '()])
    (cond
      [(null? is) (reverse (cons (mk cur-head (reverse cur)) out))]
      [(i-label? (car is))
       (loop (cdr is) '() (label-chain (i-label-id (car is)))
             (cons (mk cur-head (reverse cur)) out))]
      [else (loop (cdr is) (cons (car is) cur) cur-head out)])))


;; native 指令列表里可能夹着 i-label（例如调用点 label）。label 占 0 字节。
(define (native-insns-size insns)
  (for/sum ([i (in-list insns)] #:unless (i-label? i))
    (instruction-size i #:word-size 'rv64)))

;; ---------------------------------------------------------------------------
;; 一个 BIR code

(define (global-type-of label by-global)
  (or (hash-ref by-global label #f)
      (errorf "unknown global type for label ~a" label)))

(define (emit-bir-code mc by-global by-sym desc-of image has-image?)
  (define c (machine-code-code mc))
  (define alloc (machine-code-slot-alloc mc))
  (define layout (bir-code-layout c))
  (define size (frame-layout-size layout))
  (define all-slots (frame-layout-slots layout))
  (define ret (bir-code-ret c))
  (define sret-slot
    (and (or (type-struct? ret) (type-array? ret))
         (let ([ps (bir-code-params c)])
           (and (pair? ps) (last ps)))))
  (define (label-chain id) (append (bir-code-label c) (list 'l id)))
  (define val-slots
    (sort (filter (lambda (s) (eq? (slot-region s) 'value)) all-slots)
          < #:key slot-off))
  (parameterize ([current-slot-regs (slot-allocation-regs alloc)])
    (define val-prologue
      (append* (for/list ([s (in-list val-slots)])
                 (append (li-or-addi 't0 UNDEFINED) (slot-store s 't0)))))
    ;; 参数槽只在入口处 home 仍生效时从帧槽装入。
    ;;
    ;; 注意：regalloc 的 clobber spill 会在 call 前插入 i-spill/i-reload，
    ;; 这些指令不在 build-instr-homes 的表里。如果函数的第一条指令正好是
    ;; 插入的 i-spill（例如函数体第一句就是调用），不能因此认为入口没有
    ;; home；否则所有参数 prologue 都会被跳过，参数寄存器留下调用者的
    ;; scratch 值。这里跳过插入的 spill/reload，取第一条有 home 表的原始
    ;; 指令；实在没有就回退到全局 regs。
    (define entry-homes
      (let* ([instr-homes (slot-allocation-instr-homes alloc)]
             [b (and (pair? (bir-code-blocks c)) (car (bir-code-blocks c)))]
             [is (and b (bir-block-instrs b))]
             [t (and b (bir-block-term b))])
        (or (for/first ([i (in-list (or is '()))]
                        #:unless (or (i-spill? i) (i-reload? i)))
              (hash-ref instr-homes i #f))
            (and t (hash-ref instr-homes t #f))
            (slot-allocation-regs alloc))))
    (define param-prologue
      (append*
       (for/list ([off (in-list (frame-layout-param-slots layout))])
         (define s (findf (lambda (sl) (= (slot-off sl) off)) all-slots))
         (define p (and s (slot-home-in entry-homes s)))
         (if p (slot-load-mem p s) '()))))
    (define prologue (append val-prologue param-prologue))
    (define offset
      (if (null? prologue)
          0
          (native-insns-size prologue)))
    (define body-rev '())
    (define marks-rev '())
    ;; prologue 没有对应的 BIR 指令，但要有地址 -> 函数的归因。
    (set! marks-rev
          (cons (list (bir-code-label c) #f -1 0
                      (synthetic-source (bir-code-src c))
                      '())
                marks-rev))
    (for ([i (in-list (bir-code-instrs c))] [ordinal (in-naturals)])
      (define-values (ins lines)
        (parameterize ([current-instr-homes (slot-home-map-at alloc i)])
          (if (i-asm? i)
              (emit-asm-lines i)
              (let ([ins (emit-bir i size by-global by-sym desc-of label-chain image has-image? sret-slot)])
                (values ins
                        (native-lines
                         (for/list ([x (in-list ins)])
                           (cons x (i-src i)))))))))
      (set! body-rev (append body-rev ins))
      (define src (i-src i))
      (set! marks-rev
            (cons (list (bir-code-label c) i ordinal offset src lines)
                  marks-rev))
      (set! offset (+ offset (native-insns-size ins))))
    (values (append prologue body-rev)
            (reverse marks-rev))))

;; li 的字节数随值变化；统一补到最大固定宽度 40B。
;; 地址值不能影响 code 尺寸，否则 measure 与 encode 会不一致（E2/E8）。
(define (emit-address-const value)
  (define insn (list 'li 't0 value))
  (define n (instruction-size insn #:word-size 'rv64))
  (define target 40)
  (when (> n target)
    (errorf "address constant too wide: ~x" value))
  (append (list insn) (make-list (quotient (- target n) 4) '(nop))))

(define (emit-bir i size by-global by-sym desc-of label-chain image has-image? sret-slot)
  (cond
    [(i-label? i) (list i)]
    [(i-jump? i) (list (list 'jal 'x0 (label-chain (i-jump-id i))))]
    [(i-brz? i) (append (slot-load 't0 (i-brz-a i))
                        (list (list 'beq (label-chain (i-brz-id i)) 't0 'x0)))]
    [(i-brnz? i) (append (slot-load 't0 (i-brnz-a i))
                         (list (list 'bne (label-chain (i-brnz-id i)) 't0 'x0)))]
    [(i-const? i)
     (define op (i-const-op i))
     (append (cond
               [(exact-integer? op) (li-or-addi 't0 op)]
               [(eq? (car op) 'layout)
                ;; op = (layout symbol kind)；kind ∈ addr/end/size/align。
                ;; 固定宽度：地址值不影响尺寸，measure 与 encode 一致。
                (unless has-image?
                  (errorf "layout symbol ~a used without an layout module" (cadr op)))
                (define s
                  (and image
                       (or (lookup-symbol image (cadr op))
                           (errorf "layout symbol not found: ~a" (cadr op)))))
                (define addr
                  (if s
                      (case (caddr op)
                        [(addr) (layout-symbol-addr s)]
                        [(end) (or (layout-symbol-end s)
                                   (errorf "layout symbol ~a has no end" (cadr op)))]
                        [(size) (layout-symbol-size s)]
                        [(align) (layout-symbol-align s)]
                        [else (errorf "bad layout constant kind: ~a" (caddr op))])
                      0))
                (emit-address-const addr)]
               [(eq? (car op) 'entry)
                (list (list 'la-pcrel 't0 (cdr op)))]
               [(eq? (car op) 'image)
                ;; v1 兼容：旧 (image . symbol) 只表示地址。
                (unless has-image?
                  (errorf "layout symbol ~a used without an layout module" (cdr op)))
                (define addr (if image
                                 (or (layout-symbol-address image (cdr op))
                                     (errorf "layout symbol not found: ~a" (cdr op)))
                                 0))
                (emit-address-const addr)]
               [else (list (list 'la-pcrel 't0 (cdr op)))])
             (slot-store (i-const-dst i) 't0))]
    [(i-mov? i) (append (slot-load 't0 (i-mov-src i)) (slot-store (i-mov-dst i) 't0))]
    [(i-binop? i) (emit-binop i)]
    [(i-norm? i) (emit-norm i)]
    [(i-cmp? i) (emit-cmp i)]
    [(i-load? i) (emit-load i)]
    [(i-store? i) (emit-store i)]
    [(i-addrof? i) (append (plus 't0 's11 (slot-off (i-addrof-slot i)))
                           (slot-store (i-addrof-dst i) 't0))]
    [(i-addr? i)
     (append (slot-load 't0 (i-addr-base i))
             (match (i-addr-off i)
               [(? exact-integer? n) (if (zero? n) '() (append (li-or-addi 't1 n) (list (list 'add 't0 't0 't1))))]
               [s (append (slot-load 't1 s) (list (list 'add 't0 't0 't1)))])
             (slot-store (i-addr-dst i) 't0))]
    [(i-copy-at? i)
     (append (slot-load 't3 (i-copy-at-dst i))
             (slot-load 't4 (i-copy-at-src i))
             (emit-copy-bytes 't4 't3 (i-copy-at-size i)))]
    [(i-zero? i)
     (define s (i-zero-dst i))
     (append (plus 't3 's11 (slot-off s))
             (emit-zero-bytes 't3 (type-size (i-zero-type i))))]
    [(i-global-get? i)
     (define t (global-type-of (i-global-get-label i) by-global))
     (append (list (list 'la-pcrel 't0 (i-global-get-label i)))
             (load-scalar-at 't0 't0 t)
             (slot-store (i-global-get-dst i) 't0))]
    [(i-global-set? i)
     (define t (global-type-of (i-global-set-label i) by-global))
     (append (slot-load 't1 (i-global-set-src i))
             (list (list 'la-pcrel 't0 (i-global-set-label i)))
             (store-scalar-at 't0 t 't1))]
    [(i-call? i) (emit-call i size by-sym desc-of label-chain)]
    [(i-tailcall? i) (emit-tailcall i size by-sym label-chain)]
    [(i-ret? i) (emit-ret i sret-slot)]
    [(i-asm? i) (emit-asm i)]
    [(i-spill? i)
     (define s (i-spill-slot i))
     (define p (slot-global-home s))
     (if p (slot-store-mem s p) '())]
    [(i-reload? i)
     (define s (i-reload-slot i))
     (define p (slot-global-home s))
     (if p (slot-load-mem p s) '())]
    [else (errorf "cannot emit: ~a" i)]))

(define (emit-binop i)
  (define op (i-binop-op i))
  (define a (i-binop-a i))
  (define b (i-binop-b i))
  (define mneu
    (case op
      [(add) 'add] [(sub) 'sub] [(*) 'mul]
      [(div) 'div] [(rem) 'rem]
      [(divu) 'divu] [(remu) 'remu]
      [(and) 'and] [(or) 'or] [(xor) 'xor]
      [(shl) 'sll] [(shr) 'srl] [(sar) 'sra]
      [else (errorf "unknown binop ~a" op)]))
  (append
   (if (exact-integer? a) (li-or-addi 't0 a) (slot-load 't0 a))
   (if (exact-integer? b) (li-or-addi 't1 b) (slot-load 't1 b))
   (list (list mneu 't2 't0 't1))
   (slot-store (i-binop-dst i) 't2)))

(define (emit-cmp i)
  (define cc (i-cmp-cc i))
  (define a (i-cmp-a i))
  (define b (i-cmp-b i))
  (define seq
    (case cc
      [(eq) '((sub t2 t0 t1) (sltiu t2 t2 1))]
      [(ne) '((sub t2 t0 t1) (sltu t2 x0 t2))]
      [(lt) '((slt t2 t0 t1))]
      [(ge) '((slt t2 t0 t1) (xori t2 t2 1))]
      [(gt) '((slt t2 t1 t0))]
      [(le) '((slt t2 t1 t0) (xori t2 t2 1))]
      [(ltu) '((sltu t2 t0 t1))]
      [(geu) '((sltu t2 t0 t1) (xori t2 t2 1))]
      [(gtu) '((sltu t2 t1 t0))]
      [(leu) '((sltu t2 t1 t0) (xori t2 t2 1))]
      [else (errorf "unknown cmp ~a" cc)]))
  (append
   (if (exact-integer? a) (li-or-addi 't0 a) (slot-load 't0 a))
   (if (exact-integer? b) (li-or-addi 't1 b) (slot-load 't1 b))
   seq
   (slot-store (i-cmp-dst i) 't2)))

;; 把 src 的低 width 位按 signed? 规范化到 64 位寄存器，再存回 dst。
;; width = 64 时是 no-op；backend 不解释 type 的其它属性。
(define (emit-norm i)
  (define t (i-norm-type i))
  (define w (bnum-width t))
  (unless (and w (memq w '(8 16 32 64)))
    (errorf "i-norm: expected a bnum type, got ~a" t))
  (define sh (- 64 w))
  (append
   (slot-load 't0 (i-norm-src i))
   (if (zero? sh)
       '()
       (list (list 'slli 't0 't0 sh)
             (list (if (bnum-signed? t) 'srai 'srli) 't0 't0 sh)))
   (slot-store (i-norm-dst i) 't0)))

(define (emit-load i)
  (define t (i-load-type i))
  (define off (i-load-off i))
  (append
   (slot-load 't0 (i-load-addr i))
   (cond
     [(and (exact-integer? off) (zero? off)) '()]
     [(exact-integer? off) (append (li-or-addi 't1 off) (list (list 'add 't0 't0 't1)))]
     [else (append (slot-load 't1 off) (list (list 'add 't0 't0 't1)))])
   (list (list (load-mnemonic t) 't1 't0 0))
   (if (type-bool? t) (normalize-reg 't1 t) '())
   (slot-store (i-load-dst i) 't1)))

;; Byte-wise copy between two address registers.  Handles unaligned/foreign
;; layouts; size is a compile-time byte count.
(define (emit-copy-bytes src-reg dst-reg n)
  (append*
   (for/list ([off (in-range n)])
     (list (list 'lbu 't5 src-reg off)
           (list 'sb off dst-reg 't5)))))

(define (emit-zero-bytes base-reg n)
  (append*
   (for/list ([off (in-range n)])
     (list (list 'sb off base-reg 'x0)))))

(define (emit-store i)
  (define t (i-store-type i))
  (define off (i-store-off i))
  (append
   (slot-load 't0 (i-store-addr i))
   (cond
     [(and (exact-integer? off) (zero? off)) '()]
     [(exact-integer? off) (append (li-or-addi 't1 off) (list (list 'add 't0 't0 't1)))]
     [else (append (slot-load 't1 off) (list (list 'add 't0 't0 't1)))])
   (slot-load 't2 (i-store-src i))
   (list (list (store-mnemonic t) 0 't0 't2))))

(define (return-seq)
  (list (list 'ld 't1 's11 0)
        (list 'ld 't2 's11 16)
        (list 'add 's11 's7 't2)
        (list 'jalr 'x0 't1 0)))

(define (emit-ret i sret-slot)
  (define v (i-ret-value i))
  (cond
    [(not v) (return-seq)]
    [else
     (define t (slot-type v))
     (if (or (type-struct? t) (type-array? t))
         (begin
           (unless sret-slot
             (errorf "aggregate return has no sret parameter"))
           (append
            ;; Read the hidden pointer from the frame, not a register home:
            ;; it is an ABI parameter, not a normal BIR value.
            (slot-load-mem 't3 sret-slot)
            (plus 't4 's11 (slot-off v))
            (emit-copy-bytes 't4 't3 (type-size t))
            (return-seq)))
         (append (slot-load 'a0 v) (return-seq)))]))

(define (emit-call i size by-sym desc-of label-chain)
  (define callee (hash-ref by-sym (i-call-sym i)
                           (lambda () (errorf "call to unknown code ~a" (i-call-sym i)))))
  (define ret-id (i-call-ret-id i))
  (define ret-chain (label-chain ret-id))
  (append
   (plus 't0 's11 size)
   (list (list 'la-pcrel 't1 ret-chain)
         (list 'sd 0 't0 't1)
         (list 'la-pcrel 't1 (append (bir-code-label callee) '(layout)))
         (list 'sd 8 't0 't1)
         (list 'sub 't1 's11 's7)
         (list 'sd 16 't0 't1))
   (append*
    (for/list ([r (in-list (i-call-rands i))] [p (in-list (bir-code-params callee))])
      (define pt (slot-type p))
      (if (or (type-struct? pt) (type-array? pt))
          (append (plus 't3 't0 (slot-off p))
                  (plus 't4 's11 (slot-off r))
                  (emit-copy-bytes 't4 't3 (type-size pt)))
          (append (slot-load 't1 r)
                  (plus 't2 't0 (slot-off p))
                  (store-scalar-at 't2 pt 't1)))))
   (list (list 'addi 's11 't0 0))
   (list (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee)))
   (list (i-label ret-id (synthetic-source (i-src i))))
   (if (and (i-call-dst i)
            (not (let ([t (slot-type (i-call-dst i))])
                   (or (type-struct? t) (type-array? t)))))
       (slot-store (i-call-dst i) 'a0)
       '())))


;; native 指令序列 -> native-line。label 占 0 字节，不进入 lines。
;; pairs : (listof (cons native-instr source))
(define (native-lines pairs)
  (let loop ([ps pairs] [rel 0] [out '()])
    (cond
      [(null? ps) (reverse out)]
      [else
       (define p (car ps))
       (define x (car p))
       (define src (cdr p))
       (cond
         [(i-label? x) (loop (cdr ps) rel out)]
         [else
          (loop (cdr ps)
                (+ rel (instruction-size x #:word-size 'rv64))
                (cons (native-line rel x src) out))])])))

;; i-asm 的 native 指令 + 逐条 source。
;; region 边界 load/store 由 emitter 生成，继承 asm 表达式的 src；
;; raw 指令展开出的每条 native 继承该 raw 指令的 src。
(define (emit-asm-lines i)
  (define region-src (i-asm-src i))
  (define (with-src ins src)
    (for/list ([x (in-list ins)]) (cons x src)))
  (define pre
    (append*
     (for/list ([b (in-list (i-asm-bind i))] #:when (memq (cadr b) '(in inout)))
       (define preg (car b))
       (define slot (caddr b))
       (if slot (with-src (slot-load preg slot) region-src) '()))))
  (define body
    (append*
     (for/list ([ai (in-list (i-asm-instrs i))])
       (define datum (asm-instr-datum ai))
       (if (and (pair? datum) (eq? (car datum) 'fixed-reg))
           '()
           (with-src (list datum) (asm-instr-src ai))))))
  (define post
    (append*
     (for/list ([b (in-list (i-asm-bind i))] #:when (memq (cadr b) '(out inout)))
       (define preg (car b))
       (define slot (caddr b))
       (if slot (with-src (slot-store slot preg) region-src) '()))))
  (define lines (native-lines (append pre body post)))
  (values (map native-line-datum lines) lines))

(define (emit-asm i)
  (define-values (ins _lines) (emit-asm-lines i))
  ins)

(define (emit-tailcall i size by-sym label-chain)
  (define callee (hash-ref by-sym (i-tailcall-sym i)
                           (lambda () (errorf "tailcall to unknown code ~a" (i-tailcall-sym i)))))
  (define target-layout (bir-code-layout callee))
  (define target-size (frame-layout-size target-layout))
  (define (copy-args base)
    (append*
     (for/list ([r (in-list (i-tailcall-rands i))]
                [p (in-list (bir-code-params callee))])
       (define pt (slot-type p))
       (if (or (type-struct? pt) (type-array? pt))
           (append (plus 't3 base (slot-off p))
                   (plus 't4 's11 (slot-off r))
                   (emit-copy-bytes 't4 't3 (type-size pt)))
           (append (slot-load 't1 r)
                   (plus 't2 base (slot-off p))
                   (store-scalar-at 't2 pt 't1))))))
  (if (<= target-size size)
      (append
       ;; 覆盖本帧 layout；返回地址与父帧偏移属于目标帧，保持不变。
       (list (list 'la-pcrel 't1 (append (bir-code-label callee) '(layout)))
             (list 'sd 8 's11 't1))
       (copy-args 's11)
       (list (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee))))
      ;; 目标帧更大：v1 退化为普通调用 + 当前帧返回。语义仍是尾调用。
      (let ([ret-chain (label-chain (i-tailcall-ret-id i))])
        (append
         (plus 't0 's11 size)
         (list (list 'la-pcrel 't1 ret-chain)
               (list 'sd 0 't0 't1)
               (list 'la-pcrel 't1 (append (bir-code-label callee) '(layout)))
               (list 'sd 8 't0 't1)
               (list 'sub 't1 's11 's7)
               (list 'sd 16 't0 't1))
         (copy-args 't0)
         (list (list 'addi 's11 't0 0)
               (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee))
               (i-label (i-tailcall-ret-id i) (synthetic-source (i-src i)))
               (list 'ld 't1 's11 0)
               (list 'ld 't2 's11 16)
               (list 'add 's11 's7 't2)
               (list 'jalr 'x0 't1 0))))))
