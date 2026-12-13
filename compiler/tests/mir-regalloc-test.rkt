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

(require rackunit racket/list racket/port racket/string racket/match
         "../frontend/api.rkt"
         "../lang/rt/api.rkt"
         "../driver/analyze-program.rkt"
         "../asm-region/api.rkt"
         "../backend/effects.rkt"
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../mir/api.rkt"
         "../regalloc/api.rkt")

(define s64 (int-type-by-name 's64))

(define (ops c) (map mir-instr-op (mir-code-instrs c)))

(define (referenced-slots-of c)
  (define h (make-hasheq))
  (define (walk x)
    (cond [(m-frame? x) (hash-set! h (m-frame-slot x) #t)]
          [(pair? x) (for-each walk x)]
          [(vector? x) (for-each walk (vector->list x))]
          [(hash? x) (for-each walk (hash-values x))]
          [else (void)]))
  (for ([i (in-list (mir-code-instrs c))]) (walk (mir-instr-args i)))
  (hash-keys h))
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
;; spill 不新增帧槽（RA6）：final MIR 用到的槽都在分配前的 layout 里，
;; 而且帧压缩之后只会更小（RA8）。
(define pre-slots (frame-layout-slots (mir-code-layout clique-mir)))
(check-true
 (for/and ([s (in-list (referenced-slots-of clique-alloc))])
   (and (memq s pre-slots) #t)))
(check-true (<= (frame-layout-size (mir-code-layout clique-alloc))
                (frame-layout-size (mir-code-layout clique-mir))))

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
;; 6. 帧压缩（S5b）：RA 之后没人引用的槽从 layout 里删除

(define b6 (make-builder))
(define p6 (layout-add-param! b6 (make-key 'p) s64 "p"))
(define dead (for/list ([i (in-range 20)])
               (layout-add-temp! b6 s64 (string->symbol (format "d~a" i)))))
(define layout6 (layout-finish! b6))
;; 20 个临时值算完就丢：它们的槽不该留在最终帧里。
(define body6 (append (for/list ([v (in-list dead)] [i (in-naturals)])
                        (i-binop 'add v p6 i #f))
                      (list (i-binop 'add p6 p6 (car dead) #f))))
(define code6 (bir-code '(t dead) 'dead (list p6) s64 layout6 0
                        (list (bir-block 0 body6 (i-ret p6 #f) #f)) #f))
(define pre6 (car (mir-module-codes (select-module (bir-module '(t) '() (list code6))))))
(define-values (alloc6 _loc6) (allocate-mir-code pre6))
(verify-mir-code alloc6 #:final? #t)
;; 只可能剩下参数槽（caller 写参数用）+ 真正被引用的槽。
(check-true (< (length (frame-layout-slots (mir-code-layout alloc6)))
               (length (frame-layout-slots (mir-code-layout pre6)))))
;; 参数槽偏移不变（caller 用立即数偏移写参）。
(check-equal? (frame-layout-param-slots (mir-code-layout alloc6))
              (frame-layout-param-slots (mir-code-layout pre6)))
;; 所有被引用的槽都落在帧内。
(check-true
 (for/and ([s (in-list (referenced-slots-of alloc6))])
   (<= (+ (slot-off s) (slot-size s))
       (frame-layout-size (mir-code-layout alloc6)))))

;; ---------------------------------------------------------------------------
;; 7. fresh 槽复用（S5a）：不同 region 的 asm temp 区间不重叠，应共用槽

(define (asm-region-src n prefix)
  (define names (for/list ([i (in-range n)]) (string->symbol (format "~a~a" prefix i))))
  (define binds (string-join (map (lambda (v) (format "(temp ~a (s64))" v)) names) " "))
  (define instrs (string-join (append (map (lambda (v) (format "(li ~a 0)" v)) names)
                                      (map (lambda (v) (format "(add ~a ~a ~a)" v v v)) names))
                              " "))
  (format "(asm (bind (~a)) (effects) ~a)" binds instrs))

(define two-region-src
  (string-append
   "(module rt rt (provide underflow) (define-fun underflow () void (return)))"
   "(module m rt (require rt) (bind-rt-entry main)"
   " (define-fun main () void "
   (asm-region-src 20 "a") " " (asm-region-src 20 "b") " (return))"
   " (provide main))"
   "(module l layout"
   " (region text (base #x80000000) (size #x4000) (align 4096) (flags r x))"
   " (region rodata (base #x80004000) (size #x1000) (align 4096) (flags r))"
   " (region data (base #x80005000) (size #x10000) (align 4096) (flags r w))"
   " (region bss (base #x80015000) (size #x1000) (align 4096) (flags r w))"
   " (entry (m main)))"))

(define tr-pa (analyze-program (expand-rt-program (read-syntax-string two-region-src))))
(define tr-bir (verify-module (lower-module (hash-ref (program-analysis-checked tr-pa) 'm))))
(define tr-prep (prepare-asm-regions tr-bir
                                     #:effects vasm-instr-effects
                                     #:physical-register? vasm-physical-register?
                                     #:normalize-preg normalize-physical-register))
(define tr-mir (car (mir-module-codes (select-module tr-bir #:asm-prep tr-prep))))
(define-values (tr-alloc _tr-loc tr-stats) (allocate-mir-code/stats tr-mir))
(verify-mir-code tr-alloc #:final? #t)
(define tr-spill-slots
  (count (lambda (s) (eq? (slot-name s) 'asm-spill))
         (frame-layout-slots (mir-code-layout tr-alloc))))
;; 两个 region 各有一批被 spill 的 temp，但它们的区间互不重叠 ⇒ 共用槽，
;; 所以槽数严格小于被 spill 的 vreg 数。
(check-true (> (hash-ref tr-stats 'spilled) 0))
(check-true (> tr-spill-slots 0))
(check-true (< tr-spill-slots (hash-ref tr-stats 'spilled)))

;; ---------------------------------------------------------------------------
;; 8. 逐段常驻（S5c）：被 spill 的 vreg 在一段低压力区间里只 load 一次

;; p 在同一块里被用 5 次。把 p 强制设为 spilled，验证 materialize 给它开一个
;; 段：一次 load、5 次都用同一个寄存器（而不是 5 次 load）。
(define b8 (make-builder))
(define pkey (make-key 'p8))
(define p8 (layout-add-param! b8 pkey s64 "p8"))
(define acc8 (layout-add-temp! b8 s64 'acc8))
(define layout8 (layout-finish! b8))
(define-values (uses8 _prev8)
  (for/fold ([out '()] [prev #f]) ([i (in-range 5)])
    (define lhs (or prev p8))
    (values (append out (list (i-binop 'add acc8 lhs p8 #f))) acc8)))
(define code8 (bir-code '(t seg) 'seg (list p8) s64 layout8 0
                        (list (bir-block 0 uses8 (i-ret acc8 #f) #f)) #f))
(define mir8 (car (mir-module-codes (select-module (bir-module '(t) '() (list code8))))))
(define lv8 (mir-liveness mir8))
(define ranges8 (mir-live-ranges mir8 lv8))
(define-values (_auto8 loc8 _st8) (allocate-mir-code/stats mir8))
(define pv8 (for/first ([v (in-hash-keys loc8)]
                        #:when (equal? (mir-vreg-bind-key v) pkey))
             v))
(check-not-false pv8)
;; 手动把 p 设为 spilled：其余 vreg 保留自动分配的颜色。
(define colors8 (for/hasheq ([(v q) (in-hash loc8)] #:unless (eq? v pv8)) (values v q)))
(define-values (seg8 _seg-loc) (materialize-mir mir8 lv8 colors8 (hasheq pv8 #t) #:ranges ranges8))
(verify-mir-code seg8 #:final? #t)
(define loads8
  (for/sum ([i (in-list (mir-code-instrs seg8))])
    (if (and (eq? (mir-instr-op i) 'load)
             (match (mir-instr-args i) [(list _ _ (m-frame s) _) (eq? s p8)] [_ #f]))
        1 0)))
(check-eq? loads8 1)
;; 5 次用 p 都落在同一个寄存器上。
(define p-regs
  (for/list ([i (in-list (mir-code-instrs seg8))] #:when (eq? (mir-instr-op i) 'binop))
    (m-preg-p (list-ref (mir-instr-args i) 3))))
(check-eq? (length p-regs) 5)
(check-true (andmap (lambda (q) (eq? q (car p-regs))) p-regs))
;; 没有 store（p 在段内没有被写）。
(check-eq? (count (lambda (o) (eq? o 'store)) (ops seg8)) 0)

;; 段不跨 call：同一条 BIR 里给 p 一次调用，段应在调用处断开。
(define b9 (make-builder))
(define p9key (make-key 'p9))
(define p9 (layout-add-param! b9 p9key s64 "p9"))
(define acc9 (layout-add-temp! b9 s64 'acc9))
(define layout9 (layout-finish! b9))
(define callee9 (bir-code '(t callee9) 'callee9 '() s64 layout9 0
                          (list (bir-block 0 '() (i-ret #f #f) #f)) #f))
(define code9 (bir-code '(t seg2) 'seg2 (list p9) s64 layout9 0
                        (list (bir-block 0
                                         (list (i-binop 'add acc9 p9 p9 #f)
                                               (i-call #f 'callee9 '() 9 #f)
                                               (i-binop 'add acc9 acc9 p9 #f)
                                               (i-binop 'add acc9 acc9 p9 #f))
                                         (i-ret acc9 #f) #f))
                        #f))
(define mir9 (expand-mir-abi
              (insert-barrier-saves-module
               (select-module (bir-module '(t) '() (list callee9 code9))))))
(define c9 (for/first ([c (in-list (mir-module-codes mir9))] #:when (eq? (mir-code-sym c) 'seg2)) c))
(define lv9 (mir-liveness c9))
(define ranges9 (mir-live-ranges c9 lv9))
(define-values (_auto9 loc9 _st9) (allocate-mir-code/stats c9))
(define pv9 (for/first ([v (in-hash-keys loc9)]
                        #:when (equal? (mir-vreg-bind-key v) p9key))
             v))
(check-not-false pv9)
(define colors9 (for/hasheq ([(v q) (in-hash loc9)] #:unless (eq? v pv9)) (values v q)))
(define-values (seg9 _loc9) (materialize-mir c9 lv9 colors9 (hasheq pv9 #t) #:ranges ranges9))
(verify-mir-code seg9 #:final? #t)
;; call 之后必须重新 load（寄存器被调用破坏），所以至少 2 次。
(check-true (>= (for/sum ([i (in-list (mir-code-instrs seg9))])
                  (if (and (eq? (mir-instr-op i) 'load)
                           (match (mir-instr-args i) [(list _ _ (m-frame s) _) (eq? s p9)] [_ #f]))
                      1 0))
                2))

;; ---------------------------------------------------------------------------
;; 8. 确定性：同样的输入两次分配结果完全相同

(define-values (alloc-a _loc-a) (allocate-mir-code clique-mir))
(define-values (alloc-b _loc-b) (allocate-mir-code clique-mir))
(check-equal? alloc-a alloc-b)

(printf "mir-regalloc-test: ok\n")
