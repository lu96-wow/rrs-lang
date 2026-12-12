#lang racket/base

;; MIR spill 物化：把 spilled vreg 的每次 use/def 变成显式 load/store（或常量
;; 重新物化），并把其余 vreg 直接替换成分配好的 preg。
;;
;; 关键：这一步在**分配之后**。插入的 load/store 目标寄存器是**物理寄存器**，
;; 从“该指令处空闲的分配寄存器”里现挑（RA5）；不产生新 vreg，因此不需要重跑
;; liveness，也不会改变干涉图。对照 Chez：spill 的 load/store 在
;; select-instructions! 里生成，那个 pass 拿的就是每条指令的 live 集合。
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

;; ---------------------------------------------------------------------------
;; 常量 remat

;; vreg -> 立即数：函数内唯一 def 是 `li v, imm` 的 vreg。
;; 这类 vreg 被 spill 时不必 load，直接在 use 处重建（Chez 对常量变量也是
;; 这个处理：spill 常量不占栈）。
(define (materialize-vreg-consts c)
  (define defs (make-hash))
  (define vals (make-hash))
  (for ([i (in-list (mir-code-instrs c))])
    (define-values (_u d) (mir-instr-use-def i))
    (for ([x (in-list d)]) (when (mir-vreg? x) (hash-update! defs x add1 0)))
    (when (eq? (mir-instr-op i) 'li)
      (match (mir-instr-args i)
        [(list dst (m-imm n)) (when (m-vreg? dst) (hash-set! vals (m-vreg-v dst) n))]
        [_ (void)])))
  (for/hash ([(v n) (in-hash defs)] #:when (and (= n 1) (hash-has-key? vals v)))
    (values v (hash-ref vals v))))

;; ---------------------------------------------------------------------------
;; fresh 槽（asm temp 的 backup）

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

;; 返回 (values 新 layout fresh-id -> m-frame)。
;; value vreg 不需要新槽：它的 backup 是 BIR 帧槽。
(define (materialize-fresh-layout c)
  (define ids (fresh-slot-ids c))
  (define-values (layout* slots)
    (frame-layout-add-raw-slots (mir-code-layout c) (length ids)))
  (values layout*
          (for/hash ([id (in-list ids)] [s (in-list slots)])
            (values id (m-frame s)))))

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

;; 物化用的 scratch 池：先是“只为 spill 保留”的寄存器（分配器不会用，所以在
;; 每个指令处都闲置），再退回当前指令处空闲的分配寄存器。
(define scratch-pool (append spill-scratch-registers allocation-registers))

(define (materialize-mir c lv colors spilled)
  (define positions (mir-liveness-info-positions lv))
  (define live-before (mir-liveness-info-live-before lv))
  (define live-after (mir-liveness-info-live-after lv))
  (define pos-of (make-hasheq))
  (for ([p (in-vector positions)])
    (hash-set! pos-of (mir-position-instr p) (mir-position-idx p)))
  (define consts (materialize-vreg-consts c))
  (define-values (layout* fresh-map) (materialize-fresh-layout c))
  (define (spilled? v) (hash-has-key? spilled v))
  ;; 被 spill 的 vreg 的落点：value 是 BIR 帧槽，asm temp 是 fresh 槽
  ;; （fresh 槽已经在这里分配好，所以直接查表，不再留给 finalize）。
  (define (backup-operand v)
    (define b (vreg-backup! v))
    (if (m-fresh? b)
        (or (hash-ref fresh-map (m-fresh-id b) #f)
            (errorf "fresh slot ~a was not assigned" (m-fresh-id b)))
        b))
  ;; 该指令处已经被占用的寄存器：活值的颜色 + 指令里字面出现的 preg。
  ;; 插入的 scratch 必须避开它们（RA5）。
  (define (busy-set i pos)
    (define h (make-hash))
    (for ([live (in-list (list (vector-ref live-before pos) (vector-ref live-after pos)))])
      (for ([(v _) (in-hash live)])
        (when (mir-vreg? v)
          (define p (hash-ref colors v #f))
          (when p (hash-set! h p #t)))))
    (for ([p (in-list (operand-pregs (mir-instr-args i)))]) (hash-set! h p #t))
    h)

  ;; 为一条指令里被 spill 的操作数分配 scratch（每个 vreg 一个）。
  ;; scratch-pool 先是 spill 专用寄存器（分配器不用，所以每个指令处都闲置），
  ;; 再退回该指令处空闲的分配寄存器。
  (define (assign-scratches! vs busy i)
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

  ;; vreg -> 最终操作数；spilled 的在 scratch 表里。
  (define (resolve x scratch where)
    (cond
      [(m-vreg? x)
       (define v (m-vreg-v x))
       (define p (or (hash-ref colors v #f)
                     (hash-ref scratch v #f)
                     (errorf "vreg ~a has neither a colour nor a scratch (in ~a ~a)"
                             (mir-vreg-key v) where x)))
       (m-preg p)]
      [(m-fresh? x)
       (or (hash-ref fresh-map (m-fresh-id x) #f)
           (errorf "fresh slot ~a was not assigned" (m-fresh-id x)))]
      [(pair? x) (cons (resolve (car x) scratch where) (resolve (cdr x) scratch where))]
      [(vector? x) (for/vector ([y (in-vector x)]) (resolve y scratch where))]
      [(hash? x) (for/hash ([(k y) (in-hash x)]) (values k (resolve y scratch where)))]
      [else x]))

  ;; use/def 列表里同时有 mir-vreg 与 preg，只挑出被 spill 的 vreg。
  (define (spilled-vregs vs)
    (remove-duplicates (for/list ([v (in-list vs)] #:when (and (mir-vreg? v) (spilled? v))) v)))
  (define (ops->vregs os) (for/list ([o (in-list os)] #:when (m-vreg? o)) (m-vreg-v o)))

  ;; 普通指令：use 前 load，def 后 store。
  (define (normal i pos)
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define-values (u d) (mir-instr-use-def i))
    (define uses (spilled-vregs u))
    (define defs (spilled-vregs d))
    (define remat (filter (lambda (v) (hash-has-key? consts v)) uses))
    (define loads (filter (lambda (v) (not (hash-has-key? consts v))) uses))
    (define stores (filter (lambda (v) (not (hash-has-key? consts v))) defs))
    ;; `li` 定义了一个被 spill 的常量：所有 use 都会 remat，这条定义删掉。
    (define dropped?
      (and (eq? (mir-instr-op i) 'li)
           (match (mir-instr-args i)
             [(list dst _) (and (m-vreg? dst) (spilled? (m-vreg-v dst))
                                (hash-has-key? consts (m-vreg-v dst)))]
             [_ #f])))
    (define scratch
      (assign-scratches! (remove-duplicates (append loads remat stores))
                         (busy-set i pos) i))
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
                (struct-copy mir-instr i [args (resolve (mir-instr-args i) scratch (mir-instr-op i))]))
            post))

  ;; barrier 伪指令：着色了就变成普通 store/load；被 spill 就直接删掉
  ;; （值本来就在 backup 槽里）。
  (define (barrier i pos)
    (define v (m-vreg-v (car (mir-instr-args i))))
    (cond
      [(spilled? v) (values '() #f '())]
      [else
       (define p (or (hash-ref colors v #f)
                     (errorf "~a for vreg without a colour: ~a"
                             (mir-instr-op i) (mir-vreg-key v))))
       (define backup (resolve (cadr (mir-instr-args i)) (hash) (mir-instr-op i)))
       (define src (mir-instr-src i))
       (define origin (mir-instr-origin i))
       (define ty (m-type (or (mir-vreg-type v)
                              (errorf "~a vreg has no type: ~a"
                                      (mir-instr-op i) (mir-vreg-key v)))))
       (values '()
               (if (eq? (mir-instr-op i) 'save)
                   (mir-instr 'store (list ty backup (m-imm 0) (m-preg p)) src origin)
                   (mir-instr 'load (list ty (m-preg p) backup (m-imm 0)) src origin))
               '())]))

  ;; asm：raw datum 仍按名字，name->vreg 换成最终 preg。
  ;;
  ;; 只为本条 raw 指令真正读/写的 spilled vreg 分配 scratch（select 的
  ;; read/write 集来自指令 effects，是精确的）。别的名字即使属于 spilled vreg
  ;; 也不会出现在 datum 里，映射到哪个寄存器都无所谓——这里给 spill scratch 池
  ;; 的第一个，避免为一个用不到的名字白占一个 scratch。
  (define (asm i pos)
    (match-define (list raw name->vreg uses defs clobbers) (mir-instr-args i))
    (define used (spilled-vregs (append (ops->vregs uses) (ops->vregs defs))))
    (define scratch (assign-scratches! used (busy-set i pos) i))
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define (spilled-def? v) (memq v (spilled-vregs (ops->vregs defs))))
    (define pre
      (for/list ([v (in-list used)] #:when (memq v (spilled-vregs (ops->vregs uses))))
        (if (hash-has-key? consts v)
            (mir-instr 'li (list (m-preg (hash-ref scratch v)) (m-imm (hash-ref consts v)))
                       src origin)
            (mir-instr 'load (list (m-type (vreg-type! v))
                                   (m-preg (hash-ref scratch v))
                                   (backup-operand v) (m-imm 0))
                       src origin))))
    (define post
      (for/list ([v (in-list used)] #:when (spilled-def? v))
        (mir-instr 'store (list (m-type (vreg-type! v))
                                (backup-operand v) (m-imm 0)
                                (m-preg (hash-ref scratch v)))
                   src origin)))
    (define fallback (m-preg (car spill-scratch-registers)))
    (define (resolve-name x)
      (cond
        [(and (m-vreg? x) (hash-has-key? colors (m-vreg-v x)))
         (m-preg (hash-ref colors (m-vreg-v x)))]
        [(and (m-vreg? x) (hash-has-key? scratch (m-vreg-v x)))
         (m-preg (hash-ref scratch (m-vreg-v x)))]
        [else fallback]))
    (define name->preg
      (for/hash ([(name x) (in-hash name->vreg)]) (values name (resolve-name x))))
    (values pre
            (struct-copy mir-instr i
                         [args (list raw name->preg
                                     (resolve uses scratch 'asm)
                                     (resolve defs scratch 'asm)
                                     clobbers)])
            post))

  (define (each-instr i)
    (define pos (or (hash-ref pos-of i #f)
                    (errorf "materialize: instruction has no liveness position")))
    (case (mir-instr-op i)
      [(save restore) (barrier i pos)]
      [(asm) (asm i pos)]
      [else (normal i pos)]))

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
         ;; term 是块的出口，def 不可能在这里“之后”再落 store。
         (unless (null? post) (errorf "materialize: spilled def in block term"))
         (mir-block (mir-block-label b)
                    (append new-instrs pre)
                    t*
                    (mir-block-src b))])))

  (values (struct-copy mir-code c [layout layout*] [blocks blocks])
          (for/hash ([(v p) (in-hash colors)]) (values v p))))
