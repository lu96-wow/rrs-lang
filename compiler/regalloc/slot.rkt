#lang racket/base

;; BIR 全函数寄存器分配（槽 -> 物理寄存器 home）
;;
;; 分配单位是 live interval：
;;   - 每个 interval 独立参与干涉图/着色；
;;   - 同一个槽仍只选一个 home 寄存器；
;;   - 没拿到 home 的 interval 留在帧槽（局部 spill），而不是整个 live range 落回内存；
;;   - 同一槽在 home 区间和 memory 区间之间插入 i-spill / i-reload。
;;
;;   - 可分配寄存器：s0/s1/a1-a7（x8,x9,x11-x17）；t0-t6/a0 是 emitter scratch，
;;     s7-s11 是固定角色，均不进入槽 home
;;   - 跨 call / asm clobber 的 live home：在破坏点前 i-spill、后 i-reload
;;   - 参数槽：backend prologue 从帧槽装入 entry 处仍生效的 home
;;
;; 结果写入：
;;   bir-code.regs        : hash slot -> preg
;;   bir-code.instr-homes : hash (eq?) instr -> hash slot -> preg | #f
;;
;; instr-homes 里 #f 表示该指令处槽走帧槽；缺失的指令回退到 regs
;; （例如 RA 插入的 i-spill / i-reload）。

(provide assign-slot-registers)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "color.rkt"
         "../liveness/api.rkt"
         "../core/bir-cfg.rkt")

;; 寄存器分区的单一来源在 common/registers.rkt。s2-s6（x18-x22）留给
;; asm region 的 vreg 分配（asm 块之间不共享 vreg）。
(define slot-registers slot-home-registers)

(unless (and (register-sets-disjoint? slot-registers emitter-scratch-registers)
             (register-sets-disjoint? slot-registers asm-region-registers)
             (register-sets-disjoint? slot-registers fixed-role-registers))
  (error 'bir-slot-regs "slot home registers overlap emitter/asm/fixed-role registers"))

;; 一个 live interval = 一个着色单位。
(struct reg-range (slot start end) #:transparent)

(define (assign-slot-registers m)
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (assign-code c))]))

(define (assign-code c)
  (define layout (bir-code-layout c))
  (define addr-taken (address-taken-slots c))
  ;; asm 的 fixed/clobber 不再从整个函数的 home 候选里删除；
  ;; 而是在 insert-clobber-spills 里按 live range 插入 spill/reload。
  (define available slot-registers)
  (define candidates (candidate-slots c layout addr-taken))
  (cond
    [(or (zero? (hash-count candidates)) (null? available)) c]
    [else
     ;; machine 视图：确定顺序 + CFG liveness + live intervals。
     (define m (linearize-code c))
     (define lv (machine-liveness m))
     (define intervals (live-intervals m lv))
     (define live-in (mliveness-live-in lv))
     (define live-out (mliveness-live-out lv))
     (define ranges (candidate-ranges candidates intervals))
     (cond
       [(null? ranges) c]
       [else
        (define g (range-interference ranges))
        (define colors (color-ranges ranges g available))
        (define regs (choose-slot-homes ranges colors available))
        (cond
          [(zero? (hash-count regs)) c]
          [else
           (define states (range-states ranges colors regs))
           (define instr-homes (build-instr-homes m ranges states regs))
           (define c1
             (struct-copy bir-code c
                          [regs regs]
                          [instr-homes instr-homes]
                          [blocks (insert-local-spills c m regs states)]))
           (struct-copy bir-code c1
                        [blocks (insert-clobber-spills c1 live-in live-out candidates)])])])]))

;; ---------------------------------------------------------------------------
;; 候选槽

(define (address-taken-slots c)
  (define h (make-hash))
  (for* ([b (in-list (bir-code-blocks c))]
         [i (in-list (bir-block-instrs b))])
    (match i
      [(? i-addrof?)
       (define s (i-addrof-slot i))
       (when (slot? s) (hash-set! h s #t))]
      [_ (void)]))
  h)

;; 所有 raw 标量/ptr/lambda-ptr/bool 槽都可进入 RA。
;; home 寄存器保存该类型的 64 位 canonical 值：
;;   - slot-load 从 home 读：直接使用；
;;   - slot-store 到 home：按类型截断/规范化；
;;   - 内存路径由 backend 的类型感知 load/store 负责扩展/截断。
;; 聚合/val 不参与。
(define (register-slot? s addr-taken)
  (define t (slot-type s))
  (and (eq? (slot-region s) 'raw)
       (not (hash-has-key? addr-taken s))
       (or (int-type? t)
           (type-ptr? t)
           (type-lambda-ptr? t)
           (type-bool? t))))

(define (candidate-slots c layout addr-taken)
  (for/fold ([h (make-hash)])
            ([s (in-list (frame-layout-slots layout))])
    (when (register-slot? s addr-taken)
      (hash-set! h s #t))
    h))

;; ---------------------------------------------------------------------------
;; liveness / use-def

(define (candidate? candidates x)
  (and (slot? x) (hash-has-key? candidates x)))

(define (candidate-set candidates xs)
  (for/fold ([h (make-hash)])
            ([x (in-list xs)])
    (when (candidate? candidates x) (hash-set! h x #t))
    h))

(define (instr-use-def candidates i)
  (define-values (u d) (bir-instr-use-def i))
  (values (candidate-set candidates u) (candidate-set candidates d)))

(define (term-use-def candidates t)
  (define-values (u d) (bir-term-use-def t))
  (values (candidate-set candidates u) (candidate-set candidates d)))

;; ---------------------------------------------------------------------------
;; interval 干涉图 / 着色

(define (slot-order-key s)
  (format "~a:~a" (slot-off s) (or (slot-name s) "")))

(define (range-key r)
  (format "~a:~a:~a:~a"
          (slot-off (reg-range-slot r))
          (or (slot-name (reg-range-slot r)) "")
          (reg-range-start r)
          (reg-range-end r)))

(define (candidate-ranges candidates intervals)
  (for*/list ([slot (in-list (sort (hash-keys candidates)
                                   string<? #:key slot-order-key))]
              #:when (hash-has-key? intervals slot)
              [r (in-list (live-interval-ranges (hash-ref intervals slot)))])
    (reg-range slot (car r) (cdr r))))

(define (range-overlap? a b)
  (and (<= (reg-range-start a) (reg-range-end b))
       (<= (reg-range-start b) (reg-range-end a))))

(define (range-interference ranges)
  (define g (make-graph))
  (for ([r (in-list ranges)]) (graph-add-vertex! g r))
  (for* ([a (in-list ranges)] [b (in-list ranges)]
         #:unless (eq? (reg-range-slot a) (reg-range-slot b)))
    (when (range-overlap? a b)
      (graph-add-edge! g a b)))
  g)

(define (color-ranges ranges g available)
  (greedy-color g available
                #:vertices ranges
                #:vertex-key range-key))

;; 同一个槽仍然只保留一个 home：选该槽所有已着色 interval 中总长度最大的颜色。
;; 其它颜色的 interval 是局部 spill；总长度相同则按 available 顺序。
(define (choose-slot-homes ranges colors available)
  (define by-slot (make-hash))
  (for ([r (in-list ranges)])
    (define c (hash-ref colors r #f))
    (when c
      (define slot (reg-range-slot r))
      (define len (add1 (- (reg-range-end r) (reg-range-start r))))
      (define by-color
        (hash-ref by-slot slot
                  (lambda ()
                    (define h (make-hash))
                    (hash-set! by-slot slot h)
                    h)))
      (hash-update! by-color c (lambda (n) (+ n len)) 0)))
  (for/fold ([regs (make-hash)]) ([(slot by-color) (in-hash by-slot)])
    (define-values (home _home-len)
      (for/fold ([best #f] [best-len 0]) ([c (in-list available)])
        (define len (hash-ref by-color c 0))
        (if (> len best-len)
            (values c len)
            (values best best-len))))
    (when home (hash-set! regs slot home))
    regs))

(define (range-states ranges colors regs)
  (for/hash ([r (in-list ranges)])
    (define home (hash-ref regs (reg-range-slot r) #f))
    (values r (if (and home (eq? (hash-ref colors r #f) home))
                  'home
                  'memory))))

;; ---------------------------------------------------------------------------
;; per-instruction home

(define (build-instr-homes m ranges states regs)
  (define home-ranges (make-hash))
  (for ([r (in-list ranges)] #:when (eq? (hash-ref states r) 'home))
    (define slot (reg-range-slot r))
    (hash-update! home-ranges slot
                  (lambda (xs) (cons (cons (reg-range-start r) (reg-range-end r)) xs))
                  '()))
  (define home-slots (sort (hash-keys regs) string<? #:key slot-order-key))
  (define instr-homes (make-hasheq))
  (for ([mi (in-vector (mfunc-positions m))])
    (define pos (minstr-pos mi))
    (define h
      (for/hash ([slot (in-list home-slots)])
        (values slot
                (if (for/or ([r (in-list (hash-ref home-ranges slot '()))])
                      (and (<= (car r) pos) (<= pos (cdr r))))
                    (hash-ref regs slot)
                    #f))))
    (hash-set! instr-homes (minstr-datum mi) h))
  instr-homes)

;; ---------------------------------------------------------------------------
;; 局部 spill/reload：在 home interval 与 memory interval 的边界插入

(define (state-table ranges states)
  (for/fold ([h (make-hash)]) ([r (in-list ranges)])
    (define slot (reg-range-slot r))
    (hash-update! h slot
                  (lambda (xs)
                    (cons (list (reg-range-start r) (reg-range-end r)
                                (hash-ref states r))
                          xs))
                  '())
    h))

(define (state-at table slot pos)
  (for/or ([e (in-list (hash-ref table slot '()))])
    (and (<= (car e) pos) (<= pos (cadr e)) (caddr e))))

(define (sorted-slots slots)
  (sort (remove-duplicates slots) string<? #:key slot-order-key))

(define (block-src b)
  (or (bir-block-src b)
      (and (pair? (bir-block-instrs b)) (i-src (car (bir-block-instrs b))))
      (and (bir-block-term b) (i-src (bir-block-term b)))))

(define (insert-local-spills c m regs states)
  (define bir-blocks (list->vector (bir-code-blocks c)))
  (define mblocks (list->vector (mfunc-blocks m)))
  (define nblocks (vector-length bir-blocks))
  (define table (state-table (hash-keys states) states))
  (define slots (sorted-slots (hash-keys regs)))
  ;; 每个 block 的每槽状态向量，索引与 mblock-instrs 对齐（含 term）。
  (define block-states
    (for/vector ([mb (in-vector mblocks)])
      (for/hash ([slot (in-list slots)])
        (values slot
                (list->vector
                 (for/list ([mi (in-list (mblock-instrs mb))])
                   (state-at table slot (minstr-pos mi))))))))
  ;; label -> block index / predecessor map
  (define index-of
    (for/hash ([b (in-vector bir-blocks)] [i (in-naturals)])
      (values (bir-block-label b) i)))
  (define preds
    (for/fold ([h (make-hash)]) ([mb (in-vector mblocks)] [idx (in-naturals)])
      (for ([succ (in-list (mblock-succs mb))])
        (when (hash-ref index-of succ #f)
          (hash-update! h succ (lambda (xs) (cons idx xs)) '())))
      h))
  ;; 每块的首/末状态，用于跨块边。
  (define first-states
    (for/vector ([svs (in-vector block-states)])
      (for/hash ([slot (in-list slots)])
        (define sv (hash-ref svs slot))
        (values slot (if (zero? (vector-length sv)) #f (vector-ref sv 0))))))
  (define last-states
    (for/vector ([svs (in-vector block-states)])
      (for/hash ([slot (in-list slots)])
        (define sv (hash-ref svs slot))
        (values slot (if (zero? (vector-length sv))
                         #f
                         (vector-ref sv (sub1 (vector-length sv))))))))
  ;; 每个 block 的插入点。
  (define pre (make-vector nblocks '()))
  (define post-reload (make-vector nblocks '()))
  (define post-spill (make-vector nblocks '()))
  (define befores (make-vector nblocks #f))
  (define afters (make-vector nblocks #f))
  (for ([b (in-vector bir-blocks)] [idx (in-naturals)])
    (define n (length (bir-block-instrs b)))
    (vector-set! befores idx (make-vector n '()))
    (vector-set! afters idx (make-vector n '())))
  ;; 块内转移。
  (for ([mb (in-vector mblocks)] [idx (in-naturals)])
    (define b (vector-ref bir-blocks idx))
    (define instrs (bir-block-instrs b))
    (define n (length instrs))
    (define svs (vector-ref block-states idx))
    (for ([slot (in-list slots)])
      (define sv (hash-ref svs slot))
      (define len (vector-length sv))
      (for ([i (in-range (max 0 (sub1 len)))])
        (define a (vector-ref sv i))
        (define z (vector-ref sv (add1 i)))
        (cond
          [(and (eq? a 'home) (eq? z 'memory))
           (when (< i n)
             (vector-set! (vector-ref afters idx) i
                          (cons slot (vector-ref (vector-ref afters idx) i))))]
          [(and (eq? a 'memory) (eq? z 'home))
           (cond
             [(< (add1 i) n)
              (vector-set! (vector-ref befores idx) (add1 i)
                           (cons slot (vector-ref (vector-ref befores idx) (add1 i))))]
             [(= (add1 i) n)
              ;; rel->term：term 前 reload。
              (vector-set! post-reload idx (cons slot (vector-ref post-reload idx)))]
             [else (void)])]
          [else (void)])))
    (void))
  ;; 跨块边：home -> memory 时在源块末尾 spill。
  (for ([mb (in-vector mblocks)] [idx (in-naturals)])
    (for ([succ (in-list (mblock-succs mb))])
      (define sidx (hash-ref index-of succ #f))
      (when sidx
        (for ([slot (in-list slots)])
          (define last (hash-ref (vector-ref last-states idx) slot #f))
          (define first (hash-ref (vector-ref first-states sidx) slot #f))
          (when (and (eq? last 'home) (eq? first 'memory))
            (vector-set! post-spill idx
                         (cons slot (vector-ref post-spill idx))))))))
  ;; memory -> home 时在目标块开头 reload。
  ;; 如果同一个块既有 memory 前驱又有 home 前驱，home 前驱也必须先 spill，
  ;; 否则 reload 会读到旧帧值。
  (for ([sidx (in-range nblocks)])
    (define label (bir-block-label (vector-ref bir-blocks sidx)))
    (define pids (hash-ref preds label '()))
    (for ([slot (in-list slots)])
      (define first (hash-ref (vector-ref first-states sidx) slot #f))
      (define pstats
        (for/list ([pidx (in-list pids)])
          (hash-ref (vector-ref last-states pidx) slot #f)))
      (when (and (eq? first 'home)
                 (for/or ([st (in-list pstats)]) (eq? st 'memory)))
        (vector-set! pre sidx (cons slot (vector-ref pre sidx)))
        (for ([pidx (in-list pids)] [st (in-list pstats)])
          (when (eq? st 'home)
            (vector-set! post-spill pidx
                         (cons slot (vector-ref post-spill pidx))))))))
  ;; 重建 blocks。
  (for/list ([b (in-vector bir-blocks)] [idx (in-naturals)])
    (define instrs (bir-block-instrs b))
    (define src0 (block-src b))
    (define before (vector-ref befores idx))
    (define after (vector-ref afters idx))
    (define pre-slots (sorted-slots (vector-ref pre idx)))
    (define post-reload-slots (sorted-slots (vector-ref post-reload idx)))
    (define post-spill-slots (sorted-slots (vector-ref post-spill idx)))
    (define out
      (append
       (for/list ([s (in-list pre-slots)])
         (i-reload s (derived-source src0)))
       (append*
        (for/list ([i (in-list instrs)] [pos (in-naturals)])
          (append
           (for/list ([s (in-list (sorted-slots (vector-ref before pos)))])
             (i-reload s (derived-source (i-src i))))
           (list i)
           (for/list ([s (in-list (sorted-slots (vector-ref after pos)))])
             (i-spill s (derived-source (i-src i)))))))
       (for/list ([s (in-list post-reload-slots)])
         (i-reload s (derived-source src0)))
       (for/list ([s (in-list post-spill-slots)])
         (i-spill s (derived-source src0)))))
    (struct-copy bir-block b [instrs out])))

;; ---------------------------------------------------------------------------
;; clobber spill/reload
;;
;; call 和 asm 都可能破坏物理寄存器。这里在破坏点前 spill、后 reload
;; 那些 home 命中 clobber 且仍然 live 的槽。
;;
;; 只有该指令处 home 生效的槽才需要保存；局部 spill 到帧槽的区间已经是 memory。
;;
;; asm 的 out/inout 绑定不 spill：asm 自己负责更新该槽。
;; in 绑定仍按普通 live 槽处理；如果 home 被 asm 的 fixed 寄存器破坏，
;; 由这里保存/恢复。

(define (asm-clobber-registers i)
  (define h (make-hash))
  (for ([ins (in-list (i-asm-instrs i))])
    (match (asm-instr-datum ins)
      [(list 'fixed-reg _v preg)
       (define p (canonical-preg preg))
       (when (memq p slot-registers)
         (hash-set! h p #t))]
      [_ (void)]))
  h)

(define (asm-bound-out-slots i)
  (for/hash ([b (in-list (i-asm-bind i))]
             #:when (memq (cadr b) '(out inout)))
    (define source (caddr b))
    (values source #t)))

(define (clobbered-live-slots c ins live)
  (cond
    [(or (i-call? ins) (i-call-ptr? ins))
     (define dst (if (i-call? ins) (i-call-dst ins) (i-call-ptr-dst ins)))
     (for/list ([s (in-hash-keys live)]
                #:when (and (not (equal? s dst))
                            (bir-code-home-at c ins s)))
       s)]
    [(i-asm? ins)
     (define clobbers (asm-clobber-registers ins))
     (define exempt (asm-bound-out-slots ins))
     (for/list ([s (in-hash-keys live)]
                #:when (and (not (hash-has-key? exempt s))
                            (bir-code-home-at c ins s)
                            (hash-has-key? clobbers (bir-code-home-at c ins s))))
       s)]
    [else '()]))

(define (insert-clobber-spills c live-in live-out candidates)
  (for/list ([b (in-list (bir-code-blocks c))])
    (define instrs (bir-block-instrs b))
    (define n (length instrs))
    (define before (make-vector n '()))
    (define after (make-vector n '()))
    (define-values (tu _td) (term-use-def candidates (bir-block-term b)))
    (define live (hash-union (hash-ref live-out (bir-block-label b)) tu))
    (for ([i (in-range (sub1 n) -1 -1)])
      (define ins (list-ref instrs i))
      (define keep
        (sort (clobbered-live-slots c ins live)
              string<? #:key slot-order-key))
      (unless (null? keep)
        (vector-set! before i (for/list ([s (in-list keep)]) (i-spill s (derived-source (i-src ins)))))
        (vector-set! after i (for/list ([s (in-list keep)]) (i-reload s (derived-source (i-src ins))))))
      (define-values (u d) (instr-use-def candidates ins))
      (set! live (hash-union u (hash-minus live d))))
    (define out '())
    (for ([i (in-list instrs)] [idx (in-naturals)])
      (set! out (append out (vector-ref before idx) (list i) (vector-ref after idx))))
    (struct-copy bir-block b [instrs out])))
