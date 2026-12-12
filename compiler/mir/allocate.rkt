#lang racket/base

;; MIR 寄存器分配：barrier save/restore -> spill 循环 -> finalize。
;;
;; 复用 regalloc 的通用 alloc-node / 干涉图 / greedy-color；
;; 节点身份是 mir-vreg，位置最终直接写回 MIR 操作数。

(provide allocate-mir-module
         allocate-mir-code
         mir-allocatable-registers)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "../regalloc/api.rkt"
         "mir.rkt"
         "liveness.rkt"
         "barrier.rkt"
         "spill.rkt")

(define (errorf fmt . args) (apply error 'mir-allocate fmt args))

(define UNDEFINED 35)

;; 第一版沿用现有分区并加入 x29；x30/x31 留给 emitter 的短序列 scratch
;; （返回、copy-bytes、调用跳转）。MIR 稳定后再评估统一使用全部非固定 GPR。
(define mir-allocatable-registers
  (append machine-registers '(x29)))

(define (all-instrs c)
  (append*
   (for/list ([b (in-list (mir-code-blocks c))])
     (append (mir-block-instrs b)
             (if (mir-block-term b) (list (mir-block-term b)) '())))))

(define (use-def-counts c)
  (define h (make-hash))
  (for ([i (in-list (all-instrs c))])
    (define-values (u d) (mir-instr-use-def i))
    (for ([x (in-list u)]) (when (mir-vreg? x) (hash-update! h x add1 0)))
    (for ([x (in-list d)]) (when (mir-vreg? x) (hash-update! h x add1 0))))
  h)

(define (build-nodes c ranges costs)
  (define vs (remove-duplicates (append (hash-keys ranges) (collect-mir-vregs c))))
  (for/list ([v (in-list (sort vs string<? #:key mir-vreg-key))])
    (define rs (hash-ref ranges v '()))
    (define fixed (mir-vreg-fixed v))
    (define cand
      (cond
        [(symbol? fixed) (list fixed)]
        [(eq? (mir-vreg-class v) 'gpr) mir-allocatable-registers]
        [else '()]))
    (alloc-node v v rs cand fixed (make-hash) #f
                (hash-ref costs v 0)
                (mir-vreg-spillable? v)
                (mir-vreg-key v))))

(define (choose-victim! nodes colors g spilled)
  (define uncolored
    (for/list ([n (in-list nodes)] #:unless (hash-has-key? colors n)) n))
  (define uncolored-spillable
    (for/list ([n (in-list uncolored)] #:when (node-spillable? n)) n))
  (define uncolored-unspillable
    (for/list ([n (in-list uncolored)] #:unless (node-spillable? n)) n))
  (define (pick nodes*)
    (car (sort nodes*
               (lambda (a b)
                 (define ca (node-spill-cost a))
                 (define cb (node-spill-cost b))
                 (if (= ca cb)
                     (string<? (node-key a) (node-key b))
                     (< ca cb))))))
  (cond
    [(pair? uncolored-spillable)
     (values (node-var (pick uncolored-spillable)) 'uncolored)]
    [(pair? uncolored-unspillable)
     ;; 选一个与 unspillable 相邻的已着色 spillable。
     (define cands (make-hash))
     (for ([u (in-list uncolored-unspillable)])
       (for ([n (in-hash-keys (graph-neighbors g u))])
         (when (and (node-spillable? n) (hash-has-key? colors n))
           (hash-set! cands n #t))))
     (cond
       [(zero? (hash-count cands))
        (errorf "unspillable vreg cannot be colored and has no spillable neighbor: ~a"
                (map node-key uncolored-unspillable))]
       [else
        (values (node-var (pick (hash-keys cands))) 'unspillable-neighbor)])]
    [else (values #f 'none)]))

(define (fresh-ids c)
  (define h (make-hash))
  (for ([v (in-list (collect-mir-vregs c))])
    (define b (mir-vreg-backup v))
    (when (m-fresh? b) (hash-set! h (m-fresh-id b) #t)))
  (for ([i (in-list (all-instrs c))])
    (for ([id (in-list (collect-fresh (mir-instr-args i)))])
      (hash-set! h id #t)))
  (sort (hash-keys h) <))

(define (collect-fresh x)
  (cond
    [(m-fresh? x) (list (m-fresh-id x))]
    [(pair? x) (append* (map collect-fresh x))]
    [(vector? x) (append* (for/list ([y (in-vector x)]) (collect-fresh y)))]
    [(hash? x) (append* (for/list ([y (in-hash-values x)]) (collect-fresh y)))]
    [else '()]))

(define (rewrite-final-value x loc fresh-map)
  (cond
    [(m-vreg? x)
     (define v (m-vreg-v x))
     (define p (hash-ref loc v #f))
     (unless p (errorf "finalize: vreg ~a has no location" (mir-vreg-id v)))
     (m-preg p)]
    [(m-fresh? x)
     (or (hash-ref fresh-map (m-fresh-id x) #f)
         (errorf "finalize: fresh slot ~a was not assigned" (m-fresh-id x)))]
    [(pair? x) (cons (rewrite-final-value (car x) loc fresh-map)
                     (rewrite-final-value (cdr x) loc fresh-map))]
    [(vector? x) (for/vector ([y (in-vector x)]) (rewrite-final-value y loc fresh-map))]
    [(hash? x) (for/hash ([(k v) (in-hash x)])
                 (values k (rewrite-final-value v loc fresh-map)))]
    [else x]))

(define (finalize c colors)
  (define loc
    (for/hash ([(n p) (in-hash colors)])
      (values (node-var n) p)))
  (define fids (fresh-ids c))
  (define-values (layout* fresh-slots)
    (frame-layout-add-raw-slots (mir-code-layout c) (length fids)))
  (define fresh-map
    (for/hash ([id (in-list fids)] [s (in-list fresh-slots)])
      (values id (m-frame s))))

  (define (finalize-instr i)
    (case (mir-instr-op i)
      [(save)
       (define v (m-vreg-v (car (mir-instr-args i))))
       (define p (hash-ref loc v #f))
       (unless p (errorf "save for vreg without location: ~a" (mir-vreg-id v)))
       (define backup (rewrite-final-value (cadr (mir-instr-args i)) loc fresh-map))
       (mir-instr 'store
                  (list (m-type (or (mir-vreg-type v) (errorf "save vreg has no type")))
                        backup (m-imm 0) (m-preg p))
                  (mir-instr-src i) (mir-instr-origin i))]
      [(restore)
       (define v (m-vreg-v (car (mir-instr-args i))))
       (define p (hash-ref loc v #f))
       (unless p (errorf "restore for vreg without location: ~a" (mir-vreg-id v)))
       (define backup (rewrite-final-value (cadr (mir-instr-args i)) loc fresh-map))
       (mir-instr 'load
                  (list (m-type (or (mir-vreg-type v) (errorf "restore vreg has no type")))
                        (m-preg p) backup (m-imm 0))
                  (mir-instr-src i) (mir-instr-origin i))]
      [else
       (struct-copy mir-instr i
                    [args (rewrite-final-value (mir-instr-args i) loc fresh-map)])]))

  (define blocks
    (for/list ([b (in-list (mir-code-blocks c))])
      (mir-block (mir-block-label b)
                 (for/list ([i (in-list (mir-block-instrs b))]) (finalize-instr i))
                 (and (mir-block-term b) (finalize-instr (mir-block-term b)))
                 (mir-block-src b))))

  ;; prologue：value 区初始化 + 参数 load（参数 vreg 若最终在寄存器）。
  (define prologue-src (synthetic-source (mir-code-src c)))
  (define value-slots
    (sort (filter (lambda (s) (eq? (slot-region s) 'value))
                  (frame-layout-slots layout*))
          < #:key slot-off))
  (define val-init
    (append
     (if (null? value-slots)
         '()
         (list (mir-instr 'li (list (m-preg 'x31) (m-imm UNDEFINED))
                          prologue-src #f)))
     (append*
      (for/list ([s (in-list value-slots)])
        (list (mir-instr 'store
                         (list (m-type (slot-type s)) (m-frame s) (m-imm 0) (m-preg 'x31))
                         prologue-src #f))))))
  ;; 找到每个 param slot 对应的 value vreg；若它在 loc 中，则入口 load。
  (define param-slot->vreg (make-hash))
  (for ([v (in-list (collect-mir-vregs c))])
    (define b (mir-vreg-backup v))
    (when (and (eq? (mir-vreg-kind v) 'value) (m-frame? b))
      (hash-set! param-slot->vreg (m-frame-slot b) v)))
  (define param-loads
    (append*
     (for/list ([p (in-list (mir-code-params c))])
       (define slot (mir-param-slot p))
       (define v (hash-ref param-slot->vreg slot #f))
       (define preg* (and v (hash-ref loc v #f)))
       (if preg*
           (list (mir-instr 'load
                            (list (m-type (mir-param-type p))
                                  (m-preg preg*) (m-frame slot) (m-imm 0))
                            prologue-src #f))
           '()))))
  (define prologue (append val-init param-loads))
  (define blocks*
    (cond
      [(null? prologue) blocks]
      [(null? blocks) blocks]
      [else
       (define entry (mir-code-entry c))
       (for/list ([b (in-list blocks)])
         (if (eq? (mir-block-label b) entry)
             (struct-copy mir-block b
                          [instrs (append prologue (mir-block-instrs b))])
             b))]))

  (values (struct-copy mir-code c [layout layout*] [blocks blocks*]) loc))

(define (allocate-mir-code c0)
  (define base c0)
  (let loop ([spilled (make-hash)] [iteration 0])
    (when (> iteration 1000)
      (errorf "spill iteration did not converge in ~a" (mir-code-label c0)))
    (define c1 (rewrite-spills base spilled))
    (define lv (mir-liveness c1))
    (define ranges (mir-live-ranges c1 lv))
    (define costs (use-def-counts c1))
    (define nodes (build-nodes c1 ranges costs))
    (define fixed
      (for/hash ([n (in-list nodes)] #:when (node-fixed n))
        (values n (node-fixed n))))
    (define forbidden
      (for/hash ([n (in-list nodes)]) (values n (node-forbidden n))))
    (define g (node-interference nodes))
    (define colors
      (greedy-color g mir-allocatable-registers
                    #:available-for node-candidates
                    #:fixed fixed
                    #:forbidden forbidden
                    #:vertices nodes
                    #:vertex-key node-key))
    (define uncolored
      (for/list ([n (in-list nodes)] #:unless (hash-has-key? colors n)) n))
    (cond
      [(null? uncolored)
       (define-values (final loc) (finalize c1 colors))
       (values final loc)]
      [else
       (define-values (victim why) (choose-victim! nodes colors g spilled))
       (unless victim
         (errorf "cannot choose spill victim: ~a" (map node-key uncolored)))
       (hash-set! spilled victim #t)
       (loop spilled (add1 iteration))])))

(define (allocate-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))])
                (define-values (c* _loc) (allocate-mir-code c))
                c*)))
