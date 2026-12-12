#lang racket/base

;; 通用图着色（从 common/graph.rkt 拆出）。
;;
;; 只消费图容器与顶点集合，不构造干涉图，也不做 spill 决策。
;; 确定性：默认按“度降序 + format 字符串升序”定序，调用方可传
;; #:vertex-key 覆盖字符串键。相同输入 ⇒ 相同着色（S10/E2）。

(provide degree-order
         greedy-color)

(require racket/list
         "../common/api.rkt")

;; 度降序；同度时用 vertex-key 的字符串序，保证确定性。
(define (degree-order g
                      #:vertices [vertices (graph-vertices g)]
                      #:vertex-key [vertex-key (lambda (v) (format "~a" v))])
  (sort (for/list ([v (in-list vertices)]) v)
        (lambda (a b)
          (define da (graph-degree g a))
          (define db (graph-degree g b))
          (if (= da db)
              (string<? (vertex-key a) (vertex-key b))
              (> da db)))))

;; 贪心着色。
;;   available : 默认可用颜色（按优先级）
;;   available-for : 可选，vertex -> 该顶点的可用颜色（按优先级）
;;   fixed     : vertex -> color，预着色；不参与自动选择
;;   forbidden : vertex -> hash color -> #t，该顶点不能用的颜色
;;   reserved  : 额外全局保留色（例如 asm 已固定给别的 vreg 的物理寄存器）
;;   vertices  : 参与自动着色的顶点（默认图里全部顶点）
;; 返回 hash vertex -> color；无法着色的顶点不会出现在结果里，由调用方决定报错或 spill。
(define (greedy-color g available
                      #:available-for [available-for (lambda (_v) available)]
                      #:fixed [fixed (hash)]
                      #:forbidden [forbidden (hash)]
                      #:reserved [reserved '()]
                      #:vertices [vertices (graph-vertices g)]
                      #:order [order #f]
                      #:vertex-key [vertex-key (lambda (v) (format "~a" v))])
  (define colors (make-hash))
  (for ([(v p) (in-hash fixed)])
    (hash-set! colors v p))
  (define reserved-set
    (for/hash ([c (in-list reserved)]) (values c #t)))
  (for ([v (in-list (or order (degree-order g #:vertices vertices #:vertex-key vertex-key)))])
    (unless (hash-has-key? colors v)
      (define bad (make-hash))
      (for ([n (in-hash-keys (graph-neighbors g v))])
        (define c (hash-ref colors n #f))
        (when c (hash-set! bad c #t)))
      (for ([(c _) (in-hash (hash-ref forbidden v (make-hash)))])
        (hash-set! bad c #t))
      (for ([(c _) (in-hash reserved-set)])
        (hash-set! bad c #t))
      (define pick
        (findf (lambda (p) (not (hash-has-key? bad p)))
               (available-for v)))
      (when pick (hash-set! colors v pick))))
  colors)
