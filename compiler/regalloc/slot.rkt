#lang racket/base

;; BIR 槽的寄存器分配。
;;
;; 这里只认识 BIR slot 与通用 alloc-node；asm vreg 由 asm-region 转成同一
;; alloc-node 后进入同一张图，但编排在 asm-region/allocate.rkt。
;;
;; 槽分配结果：
;;   slot-allocation.regs        : hash slot -> preg
;;   slot-allocation.instr-homes : hash (eq?) instr -> hash slot -> preg | #f
;;
;; 同一个槽仍只选一个 home 寄存器；没拿到 home 的 slot interval 留在帧槽
;; （局部 spill），并在 home/memory 边界插入 i-spill / i-reload。

(provide assign-slot-registers
         address-taken-slots
         candidate-slots
         collect-slot-nodes
         slot-node?
         choose-slot-homes
         range-states
         build-instr-homes
         insert-local-spills
         insert-clobber-spills
         choose-spill-victim
         slot-order-key)

(require racket/list
         racket/match
         racket/vector
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "color.rkt"
         "../liveness/api.rkt"
         "node.rkt")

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

(define (register-slot? s addr-taken)
  (define t (slot-type s))
  (and (eq? (slot-region s) 'raw)
       (not (hash-has-key? addr-taken s))
       ;; Hidden sret parameter is read directly from its frame slot on return;
       ;; it must not get a register home that can be clobbered.
       (not (equal? (slot-name s) "sret"))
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
;; slot interval -> alloc-node

(define (slot-order-key s)
  (format "~a:~a" (slot-off s) (or (slot-name s) "")))

(define (slot-range-key slot start end)
  (format "s:~a:~a:~a:~a"
          (slot-off slot)
          (or (slot-name slot) "")
          start end))

(define (collect-slot-nodes candidates intervals)
  (for*/list ([slot (in-list (sort (hash-keys candidates)
                                   string<? #:key slot-order-key))]
              #:when (hash-has-key? intervals slot)
              [r (in-list (live-interval-ranges (hash-ref intervals slot)))])
    (alloc-node slot slot (list r) slot-registers #f slot-only-forbidden #f
                0 #f (slot-range-key slot (car r) (cdr r)))))

;; ---------------------------------------------------------------------------
;; BIR-only 分配

(define (assign-slot-registers m)
  (machine-module (bir-module-path m)
                  (bir-module-globals m)
                  (for/list ([c (in-list (bir-module-codes m))])
                    (assign-code c))))

(define (assign-code c)
  (define layout (bir-code-layout c))
  (define addr-taken (address-taken-slots c))
  (define candidates (candidate-slots c layout addr-taken))
  (cond
    [(zero? (hash-count candidates))
     (machine-code c (slot-allocation (make-hash) (make-hash)))]
    [else
     (define m (linearize-code c))
     (define lv (machine-liveness m))
     (define intervals (live-intervals m lv))
     (define live-in (mliveness-live-in lv))
     (define live-out (mliveness-live-out lv))
     (define nodes (collect-slot-nodes candidates intervals))
     (cond
       [(null? nodes)
        (machine-code c (slot-allocation (make-hash) (make-hash)))]
       [else
        (define forbidden (for/hash ([n (in-list nodes)])
                            (values n (node-forbidden n))))
        (define colors
          (greedy-color (node-interference nodes)
                        allocatable-registers
                        #:available-for node-candidates
                        #:forbidden forbidden
                        #:vertices nodes
                        #:vertex-key node-key))
        (define regs (choose-slot-homes nodes colors allocatable-registers))
        (define states (range-states nodes colors regs))
        (define instr-homes (build-instr-homes m nodes states regs))
        (define alloc (slot-allocation regs instr-homes))
        (define c1 (struct-copy bir-code c
                               [blocks (insert-local-spills c m regs states)]))
        (define c2 (struct-copy bir-code c1
                               [blocks (insert-clobber-spills
                                        c1 alloc live-in live-out candidates)]))
        (machine-code c2 alloc)])]))

;; ---------------------------------------------------------------------------
;; slot home / instruction homes

(define (choose-slot-homes nodes colors available
                           #:preferred [preferred (hash)])
  (define by-slot (make-hash))
  (for ([n (in-list nodes)] #:when (slot-node? n))
    (define c (hash-ref colors n #f))
    (when c
      (define slot (node-owner n))
      (define len
        (for/sum ([r (in-list (node-ranges n))])
          (add1 (- (cdr r) (car r)))))
      (define by-color
        (hash-ref by-slot slot
                  (lambda ()
                    (define h (make-hash))
                    (hash-set! by-slot slot h)
                    h)))
      (hash-update! by-color c (lambda (n) (+ n len)) 0)))
  ;; coalesced source 可能没有其它 slot range；也要给它选 home。
  (for ([slot (in-hash-keys preferred)])
    (hash-ref by-slot slot
              (lambda ()
                (define h (make-hash))
                (hash-set! by-slot slot h)
                h)))
  (for/fold ([regs (make-hash)]) ([(slot by-color) (in-hash by-slot)])
    (define pref (hash-ref preferred slot #f))
    (define home
      (if (and pref
               (memq pref slot-registers)
               (positive? (hash-ref by-color pref 0)))
          pref
          (let-values ([(best _best-len)
                        (for/fold ([best #f] [best-len 0])
                                  ([c (in-list available)])
                          (define len (hash-ref by-color c 0))
                          (if (> len best-len)
                              (values c len)
                              (values best best-len)))])
            best)))
    (when home (hash-set! regs slot home))
    regs))

(define (range-states nodes colors regs)
  (for/hash ([n (in-list nodes)] #:when (slot-node? n))
    (define slot (node-owner n))
    (define home (hash-ref regs slot #f))
    (values n (if (and home (eq? (hash-ref colors n #f) home))
                  'home
                  'memory))))

(define (build-instr-homes m nodes states regs)
  (define home-ranges (make-hash))
  (for ([n (in-list nodes)] #:when (and (slot-node? n)
                                        (eq? (hash-ref states n #f) 'home)))
    (define slot (node-owner n))
    (hash-update! home-ranges slot
                  (lambda (xs) (append (node-ranges n) xs))
                  '()))
  (define home-slots (sort (hash-keys regs) string<? #:key slot-order-key))
  (define instr-homes (make-hasheq))
  (for ([mi (in-vector (mfunc-positions m))])
    ;; asm 内部事件不是 BIR 对象；home 表仍以 BIR i-asm 为 key。
    (unless (memq (minstr-kind mi) '(asm-sub asm-start asm-end))
      (define pos (minstr-pos mi))
      (define h
        (for/hash ([slot (in-list home-slots)])
          (values slot
                  (if (for/or ([r (in-list (hash-ref home-ranges slot '()))])
                        (and (<= (car r) pos) (<= pos (cdr r))))
                      (hash-ref regs slot)
                      #f))))
      (hash-set! instr-homes (minstr-datum mi) h)))
  instr-homes)

;; ---------------------------------------------------------------------------
;; 局部 spill/reload：在 home interval 与 memory interval 的边界插入

(define (state-table states)
  (for/fold ([h (make-hash)]) ([n (in-list (hash-keys states))])
    (when (slot-node? n)
      (define slot (node-owner n))
      (for ([r (in-list (node-ranges n))])
        (hash-update! h slot
                      (lambda (xs)
                        (cons (list (car r) (cdr r) (hash-ref states n)) xs))
                      '())))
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

(define (bir-level-minstr? mi)
  (not (memq (minstr-kind mi) '(asm-sub asm-start asm-end))))

(define (insert-local-spills c m regs states)
  (define bir-blocks (list->vector (bir-code-blocks c)))
  (define mblocks (list->vector (mfunc-blocks m)))
  (define nblocks (vector-length bir-blocks))
  (define table (state-table states))
  (define slots (sorted-slots (hash-keys regs)))
  ;; 每个 block 的每槽状态向量，索引与 BIR 级 minstr 对齐（含 term）。
  ;; asm 内部事件不改变槽 home 状态，只占位置。
  (define block-states
    (for/vector ([mb (in-vector mblocks)])
      (for/hash ([slot (in-list slots)])
        (values slot
                (list->vector
                 (for/list ([mi (in-list (mblock-instrs mb))]
                            #:when (bir-level-minstr? mi))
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
;; use/def helpers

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
;; clobber spill/reload
;;
;; call 和 asm 都可能破坏物理寄存器。这里在破坏点前 spill、后 reload
;; 那些 home 命中 clobber 且仍然 live 的槽。
;;
;; 只有该指令处 home 生效的槽才需要保存；局部 spill 到帧槽的区间已经是 memory。
;; asm 的 out/inout 绑定不 spill：asm 自己负责更新该槽。
;; in 绑定仍按普通 live 槽处理；如果 home 被 asm 的 fixed 寄存器破坏，
;; 由 asm-region 提供的 clobber-info 决定。

(define (clobbered-live-slots alloc ins live clobber-info)
  (cond
    [(i-call? ins)
     (define dst (i-call-dst ins))
     (for/list ([s (in-hash-keys live)]
                #:when (and (not (equal? s dst))
                            (slot-home-at alloc ins s)))
       s)]
    [(i-asm? ins)
     (define-values (clobbers exempt) (clobber-info ins))
     (if clobbers
         (for/list ([s (in-hash-keys live)]
                    #:when (and (not (hash-has-key? exempt s))
                                (slot-home-at alloc ins s)
                                (hash-has-key? clobbers (slot-home-at alloc ins s))))
           s)
         '())]
    [else '()]))

(define (insert-clobber-spills c alloc live-in live-out candidates
                               #:clobber-info [clobber-info (lambda (_i) (values #f #f))])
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
        (sort (clobbered-live-slots alloc ins live clobber-info)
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

;; ---------------------------------------------------------------------------
;; spill victim selection (generic; asm-region owns the spill loop)

(define (choose-spill-victim candidates)
  (define sorted
    (sort (hash-keys candidates)
          (lambda (a b)
            (define ca (node-spill-cost a))
            (define cb (node-spill-cost b))
            (if (= ca cb)
                (string<? (node-key a) (node-key b))
                (< ca cb)))))
  (car sorted))
