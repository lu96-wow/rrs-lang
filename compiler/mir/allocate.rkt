#lang racket/base

;; MIR 寄存器分配：vreg -> preg，一次图、一次分配。
;;
;; 设计见 design/notes/regalloc-redesign.md。要点：
;;
;;   MIR0 ─liveness─> 活跃集 + 逐块区间 + 循环深度
;;        ─explain/select─> {vreg -> preg} + spilled
;;        ─materialize─> final MIR（spilled 变成 load/store，scratch 现挑）
;;
;; 与旧实现的区别：spill 不再是“改写代码后重算图”的循环，而是
;; explain/select 里“节点离图”的一次决策；load/store 在分配之后才物化。
;;
;; 不变量（RA1–RA7）：
;;   - 只读分析结果，不为了 spill 重跑 liveness；
;;   - 每个 vreg 要么有颜色，要么进了 spilled 集合；
;;   - scratch / fixed 永不 spill；
;;   - value vreg 的 backup 就是 BIR 帧槽 ⇒ spill 不新增帧槽。

(provide allocate-mir-module
         allocate-mir-code
         allocate-mir-code/stats
         mir-allocatable-registers)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../regalloc/api.rkt"
         "mir.rkt"
         "liveness.rkt"
         "materialize.rkt")

(define (errorf fmt . args) (apply error 'mir-allocate fmt args))

;; value 区未初始化标记（03 §1.4 M5）。
(define UNDEFINED 35)

;; 自动分配使用的物理寄存器 = allocation-registers（machine − spill scratch）。
;; x29/x30/x31 是 emitter 的 scratch，x5/x6/x7 是 spill 物化的 scratch，
;; 都不交给分配器（common/registers.rkt 的可检查关系）。
(define mir-allocatable-registers allocation-registers)

;; 循环内引用权重。对应 Chez `np-weight-references!` 的 `4^min(depth,5)`。
(define (loop-weight depth) (expt 4 (min depth 5)))

;; 跨 call 的“省一次要存一次”成本。对应 Chez `record-call-live!` 的 save-weight。
(define save-weight 2)

;; ---------------------------------------------------------------------------
;; 1. 代价

;; vreg -> 引用权重 − 跨 call 成本。
;;
;; 引用按所在块的循环深度加权；barrier 的 `save v` 每条给 v 减 save-weight，
;; 因为“跨 call 活着的值”被 spill 掉反而更省（它本来就要在调用前落内存）。
(define (vreg-costs c lv)
  (define depths (mir-block-depths c))
  (define cost (make-hasheq))
  (for ([p (in-vector (mir-liveness-info-positions lv))])
    (define i (mir-position-instr p))
    (define w (loop-weight (hash-ref depths (mir-position-block p) 0)))
    (cond
      [(eq? (mir-instr-op i) 'save)
       (define v (m-vreg-v (car (mir-instr-args i))))
       (hash-update! cost v (lambda (n) (- n save-weight)) 0)]
      [(eq? (mir-instr-op i) 'restore) (void)]   ; 恢复不算引用
      [else
       (define-values (u d) (mir-instr-use-def i))
       (for ([x (in-list (append u d))])
         (when (mir-vreg? x) (hash-update! cost x (lambda (n) (+ n w)) 0)))]))
  cost)

;; ---------------------------------------------------------------------------
;; 2. 节点与干涉图

;; 每个 vreg 一个 alloc-node；顺序按 key 定序，保证图与着色确定（S10/E2）。
(define (make-alloc-nodes c ranges costs)
  (define vars
    (sort (dedupe-eq (append (hash-keys ranges) (collect-mir-vregs c)))
          string<? #:key mir-vreg-key))
  (define nodes
    (for/list ([v (in-list vars)])
      (define fixed (mir-vreg-fixed v))
      (define candidates
        (cond
          [(symbol? fixed) (list fixed)]              ; precolored：只有一个颜色
          [(eq? (mir-vreg-class v) 'gpr) mir-allocatable-registers]
          [else '()]))                                ; 未实现的寄存器类
      (alloc-node v v (hash-ref ranges v '()) candidates fixed (make-hash) #f
                  (hash-ref costs v 0)
                  (mir-vreg-spillable? v)
                  (mir-vreg-key v))))
  (values nodes (for/hasheq ([n (in-list nodes)]) (values (node-var n) n))))

;; 每条指令一个事件：defs × (live-after ∪ defs)。
;;
;; 不连 live-before：目标寄存器可以复用本条指令最后一次读的源寄存器
;; （RISC-V 与 emit 都允许 rd == rs），否则 `mov d,s` 永远不能同色。
;;
;; 防御：没有任何 def 的 vreg（正常 MIR 不会出现）会漏边，这里把它并入
;; 它出现的每个位置的 defs。
(define (live-events c lv nodes)
  (define positions (mir-liveness-info-positions lv))
  (define live-before (mir-liveness-info-live-before lv))
  (define live-after (mir-liveness-info-live-after lv))
  (define have (for/hasheq ([n (in-list nodes)]) (values (node-var n) n)))
  (define defs-seen (make-hasheq))
  (for ([p (in-vector positions)])
    (define-values (_u d) (mir-instr-use-def (mir-position-instr p)))
    (for ([v (in-list d)]) (when (mir-vreg? v) (hash-set! defs-seen v #t))))
  ;; 入口处已经活着、但函数内没有 def 的 vreg 就是参数：它的“定义”在 entry
  ;; 之前（prologue 的 load 是 finalize 之后才补的），不算 orphan。
  (define (orphan? v) (and (not (hash-has-key? defs-seen v)) (not (memq v entry-live))))
  ;; 只做去重：边的集合与插入顺序无关，图的确定性由 `nodes` 的顺序保证，
  ;; 不必为每个位置排序（大函数上那是 5M 次字符串比较）。
  (define (nodes-of vs)
    (dedupe-eq
     (for/list ([v (in-list vs)] #:when (and (mir-vreg? v) (hash-has-key? have v)))
       (hash-ref have v))))
  ;; 参数（= 入口处活着、函数内没有 def 的 vreg）必须互相干涉：它们同时活着。
  ;; 只看“def × live”的话它们永远不产生边，会被涂成同一个寄存器。
  (define entry-live
    (for/list ([v (in-hash-keys (hash-ref (mir-liveness-info-live-in lv) (mir-code-entry c)
                                          (make-hasheq)))]
               #:when (mir-vreg? v))
      v))
  (define entry-event
    (if (null? entry-live) '()
        (list (live-event (nodes-of entry-live) (nodes-of entry-live)))))
  (append
   entry-event
   (for/list ([p (in-vector positions)])
    (define idx (mir-position-idx p))
    (define-values (_u d) (mir-instr-use-def (mir-position-instr p)))
    (define defs
      (append (filter mir-vreg? d)
              (for/list ([v (in-hash-keys (vector-ref live-before idx))]
                         #:when (and (mir-vreg? v) (orphan? v)))
                v)))
    (live-event (nodes-of defs) (nodes-of (hash-keys (vector-ref live-after idx)))))))

;; ---------------------------------------------------------------------------
;; 3. 分配

(define (color-nodes g nodes costs)
  (explain-color g mir-allocatable-registers
                 #:available-for node-candidates
                 #:fixed (for/hasheq ([n (in-list nodes)] #:when (node-fixed n))
                           (values n (node-fixed n)))
                 #:forbidden (for/hasheq ([n (in-list nodes)])
                               (values n (node-forbidden n)))
                 #:weights (for/hasheq ([n (in-list nodes)])
                             (values n (hash-ref costs (node-var n) 0)))
                 #:spillable? node-spillable?
                 #:vertices nodes
                 #:vertex-key node-key))

;; ---------------------------------------------------------------------------
;; 4. prologue：value 区初始化 + 参数装回寄存器

(define (prologue-instrs c layout loc)
  (define src (synthetic-source (mir-code-src c)))
  (define value-slots
    (sort (filter (lambda (s) (eq? (slot-region s) 'value))
                  (frame-layout-slots layout))
          < #:key slot-off))
  (define value-init
    (append
     (if (null? value-slots)
         '()
         (list (mir-instr 'li (list (m-preg 'x31) (m-imm UNDEFINED)) src #f)))
     (append*
      (for/list ([s (in-list value-slots)])
        (list (mir-instr 'store
                         (list (m-type (slot-type s)) (m-frame s) (m-imm 0) (m-preg 'x31))
                         src #f))))))
  ;; 参数 vreg 在 MIR 里有显式入口 def（select 生成）；若它拿到寄存器，这里
  ;; 补一条从参数槽装回的 load。被 spill 的参数不需要：materialize 已经把
  ;; 入口 def 变成了 store。
  (define param-slot->vreg
    (for/hash ([v (in-list (collect-mir-vregs c))]
               #:when (and (eq? (mir-vreg-kind v) 'value)
                           (m-frame? (mir-vreg-backup v))))
      (values (m-frame-slot (mir-vreg-backup v)) v)))
  (define param-loads
    (append*
     (for/list ([p (in-list (mir-code-params c))])
       (define v (hash-ref param-slot->vreg (mir-param-slot p) #f))
       (define preg* (and v (hash-ref loc v #f)))
       (if preg*
           (list (mir-instr 'load
                            (list (m-type (mir-param-type p))
                                  (m-preg preg*) (m-frame (mir-param-slot p)) (m-imm 0))
                            src #f))
           '()))))
  (append value-init param-loads))

;; 帧压缩：只留下 final MIR 真正引用的槽 + 参数槽，其余槽从 layout 删除。
;; 实测（runtime-base main）：51 个槽里只有 3 个还被引用。
;; 参数槽必须在 keep 里且保持偏移（caller 用立即数偏移写它们）。
(define (referenced-slots c)
  (define h (make-hasheq))
  (define (walk x)
    (cond
      [(m-frame? x) (hash-set! h (m-frame-slot x) #t)]
      [(pair? x) (for-each walk x)]
      [(vector? x) (for-each walk (vector->list x))]
      [(hash? x) (for-each walk (hash-values x))]
      [(m-code-size? x) (void)]
      [else (void)]))
  (for ([i (in-list (mir-code-instrs c))]) (walk (mir-instr-args i)))
  (hash-keys h))

(define (compact-frame c)
  (define params (for/list ([p (in-list (mir-code-params c))]) (mir-param-slot p)))
  (define keep (referenced-slots c))
  (struct-copy mir-code c
               [layout (frame-layout-repack (mir-code-layout c) keep params)]))

(define (add-prologue c prologue)
  (cond
    [(null? prologue) c]
    [(null? (mir-code-blocks c)) c]
    [else
     (define entry (mir-code-entry c))
     (struct-copy mir-code c
                  [blocks
                   (for/list ([b (in-list (mir-code-blocks c))])
                     (if (eq? (mir-block-label b) entry)
                         (struct-copy mir-block b
                                      [instrs (append prologue (mir-block-instrs b))])
                         b))])]))

;; ---------------------------------------------------------------------------
;; 5. 入口

;; 返回 (values final-MIR 位置表 统计)。
(define (allocate-mir-code/stats c)
  (define lv (mir-liveness c))
  (define ranges (mir-live-ranges c lv))
  (define costs (vreg-costs c lv))
  (define-values (nodes _node-of) (make-alloc-nodes c ranges costs))
  (define g (node-interference-live nodes (live-events c lv nodes)))
  (define-values (colors spilled-nodes) (color-nodes g nodes costs))
  (define spilled (for/hasheq ([n (in-list spilled-nodes)]) (values (node-var n) #t)))
  ;; 既没颜色也没被 spill 的节点只能是 unspillable（scratch/fixed）：
  ;; 说明约束本身不可满足，直接报错而不是产出错误代码。
  (define uncolorable
    (for/list ([n (in-list nodes)]
               #:unless (or (hash-has-key? colors n) (hash-has-key? spilled (node-var n))))
      n))
  (unless (null? uncolorable)
    (errorf "unspillable vreg cannot be coloured in ~a: ~a"
            (mir-code-label c) (map node-key uncolorable)))
  ;; colors 以 alloc-node 为键；materialize 需要 vreg -> preg。
  (define assignment
    (for/hasheq ([(n p) (in-hash colors)]) (values (node-var n) p)))
  (define-values (c1 loc) (materialize-mir c lv assignment spilled #:ranges ranges))
  (define prologue (prologue-instrs c (mir-code-layout c1) loc))
  (define final (compact-frame (add-prologue c1 prologue)))
  (values final loc
          (hash 'nodes (length nodes)
                'coloured (hash-count colors)
                'spilled (hash-count spilled)
                'spill-keys (sort (for/list ([v (in-hash-keys spilled)]) (mir-vreg-key v)) string<?))))

(define (allocate-mir-code c0)
  (define-values (code loc _stats) (allocate-mir-code/stats c0))
  (values code loc))

(define (allocate-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))])
                (define-values (c* _loc) (allocate-mir-code c))
                c*)))
