#lang racket/base

;; asm-region 寄存器分配：每个 region 独立着色。
;;
;; 关键区别（相对旧 vasm）：
;;   - fixed 只在这个 region 里预着色；
;;   - 不把 fixed 颜色函数级 reserved；
;;   - 没有跨 region vreg；
;;   - 一个 region 的颜色不会影响另一个 region。

(provide default-available-registers
         (struct-out ar-allocation)
         allocate-region)

(require racket/list
         racket/match
         "../common/api.rkt"
         "color.rkt"
         "../asm-region/region-model.rkt"
         "../liveness/region-liveness.rkt")

(define default-available-registers asm-region-registers)

(struct ar-allocation (id colors fixed forbidden instrs effects binds)
  #:transparent)

(define (allocate-region cr lv
                         #:available [available default-available-registers]
                         #:normalize-preg [normalize values])
  (define g (ar-liveness-interference lv))
  (define fixed (ar-liveness-fixed lv))
  (define forbidden (ar-liveness-forbidden lv))
  (define vertices
    (for/list ([b (in-list (ar-checked-region-binds cr))])
      (ar-bind-name b)))
  ;; fixed 是硬约束：相邻 fixed vreg 不能同色。
  (for ([(v p) (in-hash fixed)])
    (for ([n (in-hash-keys (graph-neighbors g v))])
      (when (equal? p (hash-ref fixed n #f))
        (error 'asm-region-regalloc
               "fixed-reg conflict: ~a and ~a both on ~a" v n p))))
  (define colors
    (greedy-color g available
                  #:fixed fixed
                  #:forbidden forbidden
                  #:vertices vertices
                  #:vertex-key symbol->string))
  (for ([v (in-list vertices)])
    (unless (hash-has-key? colors v)
      (error 'asm-region-regalloc "no register for vreg ~a" v)))
  (ar-allocation (ar-checked-region-id cr)
                 colors
                 fixed
                 forbidden
                 (ar-checked-region-instrs cr)
                 (ar-checked-region-effects cr)
                 (ar-checked-region-binds cr)))
