#lang racket/base

;; 通用图着色（从 common/graph.rkt 拆出）。
;;
;; 只消费图容器与顶点集合，不构造干涉图，也不做 spill 决策。
;; 确定性：默认按“度降序 + format 字符串升序”定序，调用方可传
;; #:vertex-key 覆盖字符串键。相同输入 ⇒ 相同着色（S10/E2）。

(provide degree-order
         greedy-color
         explain-color)

(require racket/list
         data/heap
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

;; ---------------------------------------------------------------------------
;; explain/select（Chaitin）：单图、增量度数、spill 即离图
;;
;; 与 greedy-color 的区别（这也是 MIR 分配用它、不用 greedy-color 的原因）：
;;   - 先做 simplify（低度数节点压栈），再做 select（倒序回填）；
;;   - 栈上的节点在删除时 deg < k，回填时必然着色成功；
;;   - 图不可着色时只“离图”一个节点（不进栈、不占颜色），而不是批量重算。
;; 于是“spill 决策”不需要重跑 liveness / 干涉图。
;;
;; weights    : vertex -> number，spill 时取最小（负数优先，用于跨 call 变量）
;; spillable? : vertex -> boolean，false 的节点永不离图；它们不可着色时
;;              会留在 remaining 里，由调用方报错
;; 返回 (values colors spilled-vertices)。
(define (explain-color g available
                       #:available-for [available-for (lambda (_v) available)]
                       #:fixed [fixed (hash)]
                       #:forbidden [forbidden (hash)]
                       #:reserved [reserved '()]
                       #:weights [weights (hash)]
                       #:spillable? [spillable? (lambda (_v) #t)]
                       #:vertices [vertices (graph-vertices g)]
                       #:vertex-key [vertex-key (lambda (v) (format "~a" v))])
  (define k (length available))
  (define colors (make-hasheq))
  (for ([(v p) (in-hash fixed)]) (hash-set! colors v p))
  ;; remaining : 还没决定的顶点。fixed 顶点从一开始就占色，但留在图里参与度数。
  (define remaining (make-hasheq))
  (for ([v (in-list vertices)] #:unless (hash-has-key? colors v))
    (hash-set! remaining v #t))
  (define (occupies? v)
    (or (hash-has-key? remaining v) (hash-has-key? colors v)))
  (define deg (make-hasheq))
  (for ([(v _) (in-hash remaining)])
    (hash-set! deg v
               (for/sum ([n (in-hash-keys (graph-neighbors g v))] #:when (occupies? n)) 1)))
  (define (remove! v)
    (hash-remove! remaining v)
    (for ([n (in-hash-keys (graph-neighbors g v))])
      (when (hash-has-key? remaining n)
        (hash-set! deg n (sub1 (hash-ref deg n))))))
  (define (better-spill? a b)
    (cond
      [(not b) #t]
      [else
       (define ca (hash-ref weights a 0))
       (define cb (hash-ref weights b 0))
       (cond
         [(< ca cb) #t]
         [(> ca cb) #f]
         [(> (hash-ref deg a) (hash-ref deg b)) #t]
         [(< (hash-ref deg a) (hash-ref deg b)) #f]
         [else (string<? (vertex-key a) (vertex-key b))])]))
  ;; simplify：按 (度数, key) 的最小者处理，保证确定性。
  ;; 用堆 + 惰性失效项，删除节点时只把邻居的新度数压进去，整体 O((V+E) log V)。
  (define order
    (make-heap (lambda (a b)
                 (define da (car a)) (define db (car b))
                 (cond [(< da db) #t] [(> da db) #f]
                       [else (string<? (vertex-key (cdr a)) (vertex-key (cdr b)))]))))
  (for ([(v _) (in-hash remaining)]) (heap-add! order (cons (hash-ref deg v) v)))
  (define stack '())
  (define spilled '())
  (define (current-min)
    ;; 取一个仍然有效的最小项；返回 (cons degree vertex) 或 #f。
    (let loop ()
      (cond
        [(zero? (heap-count order)) #f]
        [else
         (define e (heap-min order))
         (define v (cdr e))
         (cond
           [(and (hash-has-key? remaining v) (= (car e) (hash-ref deg v)))
            (heap-remove-min! order)
            e]
           [else (heap-remove-min! order) (loop)])])))
  (define (push-degrees! v)
    (for ([n (in-hash-keys (graph-neighbors g v))])
      (when (hash-has-key? remaining n)
        (heap-add! order (cons (hash-ref deg n) n)))))
  (let loop ()
    (unless (zero? (hash-count remaining))
      (define e (current-min))
      (cond
        [(and e (< (car e) k))
         (define v (cdr e))
         (set! stack (cons v stack))
         (remove! v)
         (push-degrees! v)
         (loop)]
        [else
         ;; 没有低度数节点：挑代价最小、度数最高的可 spill 节点离图。
         (define victim
           (for/fold ([best #f]) ([v (in-hash-keys remaining)] #:when (spillable? v))
             (if (better-spill? v best) v best)))
         (when victim
           (set! spilled (cons victim spilled))
           (remove! victim)
           (push-degrees! victim)
           (loop))])))
  ;; select
  (for ([v (in-list stack)])
    (define bad (make-hash))
    (for ([n (in-hash-keys (graph-neighbors g v))])
      (define c (hash-ref colors n #f))
      (when c (hash-set! bad c #t)))
    (for ([(c _) (in-hash (hash-ref forbidden v (make-hash)))]) (hash-set! bad c #t))
    (for ([c (in-list reserved)]) (hash-set! bad c #t))
    (define pick (findf (lambda (p) (not (hash-has-key? bad p))) (available-for v)))
    (unless pick
      (error 'explain-color "vertex ~a has no free colour although deg < ~a: ~a"
             (vertex-key v) k (map vertex-key (hash-keys (graph-neighbors g v)))))
    (hash-set! colors v pick))
  (values colors (reverse spilled)))
