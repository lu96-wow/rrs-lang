#lang racket/base

;; 通用无向图 + 贪心图着色。
;;
;; 只被分析/分配 pass 使用：BIR 槽寄存器分配（bir/slot-regs.rkt）与
;; asm-region 局部分配（asm-region/regalloc.rkt）共享同一套干涉图/着色实现。
;; 这里不含 slot、vreg 或任何阶段表示；节点只需能被 hash 与比较。
;;
;; 确定性：默认按“度降序 + format 字符串升序”定序，调用方可传
;; #:vertex-key 覆盖字符串键。相同输入 ⇒ 相同着色（S10/E2 的实现侧要求）。

(provide (struct-out graph)
         make-graph
         graph-add-vertex!
         graph-add-edge!
         graph-neighbors
         graph-vertices
         graph-degree
         graph-adjacent?
         degree-order
         greedy-color
         graph-reachable
         graph-unreachable)

(require racket/list
         "hash.rkt")

(struct graph (adj order) #:transparent #:mutable)     ; adj : hash vertex -> hash neighbor -> #t
                                             ; order : 插入序，仅用于确定性遍历

(define (make-graph) (graph (make-hash) '()))

(define (graph-add-vertex! g v)
  (unless (hash-has-key? (graph-adj g) v)
    (hash-set! (graph-adj g) v (make-hash))
    (set-graph-order! g (append (graph-order g) (list v))))
  g)

(define (graph-vertices g) (graph-order g))

(define (graph-neighbors g v)
  (hash-ref (graph-adj g) v (lambda () (make-hash))))

(define (graph-degree g v)
  (hash-count (graph-neighbors g v)))

(define (graph-adjacent? g a b)
  (hash-has-key? (graph-neighbors g a) b))

(define (graph-add-edge! g a b)
  (unless (equal? a b)
    (graph-add-vertex! g a)
    (graph-add-vertex! g b)
    (hash-set! (graph-neighbors g a) b #t)
    (hash-set! (graph-neighbors g b) a #t))
  g)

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
;;   available : 可用颜色（按优先级）
;;   fixed     : vertex -> color，预着色；不参与自动选择
;;   forbidden : vertex -> hash color -> #t，该顶点不能用的颜色
;;   reserved  : 额外全局保留色（例如 vasm 已固定给别的 vreg 的物理寄存器）
;;   vertices  : 参与自动着色的顶点（默认图里全部顶点）
;; 返回 hash vertex -> color；无法着色的顶点不会出现在结果里，由调用方决定报错或 spill。
(define (greedy-color g available
                      #:fixed [fixed (hash)]
                      #:forbidden [forbidden (hash)]
                      #:reserved [reserved '()]
                      #:vertices [vertices (graph-vertices g)]
                      #:order [order #f]
                      #:vertex-key [vertex-key (lambda (v) (format "~a" v))])
  (define colors (make-hash))
  (for ([(v p) (in-hash fixed)])
    (hash-set! colors v p))
  (define reserved-set (set->hash reserved))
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
      (define pick (findf (lambda (p) (not (hash-has-key? bad p))) available))
      (when pick (hash-set! colors v pick))))
  colors)

;; 图遍历：entry + successors 函数。用于 BIR/core CFG 的可达性。
(define (graph-reachable entry successors)
  (define seen (make-hash))
  (let walk ([n entry])
    (unless (hash-has-key? seen n)
      (hash-set! seen n #t)
      (for ([s (in-list (successors n))])
        (walk s))))
  seen)

(define (graph-unreachable order reachable)
  (for/list ([n (in-list order)] #:unless (hash-has-key? reachable n))
    n))
