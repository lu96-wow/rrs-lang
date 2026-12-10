#lang racket/base

;; vasm 指令的寄存器读写（0011 §5.6）
;;
;; 事实来源是 riscv-compiler/tools/instruction-effects；vasm 的虚拟寄存器对
;; instruction-effects 来说是不透明寄存器。原生化可能展开成多条指令（例如 cmp），
;; 因此 native 函数返回指令列表；effects 对 cmp 使用表面语义，避免把内部 scratch
;; 读写误当成外部 vreg 读写。

(provide vasm-instr-effects
         vasm-instr->native
         normalize-physical-register)

(require racket/list
         racket/match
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

(define (vasm-instr-effects instr)
  (match instr
    ;; 表面语义：cmp 只读 a/b，写 d；内部展开的 scratch 不算外部 vreg。
    [(list 'cmp _ d a b) (values (list a b) (list d))]
    [(list 'li d _) (values '() (list d))]
    [(list 'fixed-reg _ _) (values '() '())]
    [else
     (define natives (vasm-instr->native instr))
     (values (append* (map instruction-read-registers natives))
             (append* (map instruction-write-registers natives)))]))

(define (normalize-physical-register r)
  (define n (register->number r))
  (if n (string->symbol (format "x~a" n)) r))
