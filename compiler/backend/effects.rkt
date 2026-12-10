#lang racket/base

;; vasm 指令的寄存器读写（0011 §5.6）
;;
;; 事实来源是 riscv-compiler/tools/instruction-effects；这里只把 vasm 的表面
;; 指令换成等价的 native 形式，然后把读写集原样返回。
;; vasm 的虚拟寄存器对 instruction-effects 来说是“不透明寄存器”，会原样出现在
;; reads/writes 里。

(provide vasm-instr-effects
         vasm-instr->native
         normalize-physical-register)

(require racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects/main.rkt"))

(define (errorf fmt . args) (apply error 'backend-effects fmt args))

(define (vasm-instr->native instr)
  (match instr
    [(list 'move d s) (list 'add d s 'x0)]
    [(list 'li d imm) (list 'addi d 'x0 imm)]
    [(list 'la d _sym) (list 'auipc d 0)]
    [(list 'shl d a b) (list 'sll d a b)]
    [(list 'shr d a b) (list 'srl d a b)]
    [(list 'sar d a b) (list 'sra d a b)]
    [(list 'cmp _cc d a b) (list 'slt d a b)]
    [(list 'load size d addr off)
     (list (case size [(8) 'ld] [(4) 'lw] [(2) 'lh] [(1) 'lb]
             [else (errorf "bad load size ~a" size)])
           d addr off)]
    [(list 'store size addr off s)
     (list (case size [(8) 'sd] [(4) 'sw] [(2) 'sh] [(1) 'sb]
             [else (errorf "bad store size ~a" size)])
           off addr s)]
    [(list 'fixed-reg _ _) #f]
    [(list head _ ...) instr]
    [_ (errorf "bad vasm instruction: ~a" instr)]))

(define (vasm-instr-effects instr)
  (define n (vasm-instr->native instr))
  (if n
      (values (instruction-read-registers n)
              (instruction-write-registers n))
      (values '() '())))

(define (normalize-physical-register r)
  (define n (register->number r))
  (if n (string->symbol (format "x~a" n)) r))
