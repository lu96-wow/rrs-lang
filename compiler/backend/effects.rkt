#lang racket/base

;; vasm 指令的寄存器读写（0011 §5.6）
;;
;; 事实来源是 riscv-compiler/tools/instruction-effects；vasm 的虚拟寄存器对
;; instruction-effects 来说是不透明寄存器。原生化可能展开成多条指令（例如 cmp），
;; 因此 native 函数返回指令列表；effects 对 cmp 使用表面语义，避免把内部 scratch
;; 读写误当成外部 vreg 读写。
;;
;; vasm-instr-effects 的第三个返回值是“指令实际需要的效果标签”，由
;; asm-region validate 与 asm 里声明的 (effects ...) 比对。寄存器读写仍然只用于
;; liveness；effects 标签不参与寄存器分配。

(provide vasm-instr-effects
         vasm-instr-required-effects
         vasm-instr->native
         vasm-physical-register?
         normalize-physical-register)

(require racket/list
         racket/match
         racket/string
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/main.rkt"))

(define (errorf fmt . args) (apply error 'backend-effects fmt args))

;; vasm 表面指令 -> (listof native instruction)
(define (vasm-instr->native instr)
  (match instr
    [(list 'move d s) (list (list 'add d s 'x0))]
    [(list 'li d imm) (list (list 'li d imm))]
    [(list 'shl d a b) (list (list 'sll d a b))]
    [(list 'shr d a b) (list (list 'srl d a b))]
    [(list 'sar d a b) (list (list 'sra d a b))]
    [(list 'cmp cc d a b)
     (case cc
       [(eq) (list (list 'sub d a b) (list 'sltiu d d 1))]
       [(ne) (list (list 'sub d a b) (list 'sltu d 'x0 d))]
       [(lt) (list (list 'slt d a b))]
       [(le) (list (list 'slt d b a) (list 'xori d d 1))]
       [(gt) (list (list 'slt d b a))]
       [(ge) (list (list 'slt d a b) (list 'xori d d 1))]
       [else (errorf "bad cmp cc ~a" cc)])]
    [(list 'load size d addr off)
     (list (list (case size [(8) 'ld] [(4) 'lw] [(2) 'lh] [(1) 'lb]
                   [else (errorf "bad load size ~a" size)])
                 d addr off))]
    [(list 'store size addr off s)
     (list (list (case size [(8) 'sd] [(4) 'sw] [(2) 'sh] [(1) 'sb]
                   [else (errorf "bad store size ~a" size)])
                 off addr s))]
    [(list 'fixed-reg _ _) '()]
    [(list 'la _ _) (errorf "la is not part of vasm; use rt address constants / &")]
    [(list head _ ...) (list instr)]
    [_ (errorf "bad vasm instruction: ~a" instr)]))

;; 一次调用同时给出：读写集合（liveness）+ 实际效果标签（effects 校验）。
(define (vasm-instr-effects instr)
  (match instr
    ;; 表面语义：cmp 只读 a/b，写 d；内部展开的 scratch 不算外部 vreg。
    [(list 'cmp _ d a b) (values (list a b) (list d) '())]
    [(list 'li d _) (values '() (list d) '())]
    [(list 'fixed-reg _ _) (values '() '() '())]
    [else
     (define natives (vasm-instr->native instr))
     (values (append* (map instruction-read-registers natives))
             (append* (map instruction-write-registers natives))
             (vasm-instr-required-effects instr))]))

(define (vasm-instr-required-effects instr)
  (match instr
    [(list 'cmp _ _ _ _) '()]
    [(list 'li _ _) '()]
    [(list 'fixed-reg _ _) '()]
    [(list 'load _ _ _ _) '(:memory-read)]
    [(list 'store _ _ _ _) '(:memory-write)]
    [else
     (required-effects-of (vasm-instr->native instr))]))

;; ---------------------------------------------------------------------------
;; 实际效果标签
;;
;; 这里只回答“这条 native 指令是否触碰内存/CSR/trap”。寄存器读写仍由
;; instruction-effects 提供；内存位置与平台副作用不在那里建模，所以由指令
;; 助记符分类。未知助记符默认没有可证明的额外效果，编码器仍会拒绝非法指令。

(define scalar-load-heads
  '(lb lbu lh lhu lw lwu ld flw fld flq flh
    c.lw c.ld c.lwsp c.ldsp c.flw c.fld c.flwsp c.fldsp))

(define scalar-store-heads
  '(sb sh sw sd fsw fsd fsq fsh
    c.sw c.sd c.swsp c.sdsp c.fsw c.fsd c.fswsp c.fsdsp))

(define (fence-name? s)
  (or (string-prefix? s "fence")
      (string-prefix? s "sfence")
      (string-prefix? s "cbo.")))

(define (amo-name? s) (string-prefix? s "amo"))
(define (lr-name? s) (string-prefix? s "lr."))
(define (sc-name? s) (string-prefix? s "sc."))

(define (trap-name? s)
  (member s '("ecall" "ebreak" "c.ebreak")))

(define (memory-effect-tags s)
  (cond
    [(memq s scalar-load-heads) '(:memory-read)]
    [(memq s scalar-store-heads) '(:memory-write)]
    [(amo-name? s) '(:memory-read :memory-write)]
    [(lr-name? s) '(:memory-read)]
    [(sc-name? s) '(:memory-write)]
    [(fence-name? s) '(:memory-read :memory-write)]
    [else '()]))

(define (csr-effect-tags natives)
  (append
   (if (for/or ([ins (in-list natives)])
         (pair? (instruction-csr-reads ins)))
       '(:csr-read)
       '())
   (if (for/or ([ins (in-list natives)])
         (pair? (instruction-csr-writes ins)))
       '(:csr-write)
       '())))

(define (required-effects-of natives)
  (remove-duplicates
   (append*
    (for/list ([ins (in-list natives)])
      (define name (and (pair? ins) (car ins)))
      (define s (and (symbol? name) (symbol->string name)))
      (append
       (if s (memory-effect-tags s) '())
       (if (and s (trap-name? s)) '(:trap) '())
       (csr-effect-tags (list ins)))))))

;; ---------------------------------------------------------------------------
;; 寄存器名规范化 / 物理寄存器判定
;; ---------------------------------------------------------------------------

;; vasm 用这个谓词拒绝“看起来像物理寄存器”的 vreg 名，以及指令里直接出现的
;; 原始物理寄存器。物理寄存器只能通过 fixed-reg 进入分配状态。
(define (vasm-physical-register? x)
  (and (physical-register? x) #t))

(define (normalize-physical-register r)
  (define n (register->number r))
  (if n (string->symbol (format "x~a" n)) r))
