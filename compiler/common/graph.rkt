#lang racket/base

;; 通用无向图容器 + 可达性。
;;
;; 着色（degree-order / greedy-color）在 regalloc/color.rkt。
;; 这里不含 slot、vreg 或任何阶段表示；节点只需能被 hash 与比较。

(provide (struct-out graph)
         make-graph
         graph-add-vertex!
         graph-add-edge!
         graph-neighbors
         graph-vertices
         graph-degree
         graph-adjacent?
         graph-reachable
         graph-unreachable)

(require racket/list)

(struct graph (adj order) #:transparent #:mutable) ; adj : hasheq vertex -> hasheq neighbor -> #t
                                                   ; order : 插入序，仅用于确定性遍历

;; 顶点是「身份」：图容器用 eq? 哈希（节点/区间对象只在分配器里建一次）。
(define (make-graph) (graph (make-hasheq) '()))

(define (graph-add-vertex! g v)
  (unless (hash-has-key? (graph-adj g) v)
    (hash-set! (graph-adj g) v (make-hasheq))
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
