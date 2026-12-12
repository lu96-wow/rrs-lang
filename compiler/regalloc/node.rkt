#lang racket/base

;; 通用分配节点与干涉图。
;;
;; 这里不认识 asm：asm-region 把 asm vreg 转成同一 alloc-node 表示。
;; 槽节点与 asm 节点的区别只体现在字段：
;;   - 槽 interval：owner = slot，一个 live interval 一个节点，不可 spill；
;;   - asm vreg：owner = vreg，一个 vreg 一个节点，可 spill，coalesce = 源槽。

(provide (struct-out alloc-node)
         node-var
         node-owner
         node-ranges
         node-candidates
         node-fixed
         node-forbidden
         node-coalesce
         node-spill-cost
         node-spillable?
         node-key
         slot-node?
         ranges-overlap?
         node-overlap?
         node-interference
         (struct-out live-event)
         node-interference-live
         slot-registers
         allocatable-registers
         slot-only-forbidden)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt")

(define slot-registers slot-home-registers)
(define allocatable-registers machine-registers)
(define slot-only-forbidden
  (for/hash ([c (in-list allocatable-registers)]
             #:unless (memq c slot-registers))
    (values c #t)))

;; var        : 节点身份（slot 或 asm-vreg）
;; owner      : 分组身份（槽 interval 用 slot；asm vreg 用 vreg）
;; ranges     : (listof (cons start end))
;; candidates : (listof preg)，按优先级
;; fixed      : preg | #f
;; forbidden  : hash preg -> #t
;; coalesce   : owner key | #f；与另一节点的 owner 相等时不加干涉边
;; spill-cost : number
;; spillable? : boolean
;; key        : 确定性字符串
(struct alloc-node
  (var owner ranges candidates fixed forbidden coalesce spill-cost spillable? key)
  #:transparent)

(define (node-var n) (alloc-node-var n))
(define (node-owner n) (alloc-node-owner n))
(define (node-ranges n) (alloc-node-ranges n))
(define (node-candidates n) (alloc-node-candidates n))
(define (node-fixed n) (alloc-node-fixed n))
(define (node-forbidden n) (alloc-node-forbidden n))
(define (node-coalesce n) (alloc-node-coalesce n))
(define (node-spill-cost n) (alloc-node-spill-cost n))
(define (node-spillable? n) (alloc-node-spillable? n))
(define (node-key n) (alloc-node-key n))

(define (slot-node? n)
  (and (alloc-node? n) (slot? (alloc-node-owner n))))

(define (ranges-overlap? a b)
  (for*/or ([ra (in-list a)] [rb (in-list b)])
    (and (<= (car ra) (cdr rb))
         (<= (car rb) (cdr ra)))))

(define (node-overlap? a b)
  (ranges-overlap? (node-ranges a) (node-ranges b)))

;; coalesced out/inout 与其源槽不互相干涉；其它 overlap 才加边。
(define (coalesced-pair? a b)
  (or (and (alloc-node-coalesce a)
           (eq? (alloc-node-coalesce a) (alloc-node-owner b)))
      (and (alloc-node-coalesce b)
           (eq? (alloc-node-coalesce b) (alloc-node-owner a)))))

;; 一对一加干涉边（coalesce 对不加边）。
(define (add-interference-edge! g a b)
  (unless (or (eq? a b) (coalesced-pair? a b))
    (graph-add-edge! g a b)))

;; 按 live range 两两重叠建图：O(N²) 判重叠。
;; 仅用于小图 / 测试；MIR 分配走 node-interference-live。
(define (node-interference nodes)
  (define g (make-graph))
  (for ([n (in-list nodes)]) (graph-add-vertex! g n))
  (for* ([a (in-list nodes)] [b (in-list nodes)]
         #:unless (equal? (node-var a) (node-var b)))
    (when (node-overlap? a b)
      (add-interference-edge! g a b)))
  g)

;; 一条指令处的事件：该点定义的节点 + 该点之后仍活着的节点。
;; 语义上等价于“区间重叠就连边”，但只要求 def 与 live 连边（见下）：
;;   - 同一点定义的节点互相干涉；
;;   - 定义的节点不得与该点之后还活着的节点同色。
;; 故意不连 live-before：目标寄存器可以复用本条指令最后一次读的源寄存器
;; （RISC-V 与 emit 都允许 rd == rs），否则 `mov d,s` / `add d,a,b` 永远
;; 不能同色，会白产生 copy。
(struct live-event (defs lives) #:transparent)

;; events : (listof live-event)，节点必须都在 nodes 里。
;; 复杂度 O(Σ |defs| × (|lives| + |defs|))，即 O(P × 同时活跃数)，
;; 不再是 O(N²)；调用方负责把 nodes 按确定性顺序传入。
(define (node-interference-live nodes events)
  (define g (make-graph))
  (for ([n (in-list nodes)]) (graph-add-vertex! g n))
  (for ([e (in-list events)])
    (define defs (live-event-defs e))
    (define lives (live-event-lives e))
    (for* ([d (in-list defs)] [w (in-list lives)]) (add-interference-edge! g d w))
    (for* ([d (in-list defs)] [d* (in-list defs)]) (add-interference-edge! g d d*)))
  g)
