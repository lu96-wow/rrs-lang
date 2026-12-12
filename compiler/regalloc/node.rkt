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

(define (node-interference nodes)
  (define g (make-graph))
  (for ([n (in-list nodes)]) (graph-add-vertex! g n))
  (for* ([a (in-list nodes)] [b (in-list nodes)]
         #:unless (equal? (node-var a) (node-var b)))
    (unless (coalesced-pair? a b)
      (when (node-overlap? a b)
        (graph-add-edge! g a b))))
  g)
