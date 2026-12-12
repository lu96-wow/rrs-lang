#lang racket/base

;; 分配图节点：BIR 槽 range + asm vreg node。
;;
;; 这里只放跨 slot/asm 共用的节点与寄存器集合，不含任何着色策略。

(provide (struct-out reg-range)
         (struct-out asm-node)
         node-var
         node-ranges
         ranges-overlap?
         node-overlap?
         node-key
         node-interference
         slot-order-key
         slot-registers
         allocatable-registers
         slot-only-forbidden)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../asm-region/region-model.rkt")

(define slot-registers slot-home-registers)
(define allocatable-registers
  (remove-duplicates (append asm-region-registers slot-registers)))
(define slot-only-forbidden
  (for/hash ([c (in-list allocatable-registers)]
             #:unless (memq c slot-registers))
    (values c #t)))

;; 一个槽的 live interval 段。
(struct reg-range (slot start end) #:transparent)
;; 一个 asm vreg；ranges 是该 vreg 在 region 内的 live 段。
(struct asm-node (vreg ranges) #:transparent)

(define (node-var n)
  (if (reg-range? n) (reg-range-slot n) (asm-node-vreg n)))

(define (node-ranges n)
  (if (reg-range? n)
      (list (cons (reg-range-start n) (reg-range-end n)))
      (asm-node-ranges n)))

(define (ranges-overlap? a b)
  (for*/or ([ra (in-list a)] [rb (in-list b)])
    (and (<= (car ra) (cdr rb))
         (<= (car rb) (cdr ra)))))

(define (node-overlap? a b)
  (ranges-overlap? (node-ranges a) (node-ranges b)))

(define (slot-order-key s)
  (format "~a:~a" (slot-off s) (or (slot-name s) "")))

(define (range-key r)
  (format "~a:~a:~a:~a"
          (slot-off (reg-range-slot r))
          (or (slot-name (reg-range-slot r)) "")
          (reg-range-start r)
          (reg-range-end r)))

(define (node-key n)
  (if (reg-range? n)
      (format "s:~a" (range-key n))
      (format "a:~a:~a"
              (asm-vreg-asm-id (asm-node-vreg n))
              (asm-vreg-name (asm-node-vreg n)))))

;; coalesced out/inout 与其源槽不互相干涉；其它 overlap 才加边。
(define (coalesced-pair? a b coalesce)
  (define sa (and (asm-node? a) (hash-ref coalesce a #f)))
  (define sb (and (asm-node? b) (hash-ref coalesce b #f)))
  (or (and sa (reg-range? b) (eq? sa (reg-range-slot b)))
      (and sb (reg-range? a) (eq? sb (reg-range-slot a)))))

(define (node-interference nodes coalesce)
  (define g (make-graph))
  (for ([n (in-list nodes)]) (graph-add-vertex! g n))
  (for* ([a (in-list nodes)] [b (in-list nodes)]
         #:unless (equal? (node-var a) (node-var b)))
    (unless (coalesced-pair? a b coalesce)
      (when (node-overlap? a b)
        (graph-add-edge! g a b))))
  g)
