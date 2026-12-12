#lang racket/base

;; MIR 寄存器分配（explain/select + spill 物化）的行为测试。
;;
;; 设计：design/notes/regalloc-redesign.md
;;   RA1 分配只读分析结果，不重跑 liveness（无 spill 循环）
;;   RA2 每个 vreg 要么有 preg，要么进 spilled 集合
;;   RA3 scratch/fixed 永不 spill
;;   RA4 materialize 不产生新 vreg
;;   RA5 插入的 scratch 在该指令处不活跃
;;   RA6 value vreg 的 backup 是 BIR 帧槽，spill 不新增帧槽
;;   RA7 确定性

(require rackunit racket/list
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../mir/api.rkt"
         "../regalloc/api.rkt")

(define s64 (int-type-by-name 's64))

(define (ops c) (map mir-instr-op (mir-code-instrs c)))
(define (count-op c op) (count (lambda (o) (eq? o op)) (ops c)))

;; ---------------------------------------------------------------------------
;; 1. 寄存器分区：分配器不能碰 spill scratch 与 emitter scratch

(check-true (register-sets-disjoint? allocation-registers spill-scratch-registers))
(check-true (register-sets-disjoint? allocation-registers emitter-scratch-registers))
(check-true (register-sets-disjoint? slot-home-registers emitter-scratch-registers))

;; ---------------------------------------------------------------------------
;; 2. explain/select：N 个同时活跃的值，spill 恰好 N - k（不做批量多挖）

(define k (length allocation-registers))

(define (live-clique n #:const? [const? #f])
  ;; n 个 value vreg 同时活跃：先全部定义，最后一次用掉。
  (define b (make-builder))
  (define p (layout-add-param! b (make-key 'p) s64 "p"))
  (define vs (for/list ([i (in-range n)])
               (layout-add-slot! b (make-key (string->symbol (format "v~a" i)))
                                 s64 (format "v~a" i) #f)))
  (define layout (layout-finish! b))
  (define defs
    (if const?
        (for/list ([v (in-list vs)] [i (in-naturals)]) (i-const v i #f))
        (for/list ([v (in-list vs)] [i (in-naturals)]) (i-binop 'add v p i #f))))
  (define uses (for/list ([v (in-list vs)]) (i-binop 'add p p v #f)))
  (define code (bir-code '(t clique) 'clique (list p) s64 layout 0
                         (list (bir-block 0 (append defs uses) (i-ret p #f) #f))
                         #f))
  (car (mir-module-codes (select-module (bir-module '(t) '() (list code))))))

(define extra 4)
(define clique-n (+ k extra))
(define clique-mir (live-clique clique-n))
(define-values (clique-alloc _loc stats) (allocate-mir-code/stats clique-mir))
(verify-mir-code clique-alloc #:final? #t)
;; 图里是 clique-n 个值 + 参数 p，全部互相干涉 ⇒ spill 恰好 (n+1) − k。
(check-eq? (hash-ref stats 'spilled) (add1 extra))
(check-eq? (hash-ref stats 'coloured) k)
(check-not-false (> (count-op clique-alloc 'load) 0)) ; 非常量 ⇒ 真的 load
(check-not-false (> (count-op clique-alloc 'store) 0))
;; 帧不因为 spill 变大：value vreg 的落点就是 BIR 帧槽（RA6）。
(check-eq? (frame-layout-size (mir-code-layout clique-alloc))
           (frame-layout-size (mir-code-layout clique-mir)))

;; ---------------------------------------------------------------------------
;; 3. 常量 remat：spill 的常量不 load/store，use 处重建

(define const-mir (live-clique clique-n #:const? #t))
(define-values (const-alloc _const-loc) (allocate-mir-code const-mir))
(verify-mir-code const-alloc #:final? #t)
;; 唯一的一条 load 是参数 prologue；被 spill 的常量全部 remat。
(check-eq? (count-op const-alloc 'load) 1)
(check-eq? (count-op const-alloc 'store) 0)
(check-not-false (> (count-op const-alloc 'li) 0))

;; ---------------------------------------------------------------------------
;; 4. def 可以复用本指令最后一次读的源寄存器（RA5 的另一面）

(define b4 (make-builder))
(define src4 (layout-add-param! b4 (make-key 'src) s64 "src"))
(define dst4 (layout-add-temp! b4 s64 'dst))
(define layout4 (layout-finish! b4))
(define code4
  (bir-code '(t mov) 'mov (list src4) s64 layout4 0
            (list (bir-block 0 (list (i-mov dst4 src4 #f)) (i-ret dst4 #f) #f))
            #f))
(define-values (mov-alloc _mov-loc)
  (allocate-mir-code
   (car (mir-module-codes (select-module (bir-module '(t) '() (list code4)))))))
(verify-mir-code mov-alloc #:final? #t)
(define mov-instr (for/first ([i (in-list (mir-code-instrs mov-alloc))]
                              #:when (eq? (mir-instr-op i) 'mov))
                    i))
(check-true (mir-instr? mov-instr))
(check-eq? (m-preg-p (car (mir-instr-args mov-instr)))
           (m-preg-p (cadr (mir-instr-args mov-instr))))

;; ---------------------------------------------------------------------------
;; 5. 循环深度（代价模型输入）

(define b5 (make-builder))
(define p5 (layout-add-param! b5 (make-key 'p) s64 "p"))
(define layout5 (layout-finish! b5))
;; block 0: cmp; brz -> 2 ; block 1: body; jump 0 ; block 2: ret
(define code5
  (bir-code '(t loop) 'loop (list p5) s64 layout5 0
            (list (bir-block 0 (list) (i-brz p5 2 #f) #f)
                  (bir-block 1 (list (i-binop 'add p5 p5 1 #f)) (i-jump 0 #f) #f)
                  (bir-block 2 (list) (i-ret p5 #f) #f))
            #f))
(define mir5 (car (mir-module-codes (select-module (bir-module '(t) '() (list code5))))))
(define depths (mir-block-depths mir5))
(check-eq? (hash-ref depths 0) 1)      ; header
(check-eq? (hash-ref depths 1) 1)      ; body
(check-eq? (hash-ref depths 2) 0)      ; exit

;; ---------------------------------------------------------------------------
;; 6. 确定性：同样的输入两次分配结果完全相同

(define-values (alloc-a _loc-a) (allocate-mir-code clique-mir))
(define-values (alloc-b _loc-b) (allocate-mir-code clique-mir))
(check-equal? alloc-a alloc-b)

(printf "mir-regalloc-test: ok\n")
