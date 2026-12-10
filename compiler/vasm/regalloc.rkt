#lang racket/base

;; vasm 图着色寄存器分配（0011 §10.8）
;;
;; 先不 spill：没有颜色就报错。fixed-reg 是硬约束。

(provide allocatable-registers
         cross-asm-registers
         allocate-block
         allocate-liveness)

(require racket/list
         racket/match
         "../common/api.rkt"
         "model.rkt"
         "analysis.rkt")

(define (errorf fmt . args) (apply error 'vasm-regalloc fmt args))

;; 常规 BIR 发射使用的 scratch（t0-t3/t6/a0）与固定寄存器不参与 asm 自动分配。
;; s0/s1/a1-a7/t4/t5 留给 BIR 槽 home；s2-s6 留给跨 asm temp。
(define allocatable-registers
  (map (lambda (n) (string->symbol (format "x~a" n)))
       '(5 6 7 10 18 19 20 21 22 28 31)))

;; 跨 asm 块 temp 的专用寄存器：s2-s6（x18-x22）。
;; 常规 BIR 发射不使用这些寄存器，所以同一基本块内可以安全携带。
(define cross-asm-registers '(x18 x19 x20 x21 x22))

(define (allocate-block vb #:available [available allocatable-registers]
                            #:normalize-preg [normalize values])
  (allocate-liveness (vblock-vregs vb)
                     (block-liveness vb #:normalize-preg normalize)
                     #:available available
                     #:normalize-preg normalize))

;; 函数级分配：vregs 是函数内全部 vreg；lv 是 merge-liveness 的结果。
(define (allocate-liveness vregs lv #:available [available allocatable-registers]
                            #:normalize-preg [normalize values])
  (define g (liveness-interference lv))
  (define forbidden (liveness-forbidden lv))
  (define fixed (liveness-fixed lv))
  (define order (degree-order g #:vertices (hash-keys vregs) #:vertex-key symbol->string))
  ;; fixed-reg 是硬约束：两个相邻 vreg 不能固定到同一物理寄存器。
  (for ([(v p) (in-hash fixed)])
    (for ([n (in-hash-keys (graph-neighbors g v))])
      (when (equal? p (hash-ref fixed n #f))
        (errorf "fixed-reg conflict: ~a and ~a both on ~a" v n p))))
  (define colors
    (greedy-color g available
                  #:fixed fixed
                  #:forbidden forbidden
                  #:reserved (hash-keys fixed)
                  #:order order
                  #:vertex-key symbol->string))
  (for ([v (in-list order)])
    (unless (hash-has-key? colors v)
      (errorf "no register for vreg ~a" v)))
  colors)
