#lang racket/base

;; MIR spill 物化：把 spilled vreg 的 use/def 变成显式 load/store（或常量 remat），
;; 并把其余 vreg 直接替换成分配好的 preg。
;;
;; 关键：这一步在**分配之后**。插入的 load/store 目标寄存器是**物理寄存器**，
;; 不产生新 vreg，因此不需要重跑 liveness，也不会改变干涉图。对照 Chez：
;; spill 的 load/store 在 select-instructions! 里生成，那个 pass 拿的就是每条
;; 指令的 live 集合。
;;
;; 这个 pass 还负责 **spill-everywhere（逐段常驻）**：
;;   对一个 spilled vreg，如果存在一段连续位置，其中某个分配寄存器全程空闲，
;;   就让它在这一段常驻——段首 load 一次、段内直接用、段尾 store 一次。
;;   段不跨 call/barrier（那些位置寄存器会被破坏），也不跨 const（常量走 remat）。
;;   段长（访问数）小于 2 时不值得，退回逐次 load/store。
;;
;; 输入：原始 MIR（已 barrier + ABI 展开）、它的 liveness、分配结果。
;; 输出：final MIR（只有 preg / frame / imm / label / sym）+ vreg -> preg 的位置表。

(provide materialize-mir
         materialize-vreg-consts
         materialize-fresh-layout)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "mir.rkt"
         "liveness.rkt")

(define (errorf fmt . args) (apply error 'mir-materialize fmt args))

;; 一个段至少要有这么多访问才值得“段首 load + 段尾 store”。
(define min-segment-accesses 2)

;; 段不能跨过这些位置：call 会破坏全部 caller-clobber 寄存器。
(define (barrier-op? op)
  (memq op '(call call-jump tailcall tailjump safepoint)))

;; ---------------------------------------------------------------------------
;; 常量 remat

;; 常量 remat 用的常量表；与 opt 的立即数落地共用同一分析。
(define (materialize-vreg-consts c) (mir-vreg-constants c))

;; ---------------------------------------------------------------------------
;; fresh 槽（asm temp 的 backup）按 owner 区间复用

(define (collect-fresh x)
  (cond
    [(m-fresh? x) (list (m-fresh-id x))]
    [(pair? x) (append* (map collect-fresh x))]
    [(vector? x) (append* (for/list ([y (in-vector x)]) (collect-fresh y)))]
    [(hash? x) (append* (for/list ([y (in-hash-values x)]) (collect-fresh y)))]
    [else '()]))

(define (fresh-slot-ids c)
  (define h (make-hash))
  (for ([v (in-list (collect-mir-vregs c))])
    (define b (mir-vreg-backup v))
    (when (m-fresh? b) (hash-set! h (m-fresh-id b) #t)))
  (for ([i (in-list (mir-code-instrs c))])
    (for ([id (in-list (collect-fresh (mir-instr-args i)))])
      (hash-set! h id #t)))
  (sort (hash-keys h) <))

;; fresh id -> owner vreg（asm temp 的 backup 是 fresh）。
(define (fresh-owners c)
  (for/fold ([h (make-hasheq)]) ([v (in-list (collect-mir-vregs c))])
    (cond [(m-fresh? (mir-vreg-backup v)) (hash-set! h (m-fresh-id (mir-vreg-backup v)) v) h]
          [else h])))

(define (ranges-overlap? a b)
  (for*/or ([ra (in-list a)] [rb (in-list b)])
    (and (<= (car ra) (cdr rb)) (<= (car rb) (cdr ra)))))

;; 返回 (values 新 layout fresh-id -> m-frame)。
;;
;; 一个 fresh 槽只被它的 owner vreg 使用，所以“两个 fresh 槽能不能合并”就是
;; “两个 owner 的 live range 互不重叠”。区间图按 start 排序做 first-fit 即最优，
;; 且天然确定（同 start 时按 id）。槽数 = 最大同时占用数。
(define (materialize-fresh-layout c lv ranges)
  (define ids (fresh-slot-ids c))
  (define owners (fresh-owners c))
  (define interval-of
    (for/hasheq ([id (in-list ids)])
      (define v (hash-ref owners id #f))
      (values id (if v (hash-ref ranges v '()) '()))))
  (define (start-of id)
    (define rs (hash-ref interval-of id '()))
    (if (null? rs) +inf.0 (car (car rs))))
  (define order
    (sort ids (lambda (a b)
                (define sa (start-of a)) (define sb (start-of b))
                (cond [(< sa sb) #t] [(> sa sb) #f] [else (< a b)]))))
  (define zones '())                    ; 槽号 -> 已占用区间
  (define slot-of (make-hasheq))
  (for ([id (in-list order)])
    (define rs (hash-ref interval-of id '()))
    (define n (length zones))
    (let loop ([i 0])
      (cond
        [(= i n)
         (set! zones (append zones (list rs)))
         (hash-set! slot-of id i)]
        [(and (pair? rs) (ranges-overlap? rs (list-ref zones i))) (loop (add1 i))]
        [else
         (set! zones (append (take zones i)
                             (list (append (list-ref zones i) rs))
                             (drop zones (add1 i))))
         (hash-set! slot-of id i)])))
  (define-values (layout* slots)
    (frame-layout-add-raw-slots (mir-code-layout c) (length zones)))
  (values layout*
          (for/hash ([id (in-list ids)])
            (values id (m-frame (list-ref slots (hash-ref slot-of id)))))))

;; ---------------------------------------------------------------------------
;; 物化

(define (vreg-type! v)
  (or (mir-vreg-type v)
      (errorf "spilled vreg ~a has no type" (mir-vreg-key v))))

(define (vreg-backup! v)
  (or (mir-vreg-backup v)
      (errorf "spilled vreg ~a has no backup" (mir-vreg-key v))))

;; 操作数里出现的物理寄存器（含 clobbers 这种“看起来像 vreg 的名字”）。
(define (operand-pregs x)
  (cond
    [(m-preg? x) (list (m-preg-p x))]
    [(pair? x) (append* (map operand-pregs x))]
    [(vector? x) (append* (for/list ([y (in-vector x)]) (operand-pregs y)))]
    [(hash? x) (append* (for/list ([y (in-hash-values x)]) (operand-pregs y)))]
    [else '()]))

;; 逐次物化用的 scratch 池：先是“只为 spill 保留”的寄存器（分配器不会用，
;; 所以在每个指令处都闲置），再退回该指令处空闲的分配寄存器。
(define scratch-pool (append spill-scratch-registers allocation-registers))

(define (materialize-mir c lv colors spilled #:ranges [ranges #f])
  (define positions (mir-liveness-info-positions lv))
  (define pos-count (vector-length positions))
  (define live-before (mir-liveness-info-live-before lv))
  (define live-after (mir-liveness-info-live-after lv))
  (define ranges* (or ranges (mir-live-ranges c lv)))
  (define consts (materialize-vreg-consts c))
  (define-values (layout* fresh-map) (materialize-fresh-layout c lv ranges*))
  (define (spilled? v) (hash-has-key? spilled v))

  (define pos-of (make-hasheq))
  (for ([p (in-vector positions)])
    (hash-set! pos-of (mir-position-instr p) (mir-position-idx p)))
  (define (instr-at pos) (mir-position-instr (vector-ref positions pos)))

  ;; 被 spill 的 vreg 的落点：value 是 BIR 帧槽，asm temp 是 fresh 槽
  ;; （fresh 槽已经在这里分配好，所以直接查表，不再留给 finalize）。
  (define (backup-operand v)
    (define b (vreg-backup! v))
    (if (m-fresh? b)
        (or (hash-ref fresh-map (m-fresh-id b) #f)
            (errorf "fresh slot ~a was not assigned" (m-fresh-id b)))
        b))

  ;; ---- 每个位置的访问与基础忙集 -------------------------------------------

  ;; vreg -> 升序的访问位置（use 或 def）列表。
  (define access-of (make-hasheq))
  (for ([p (in-vector positions)])
    (define pos (mir-position-idx p))
    (define-values (u d) (mir-instr-use-def (mir-position-instr p)))
    (for ([v (in-list (dedupe-eq (append (filter mir-vreg? u) (filter mir-vreg? d))))])
      (when (spilled? v)
        (define prev (hash-ref access-of v '()))
        (unless (and (pair? prev) (= (car prev) pos))
          (hash-set! access-of v (cons pos prev))))))
  (for ([(v ps) (in-hash access-of)]) (hash-set! access-of v (reverse ps)))

  ;; 基础忙集：该位置活值占用的颜色 + 指令里字面出现的 preg（RA5）。
  (define base-busy (make-vector pos-count #f))
  (define (base-busy-at pos)
    (or (vector-ref base-busy pos)
        (let ([h (make-hasheq)])
          (for ([live (in-list (list (vector-ref live-before pos)
                                     (vector-ref live-after pos)))])
            (for ([(v _) (in-hash live)])
              (when (mir-vreg? v)
                (define q (hash-ref colors v #f))
                (when q (hash-set! h q #t)))))
          (for ([q (in-list (operand-pregs (mir-instr-args (instr-at pos))))])
            (hash-set! h q #t))
          (vector-set! base-busy pos h)
          h)))

  ;; 段保留：pos -> (listof preg)；pos -> (hasheq vreg -> preg)
  (define reserved (make-vector pos-count '()))
  (define pos-seg (make-vector pos-count #f))
  (define (free? pos preg)
    (and (not (hash-has-key? (base-busy-at pos) preg))
         (not (memq preg (vector-ref reserved pos)))))
  (define (busy-at pos)
    (define h (hash-copy (base-busy-at pos)))
    (for ([q (in-list (vector-ref reserved pos))]) (hash-set! h q #t))
    h)

  ;; 段不能跨 barrier（call 会破坏寄存器）。
  (define barrier-at
    (for/vector ([p (in-vector positions)])
      (barrier-op? (mir-instr-op (mir-position-instr p)))))

  ;; ---- 段的边界指令 -------------------------------------------------------

  (define boundary-pre (make-hasheq))    ; pos -> (listof instr)
  (define boundary-post (make-hasheq))
  (define (push-boundary! table pos i)
    (hash-set! table pos (append (hash-ref table pos '()) (list i))))
  (define (access-use? v pos)
    (define-values (u _d) (mir-instr-use-def (instr-at pos)))
    (and (memq v u) #t))
  (define (access-def? v pos)
    (define-values (_u d) (mir-instr-use-def (instr-at pos)))
    (and (memq v d) #t))

  ;; ---- 段分配（spill-everywhere）------------------------------------------

  ;; 对一个 spilled vreg 贪心地切段：从每个访问出发，只要同一个寄存器在
  ;; “到下一个访问为止”的每个位置都空闲、且没跨 barrier，就把它留在段里。
  ;; 这样压力下降的地方会自动开新段，压力高的地方退回逐次 load/store。
  (define (assign-segments! v)
    (define acc (hash-ref access-of v '()))
    (define state #f)                    ; (list start last preg count has-def?)
    (define (flush!)
      (when state
        (match-define (list start last preg cnt has-def?) state)
        (when (>= cnt min-segment-accesses)
          (for ([q (in-range start (add1 last))])
            (vector-set! reserved q (cons preg (vector-ref reserved q)))
            (define h (or (vector-ref pos-seg q)
                          (let ([h (make-hasheq)]) (vector-set! pos-seg q h) h)))
            (hash-set! h v preg))
          (emit-segment-boundaries! v start last preg has-def?))
        (set! state #f)))
    (for ([pos (in-list acc)])
      (define st state)
      (define can-extend
        (and st
             (for/and ([q (in-range (add1 (cadr st)) (add1 pos))])
               (and (not (vector-ref barrier-at q)) (free? q (caddr st))))))
      (cond
        [can-extend
         (set! state (list (car st) pos (caddr st) (add1 (cadddr st))
                           (or (cadddr (cdr st)) (access-def? v pos))))]
        [else
         (flush!)
         (define preg (findf (lambda (r) (free? pos r)) allocation-registers))
         (when preg
           (set! state (list pos pos preg 1 (access-def? v pos))))]))
    (flush!))

  (define (emit-segment-boundaries! v start last preg has-def?)
    (define src (mir-instr-src (instr-at start)))
    (define origin (mir-instr-origin (instr-at start)))
    (define ty (m-type (vreg-type! v)))
    ;; 段首是读 -> 先把值从 backup 装进寄存器。
    (when (access-use? v start)
      (push-boundary! boundary-pre start
                      (mir-instr 'load (list ty (m-preg preg) (backup-operand v) (m-imm 0))
                                 src origin)))
    ;; 段内写过、且后面还会读 -> 段尾写回 backup（save 自己会写）。
    (define last-is-save? (eq? (mir-instr-op (instr-at last)) 'save))
    (define later-access? (for/or ([p (in-list (hash-ref access-of v '()))]) (> p last)))
    (when (and has-def? later-access? (not last-is-save?))
      (push-boundary! boundary-post last
                      (mir-instr 'store (list ty (backup-operand v) (m-imm 0) (m-preg preg))
                                 src origin))))

  (for ([v (in-list (sort (for/list ([v (in-hash-keys spilled)]) v)
                          string<? #:key mir-vreg-key))])
    (unless (hash-has-key? consts v)     ; 常量走 remat，不占寄存器
      (assign-segments! v)))

  ;; ---- 指令改写 -----------------------------------------------------------

  ;; use/def 列表里同时有 mir-vreg 与 preg，只挑出被 spill 的 vreg。
  (define (spilled-vregs vs)
    (dedupe-eq (for/list ([v (in-list vs)] #:when (and (mir-vreg? v) (spilled? v))) v)))
  (define (ops->vregs os) (for/list ([o (in-list os)] #:when (m-vreg? o)) (m-vreg-v o)))
  (define (seg-at pos v)
    (define h (vector-ref pos-seg pos))
    (and h (hash-ref h v #f)))
  (define (in-seg? pos v) (and (seg-at pos v) #t))

  ;; 为一条指令里被 spill 的操作数分配 scratch（每个 vreg 一个）。
  (define (assign-scratches! vs pos i)
    (define busy (busy-at pos))
    (define scratch (make-hash))
    (for ([v (in-list vs)])
      (define p
        (or (findf (lambda (r) (not (hash-has-key? busy r))) scratch-pool)
            (errorf "~a: no free register for spilled ~a at ~a (busy: ~a)"
                    (mir-instr-op i) (mir-vreg-key v) (or (mir-instr-src i) 'unknown)
                    (sort (map symbol->string (hash-keys busy)) string<?))))
      (hash-set! busy p #t)
      (hash-set! scratch v p))
    scratch)

  ;; vreg -> 最终操作数：颜色 > 段内常驻 > 逐次 scratch。
  (define (resolve x scratch pos where)
    (cond
      [(m-vreg? x)
       (define v (m-vreg-v x))
       (define p (or (hash-ref colors v #f)
                     (seg-at pos v)
                     (hash-ref scratch v #f)
                     (errorf "vreg ~a has neither a colour, a segment nor a scratch (in ~a ~a)"
                             (mir-vreg-key v) where pos)))
       (m-preg p)]
      [(m-fresh? x)
       (or (hash-ref fresh-map (m-fresh-id x) #f)
           (errorf "fresh slot ~a was not assigned" (m-fresh-id x)))]
      [(pair? x) (cons (resolve (car x) scratch pos where) (resolve (cdr x) scratch pos where))]
      [(vector? x) (for/vector ([y (in-vector x)]) (resolve y scratch pos where))]
      [(hash? x) (for/hash ([(k y) (in-hash x)]) (values k (resolve y scratch pos where)))]
      [else x]))

  ;; 普通指令：段外的 use 前 load、def 后 store；段内直接用寄存器。
  (define (normal i pos)
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define-values (u d) (mir-instr-use-def i))
    (define uses (spilled-vregs u))
    (define defs (spilled-vregs d))
    (define out-uses (filter (lambda (v) (not (in-seg? pos v))) uses))
    (define out-defs (filter (lambda (v) (not (in-seg? pos v))) defs))
    (define remat (filter (lambda (v) (hash-has-key? consts v)) out-uses))
    (define loads (filter (lambda (v) (not (hash-has-key? consts v))) out-uses))
    (define stores (filter (lambda (v) (not (hash-has-key? consts v))) out-defs))
    ;; `li` 定义了一个被 spill 的常量：所有 use 都会 remat，这条定义删掉。
    (define dropped?
      (and (eq? (mir-instr-op i) 'li)
           (match (mir-instr-args i)
             [(list dst _) (and (m-vreg? dst) (spilled? (m-vreg-v dst))
                                (hash-has-key? consts (m-vreg-v dst)))]
             [_ #f])))
    (define scratch
      (assign-scratches! (dedupe-eq (append loads remat stores)) pos i))
    (define pre
      (for/list ([v (in-list (append loads remat))])
        (if (hash-has-key? consts v)
            (mir-instr 'li (list (m-preg (hash-ref scratch v))
                                 (m-imm (hash-ref consts v)))
                       src origin)
            (mir-instr 'load (list (m-type (vreg-type! v))
                                   (m-preg (hash-ref scratch v))
                                   (backup-operand v) (m-imm 0))
                       src origin))))
    (define post
      (for/list ([v (in-list stores)])
        (mir-instr 'store (list (m-type (vreg-type! v))
                                (backup-operand v) (m-imm 0)
                                (m-preg (hash-ref scratch v)))
                   src origin)))
    (values pre
            (if dropped?
                #f
                (struct-copy mir-instr i
                             [args (resolve (mir-instr-args i) scratch pos (mir-instr-op i))]))
            post))

  ;; barrier 伪指令：着色 → store/load；spilled 且有段 → 用段寄存器；
  ;; spilled 且无段 → 删掉（值本来就在 backup 槽里）。
  (define (barrier i pos)
    (define v (m-vreg-v (car (mir-instr-args i))))
    (define is-save? (eq? (mir-instr-op i) 'save))
    (define p (cond [(hash-ref colors v #f) => values]
                    [(seg-at pos v) => values]
                    [else #f]))
    (cond
      [(not p) (values '() #f '())]
      [else
       (define backup (resolve (cadr (mir-instr-args i)) (hash) pos (mir-instr-op i)))
       (define src (mir-instr-src i))
       (define origin (mir-instr-origin i))
       (define ty (m-type (or (mir-vreg-type v)
                              (errorf "~a vreg has no type: ~a"
                                      (mir-instr-op i) (mir-vreg-key v)))))
       (values '()
               (if is-save?
                   (mir-instr 'store (list ty backup (m-imm 0) (m-preg p)) src origin)
                   (mir-instr 'load (list ty (m-preg p) backup (m-imm 0)) src origin))
               '())]))

  ;; asm：raw datum 仍按名字，name->vreg 换成最终 preg。
  ;;
  ;; 只为本条 raw 指令真正读/写的 spilled vreg 分配 scratch（select 的
  ;; read/write 集来自指令 effects，是精确的）。别的名字即使属于 spilled vreg
  ;; 也不会出现在 datum 里，映射到哪个寄存器都无所谓。
  (define (asm i pos)
    (match-define (list raw name->vreg uses defs clobbers) (mir-instr-args i))
    (define used (spilled-vregs (append (ops->vregs uses) (ops->vregs defs))))
    (define out (filter (lambda (v) (not (in-seg? pos v))) used))
    (define scratch (assign-scratches! out pos i))
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define (use? v) (memq v (spilled-vregs (ops->vregs uses))))
    (define (def? v) (memq v (spilled-vregs (ops->vregs defs))))
    (define pre
      (for/list ([v (in-list out)] #:when (use? v))
        (if (hash-has-key? consts v)
            (mir-instr 'li (list (m-preg (hash-ref scratch v)) (m-imm (hash-ref consts v)))
                       src origin)
            (mir-instr 'load (list (m-type (vreg-type! v))
                                   (m-preg (hash-ref scratch v))
                                   (backup-operand v) (m-imm 0))
                       src origin))))
    (define post
      (for/list ([v (in-list out)] #:when (def? v))
        (mir-instr 'store (list (m-type (vreg-type! v))
                                (backup-operand v) (m-imm 0)
                                (m-preg (hash-ref scratch v)))
                   src origin)))
    (define fallback (m-preg (car spill-scratch-registers)))
    (define (resolve-name x)
      (cond
        [(and (m-vreg? x) (hash-has-key? colors (m-vreg-v x)))
         (m-preg (hash-ref colors (m-vreg-v x)))]
        [(and (m-vreg? x) (seg-at pos (m-vreg-v x))) => (lambda (q) (m-preg q))]
        [(and (m-vreg? x) (hash-has-key? scratch (m-vreg-v x)))
         (m-preg (hash-ref scratch (m-vreg-v x)))]
        [else fallback]))
    (values pre
            (struct-copy mir-instr i
                         [args (list raw
                                     (for/hash ([(name x) (in-hash name->vreg)])
                                       (values name (resolve-name x)))
                                     (resolve uses scratch pos 'asm)
                                     (resolve defs scratch pos 'asm)
                                     clobbers)])
            post))

  (define (each-instr i)
    (define pos (or (hash-ref pos-of i #f)
                    (errorf "materialize: instruction has no liveness position")))
    (define-values (pre i* post)
      (case (mir-instr-op i)
        [(save restore) (barrier i pos)]
        [(asm) (asm i pos)]
        [else (normal i pos)]))
    (values (append (hash-ref boundary-pre pos '()) pre)
            i*
            (append post (hash-ref boundary-post pos '()))))

  (define blocks
    (for/list ([b (in-list (mir-code-blocks c))])
      (define new-instrs
        (append*
         (for/list ([i (in-list (mir-block-instrs b))])
           (define-values (pre i* post) (each-instr i))
           (append pre (if i* (list i*) '()) post))))
      (define t (mir-block-term b))
      (cond
        [(not t) (mir-block (mir-block-label b) new-instrs #f (mir-block-src b))]
        [else
         (define-values (pre t* post) (each-instr t))
         ;; 块的出口指令不能把 store 放到它后面（不会执行），只能放前面。
         (mir-block (mir-block-label b)
                    (append new-instrs pre post)
                    t*
                    (mir-block-src b))])))

  (values (struct-copy mir-code c [layout layout*] [blocks blocks])
          (for/hash ([(v p) (in-hash colors)]) (values v p))))
