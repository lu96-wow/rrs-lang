#lang racket/base

;; MIR liveness：CFG 定点 + 逐指令 live-before/after + vreg ranges。
;;
;; MIR 是唯一分配前活跃性分析。
;; use/def 中同时允许 mir-vreg 与 preg；ranges 只对 vreg 生成。

(provide (struct-out mir-liveness-info)
         (struct-out mir-position)
         mir-instr-use-def
         mir-instr-clobbers
         mir-successors
         mir-vreg-constants
         mir-liveness
         mir-block-depths
         mir-live-ranges
         mir-live-at?
         mir-block-of-pos)

(require racket/list
         racket/match
         "../common/api.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-liveness fmt args))

(struct mir-position (idx block instr) #:transparent)

;; live-before/after : vector pos -> hash key -> #t
;; positions         : vector pos -> mir-position
;; block-start/end   : hash block label -> pos
(struct mir-liveness-info
  (live-in live-out live-before live-after positions block-start block-end)
  #:transparent)

;; 活跃集的键是 vreg/符号（都是身份），统一用 eq? 哈希。
(define (hash-of xs)
  (for/hasheq ([x (in-list xs)]) (values x #t)))

(define (operand-defs x)
  (cond
    [(m-vreg? x) (list (m-vreg-v x))]
    [(m-preg? x) (list (m-preg-p x))]
    [else '()]))

(define (operand-uses x)
  (cond
    [(m-vreg? x) (list (m-vreg-v x))]
    [(m-preg? x) (list (m-preg-p x))]
    [else '()]))

(define (args-ref args i)
  (and (< i (length args)) (list-ref args i)))

;; 返回 (values uses defs)。clobbers 单独由 mir-instr-clobbers 给出。
(define (mir-instr-use-def instr)
  (define op (mir-instr-op instr))
  (define args (mir-instr-args instr))
  (define (u xs) (append* (map operand-uses xs)))
  (define (d xs) (append* (map operand-defs xs)))
  (case op
    [(li)
     (values '() (d (list (args-ref args 0))))]
    [(mov)
     (values (u (list (args-ref args 1)))
             (d (list (args-ref args 0))))]
    [(binop cmp)
     (values (u (list (args-ref args 2) (args-ref args 3)))
             (d (list (args-ref args 1))))]
    [(norm)
     (values (u (list (args-ref args 1)))
             (d (list (args-ref args 0))))]
    [(lea)
     (values (u (list (args-ref args 1) (args-ref args 2)))
             (d (list (args-ref args 0))))]
    [(lea-frame)
     (values '() (d (list (args-ref args 0))))]
    [(load)
     (values (u (list (args-ref args 2) (args-ref args 3)))
             (d (list (args-ref args 1))))]
    [(store)
     (values (u (list (args-ref args 1) (args-ref args 2) (args-ref args 3)))
             '())]
    [(copy-bytes)
     (values (u (list (args-ref args 0) (args-ref args 1))) '())]
    [(zero-bytes)
     (values (u (list (args-ref args 0))) '())]
    [(label jump)
     (values '() '())]
    [(brz brnz)
     (values (u (list (args-ref args 0))) '())]
    [(ret)
     (values (u (list (args-ref args 0))) '())]
    [(call)
     ;; stage-1 macro: (dst type sym rands ret-id)
     (values (u (list-ref args 3))
             (d (list (args-ref args 0))))]
    [(call-jump)
     ;; (target) ; def a0，clobbers 全体 caller-save
     (values '() (list 'a0))]
    [(tailcall)
     (values (u (list-ref args 1)) '())]
    [(tailjump)
     (values '() '())]
    [(save)
     (values (u (list (args-ref args 0))) '())]
    [(restore)
     (values '() (d (list (args-ref args 0))))]
    [(safepoint)
     (values '() '())]
    [(asm)
     ;; (raw-one name->vreg uses defs clobbers)
     (values (append* (map operand-uses (list-ref args 2)))
             (append* (map operand-defs (list-ref args 3))))]
    [(asm-start)
     ;; (fixed-defs)
     (values '() (append* (map operand-defs (list-ref args 0))))]
    [(asm-end)
     ;; (end-live)
     (values (append* (map operand-uses (list-ref args 0))) '())]
    [else (errorf "unknown MIR op in use-def: ~a" op)]))

;; call / asm / safepoint 的 clobber 集合。RA 之前的 barrier 插入用它；
;; liveness 不用 clobber 当 def。
(define (mir-instr-clobbers instr)
  (case (mir-instr-op instr)
    [(call call-jump)
     machine-registers]
    [(tailcall tailjump)
     machine-registers]
    [(safepoint)
     machine-registers]
    [(asm)
     (list-ref (mir-instr-args instr) 4)]
    [else '()]))

;; vreg -> 立即数：函数内唯一 def 是 `li v, imm` 的 vreg。
;; 立即数落地（opt）与常量 remat（materialize）都要求 def 唯一。
(define (mir-vreg-constants c)
  (define defs (make-hash))
  (define vals (make-hash))
  (for ([i (in-list (mir-code-instrs c))])
    (define-values (_u d) (mir-instr-use-def i))
    (for ([x (in-list d)]) (when (mir-vreg? x) (hash-update! defs x add1 0)))
    (match (mir-instr-args i)
      [(list dst (m-imm n))
       (when (and (eq? (mir-instr-op i) 'li) (m-vreg? dst))
         (hash-set! vals (m-vreg-v dst) n))]
      [_ (void)]))
  (for/hash ([(v n) (in-hash defs)] #:when (and (= n 1) (hash-has-key? vals v)))
    (values v (hash-ref vals v))))

(define (mir-block-instrs+term b)
  (append (mir-block-instrs b)
          (if (mir-block-term b) (list (mir-block-term b)) '())))

(define (next-block-label c label)
  (define bs (mir-code-blocks c))
  (let loop ([xs bs])
    (cond
      [(null? xs) #f]
      [(eq? (mir-block-label (car xs)) label)
       (and (pair? (cdr xs)) (mir-block-label (cadr xs)))]
      [else (loop (cdr xs))])))

(define (mir-successors c b)
  (define t (mir-block-term b))
  (define next (next-block-label c (mir-block-label b)))
  (cond
    [(not t) (if next (list next) '())]
    [(eq? (mir-instr-op t) 'jump) (list (m-label-id (car (mir-instr-args t))))]
    [(memq (mir-instr-op t) '(brz brnz))
     (append (list (m-label-id (list-ref (mir-instr-args t) 1)))
             (if next (list next) '()))]
    [(eq? (mir-instr-op t) 'ret) '()]
    [(memq (mir-instr-op t) '(tailcall tailjump)) '()]
    [else '()]))

;; 一个块的 use/def：
;;   def = 块内被定义的键；
;;   use = 块内被读、且**在该读之前**块内没有定义过的键（upward exposed）。
;; 正向单遍：扫描到指令 i 时，d 恰好是“i 之前的定义”，所以
;; `uses - d` 就是必须从块外带进来的值。原地 hash-set! 累积，
;; 不要每指令 hash-union（那会把 def 集合拷贝成 O(n²)）。
(define (block-use-def b)
  (define u (make-hasheq))
  (define d (make-hasheq))
  (for ([i (in-list (mir-block-instrs+term b))])
    (define-values (ui di) (mir-instr-use-def i))
    (for ([x (in-list ui)]) (unless (hash-has-key? d x) (hash-set! u x #t)))
    (for ([x (in-list di)]) (hash-set! d x #t)))
  (values u d))

(define (mir-liveness c)
  (define blocks (mir-code-blocks c))
  (define by-label (for/hash ([b (in-list blocks)]) (values (mir-block-label b) b)))
  (define live-in (make-hasheq))
  (define live-out (make-hasheq))
  (for ([b (in-list blocks)])
    (hash-set! live-in (mir-block-label b) (make-hasheq))
    (hash-set! live-out (mir-block-label b) (make-hasheq)))
  (define (succ-union b)
    (for/fold ([h (make-hasheq)]) ([s (in-list (mir-successors c b))])
      (hash-union! h (hash-ref live-in s (make-hasheq)))))
  (define (step!)
    (define changed? #f)
    (for ([b (in-list blocks)])
      (define id (mir-block-label b))
      (define out (succ-union b))
      (define-values (u d) (block-use-def b))
      (define in0 (hash-union u (hash-minus out d)))
      (unless (and (equal? out (hash-ref live-out id))
                   (equal? in0 (hash-ref live-in id)))
        (set! changed? #t)
        (hash-set! live-out id out)
        (hash-set! live-in id in0)))
    changed?)
  (let loop () (when (step!) (loop)))

  ;; 扁平位置：block 顺序 × instr/term 顺序。
  (define positions '())
  (define block-start (make-hash))
  (define block-end (make-hash))
  (define next-pos 0)
  (for ([b (in-list blocks)])
    (hash-set! block-start (mir-block-label b) next-pos)
    (for ([i (in-list (mir-block-instrs+term b))])
      (set! positions (cons (mir-position next-pos (mir-block-label b) i) positions))
      (set! next-pos (add1 next-pos)))
    (hash-set! block-end (mir-block-label b) next-pos))
  (define positions-vec (list->vector (reverse positions)))
  (define before (make-vector next-pos))
  (define after (make-vector next-pos))
  ;; instr -> 位置索引。反扫时逐指令查位置；用 eq? 哈希，避免每指令扫
  ;; 一遍 positions（那是 O(P²)，大函数上会盖住分配本身）。
  (define pos-of (make-hasheq))
  (for ([p (in-vector positions-vec)])
    (hash-set! pos-of (mir-position-instr p) (mir-position-idx p)))

  (for ([b (in-list blocks)])
    (define live (hash-ref live-out (mir-block-label b)))
    (for ([i (in-list (reverse (mir-block-instrs+term b)))])
      (define pos (or (hash-ref pos-of i #f)
                      (errorf "missing position for MIR instr")))
      (vector-set! after pos live)
      (define-values (u d) (mir-instr-use-def i))
      ;; before = (after − defs) ∪ uses。只拷贝一次再原地改，而不是
      ;; hash-minus + hash-union 各造一个新表（大活集上那是两倍开销）。
      (set! live (hash-copy live))
      (for ([x (in-list d)]) (hash-remove! live x))
      (for ([x (in-list u)]) (hash-set! live x #t))
      (vector-set! before pos live)))

  (mir-liveness-info live-in live-out before after positions-vec block-start block-end))

;; ---------------------------------------------------------------------------
;; 循环深度（代价模型用）
;;
;; 判据与 Chez 的 np-compute-loop-depth! 一致：从 entry 做 DFS，遇到“目标还在
;; 递归栈上”的边就是回边，回边目标即循环头；然后反向可达求出自然循环体。
;; depth(b) = 包含 b 的自然循环个数。只用于给引用加权，不做别的优化，所以
;; 用自然循环（而不是完整支配关系）已经够准，且对结构化 CFG 与支配分析等价。

(define (mir-block-depths c)
  (define blocks (mir-code-blocks c))
  (define entry (mir-code-entry c))
  ;; 1. DFS 找回边：目标还在递归栈上 => 回边，目标是循环头。
  (define state (make-hash))            ; label -> 'on-stack | 'done
  (define back-edges '())
  (define (dfs label)
    (hash-set! state label 'on-stack)
    (for ([s (in-list (mir-successors c (block-by-label c label)))])
      (case (hash-ref state s 'new)
        [(on-stack) (set! back-edges (cons (cons label s) back-edges))]
        [(done) (void)]
        [else (dfs s)]))
    (hash-set! state label 'done))
  (when (block-by-label c entry) (dfs entry))
  ;; 2. 自然循环体：{header} ∪ 从回边源出发、不经过 header 反向可达的块。
  (define predecessors
    (for/fold ([h (make-hash)]) ([b (in-list blocks)])
      (for ([s (in-list (mir-successors c b))])
        (hash-update! h s (lambda (xs) (cons (mir-block-label b) xs)) '()))
      h))
  (define count (for/hash ([b (in-list blocks)]) (values (mir-block-label b) 0)))
  (define count+ (hash-copy count))   ; count 是 immutable，累加用可变副本
  (for ([be (in-list (reverse back-edges))])
    (define header (cdr be))
    (define body (make-hash))
    (hash-set! body (car be) #t)
    (hash-set! body header #t)
    (let walk ([l (car be)])
      (unless (hash-has-key? body l)
        (hash-set! body l #t)
        (for ([p (in-list (hash-ref predecessors l '()))])
          (walk p))))
    (for ([l (in-hash-keys body)])
      (hash-update! count+ l add1 0)))
  count+)

;; ---------------------------------------------------------------------------
;; ranges

(define (mir-live-at? key pos lv)
  (define p (vector-ref (mir-liveness-info-positions lv) pos))
  (define instr (mir-position-instr p))
  (or (hash-has-key? (vector-ref (mir-liveness-info-live-before lv) pos) key)
      (hash-has-key? (vector-ref (mir-liveness-info-live-after lv) pos) key)
      (let-values ([(u d) (mir-instr-use-def instr)])
        (or (memq key u) (memq key d)))))

(define (mir-block-of-pos lv pos)
  (mir-position-block (vector-ref (mir-liveness-info-positions lv) pos)))

;; 位置 p 上"活"的 vreg：live-before ∪ live-after ∪ defs。
;; use 一定在 live-before 里；只有"定义后立即死"的 def 两边都不在。
(define (live-at-set lv pos)
  (define s (hash-union (vector-ref (mir-liveness-info-live-before lv) pos)
                        (vector-ref (mir-liveness-info-live-after lv) pos)))
  (define-values (_u d) (mir-instr-use-def (mir-position-instr (vector-ref (mir-liveness-info-positions lv) pos))))
  (for ([v (in-list d)]) (when (mir-vreg? v) (hash-set! s v #t)))
  s)

(define (block-by-label c label)
  (for/first ([b (in-list (mir-code-blocks c))]
              #:when (eq? (mir-block-label b) label))
    b))

;; 两段相邻且"布局上相连 + 有 CFG 边"时才合并。位置是扁平的，所以布局
;; 相邻的块边界上 end+1 == start 自动成立。
(define (join-ranges? c a b)
  (and (not (eq? (car a) (car b)))
       (= (add1 (cdr (cdr a))) (car (cdr b)))
       (eq? (next-block-label c (car a)) (car b))
       (let ([prev (block-by-label c (car a))])
         (and prev (memq (car b) (mir-successors c prev))))))

;; ranges : 按块顺序排列的 (block . (start . end))；相邻的可合并段合并。
(define (merge-ranges c ranges)
  (cond
    [(null? ranges) '()]
    [else
     (define-values (merged rest)
       (let loop ([cur (car ranges)] [rest (cdr ranges)])
         (cond
           [(and (pair? rest) (join-ranges? c cur (car rest)))
            (loop (cons (car cur) (cons (car (cdr cur)) (cdr (cdr (car rest)))))
                  (cdr rest))]
           [else (values cur rest)])))
     (cons merged (merge-ranges c rest))]))

;; vreg -> (listof (cons start end))，位置号是全局扁平的。
;;
;; 单遍扫描位置：每个位置把 live-at 里的 vreg 追加到它自己的最后一段，
;; 不连续就开新段。复杂度 O(P × 同时活跃数)，不再对每个 vreg 扫全部位置。
(define (mir-live-ranges c lv)
  (define positions (mir-liveness-info-positions lv))
  (define acc (make-hasheq))      ; vreg -> 反向累积的 (block . (start . end))
  (define (add! v b pos)
    (define rs (hash-ref acc v '()))
    (cond
      [(and (pair? rs)
            (eq? (car (car rs)) b)
            (= pos (add1 (cdr (cdr (car rs))))))
       (hash-set! acc v (cons (cons b (cons (car (cdr (car rs))) pos)) (cdr rs)))]
      [else (hash-set! acc v (cons (cons b (cons pos pos)) rs))]))
  ;; 直接遍历 live-before / live-after / defs，不先构造 live-at 集合：
  ;; 大活集上那是一次多余的全表拷贝（400 个元素 × 每条指令）。
  (for ([p (in-vector positions)])
    (define idx (mir-position-idx p))
    (define b (mir-position-block p))
    (for ([live (in-list (list (vector-ref (mir-liveness-info-live-before lv) idx)
                               (vector-ref (mir-liveness-info-live-after lv) idx)))])
      (for ([v (in-hash-keys live)])
        (when (mir-vreg? v) (add! v b idx))))
    (define-values (_u d) (mir-instr-use-def (mir-position-instr p)))
    (for ([v (in-list d)]) (when (mir-vreg? v) (add! v b idx))))
  ;; 对外只暴露 (start . end)：块信息只在合并“布局相邻 + CFG 边”时用，
  ;; 位置号是全局扁平的，丢掉块不影响任何消费者。
  (for/hash ([(v rs) (in-hash acc)])
    (values v (for/list ([r (in-list (merge-ranges c (reverse rs)))]) (cdr r)))))
