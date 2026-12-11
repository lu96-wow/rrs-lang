#lang racket/base
(require "../../types/api.rkt")

;; flow-core 的 CFG 分析（0011 §10.6）
;;
;; 输入：flow-code（已是基本块 + 终结指令）。
;; 提供：
;;   - 结构校验（块 id / 目标 / branch-then fallthrough）
;;   - successors / reachability / unreachable
;;   - 定值数据流（must analysis）
;;   - 所有路径返回 + return / tailcall 类型检查

(provide core-reachable
         core-unreachable
         core-successors
         core-prune-unreachable
         core-check!)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "core-expr.rkt"
         "flow-core.rkt")

(define (errorf fmt . args) (apply error 'rt-core-cfg fmt args))

;; ---------------------------------------------------------------------------
;; 图

(define (block-map code)
  (for/hash ([b (in-list (flow-code-blocks code))]) (values (f-block-id b) b)))

(define (block-order code)
  (map f-block-id (flow-code-blocks code)))

;; 块顺序是 CFG 的一部分：branch 的 then 必须紧接在本块之后，
;; 这样 BIR 才能用 fallthrough 表示 then。
(define (next-block-ids code)
  (append (map f-block-id (cdr (flow-code-blocks code))) (list #f)))

(define (successors code b)
  (define ids (block-order code))
  (define (next-id id)
    (define rest (memq id ids))
    (and rest (pair? (cdr rest)) (cadr rest)))
  (match (f-block-term b)
    [(f-jump id _) (list id)]
    [(f-branch _ t e _) (list t e)]
    [(f-return _ _) '()]
    [(f-trap _ _) '()]
    [(f-tailcall _ _ _ _) '()]
    [(f-tailcall-ptr _ _ _ _) '()]
    [_ (errorf "block ~a: bad terminator ~a"
               (f-block-id b) (f-block-term b))]))

(define (core-successors code b) (successors code b))

(define (predecessors code)
  (define preds (make-hash))
  (for ([b (in-list (flow-code-blocks code))])
    (hash-set! preds (f-block-id b) '()))
  (for ([b (in-list (flow-code-blocks code))])
    (for ([s (in-list (successors code b))])
      (hash-set! preds s (cons (f-block-id b) (hash-ref preds s '())))))
  preds)

(define (core-reachable code)
  (define by-id (block-map code))
  (graph-reachable (flow-code-entry code)
                   (lambda (id)
                     (define b (hash-ref by-id id #f))
                     (if b (successors code b) '()))))

(define (core-unreachable code)
  (graph-unreachable (block-order code) (core-reachable code)))

;; 0011 Q9：不可达块保留语义分析，但不进入 lower/BIR。
;; 裁剪只删除不可达块；可达块的相对顺序不变，因此 branch 的 then 仍紧跟在
;; branch 块之后（可达分支的 then 必然是原序列中的下一个块）。
(define (core-prune-unreachable code)
  (core-check-structure! code)
  (define reachable (core-reachable code))
  (define blocks
    (for/list ([b (in-list (flow-code-blocks code))]
               #:when (hash-has-key? reachable (f-block-id b)))
      b))
  (define pruned (struct-copy flow-code code [blocks blocks]))
  ;; 裁剪后仍须满足 branch-then fallthrough。
  (core-check-structure! pruned)
  pruned)

;; ---------------------------------------------------------------------------
;; 结构校验

(define (duplicate? xs)
  (define seen (make-hash))
  (for/or ([x (in-list xs)])
    (if (hash-has-key? seen x)
        #t
        (begin (hash-set! seen x #t) #f))))

(define (check-target! ids target b)
  (unless (hash-has-key? ids target)
    (errorf "block ~a branches to missing label ~a" (f-block-id b) target)))

(define (core-check-structure! code)
  (define blocks (flow-code-blocks code))
  (unless (pair? blocks)
    (errorf "flow code has no blocks"))
  (define order (block-order code))
  (define ids (set->hash order))
  (when (duplicate? order)
    (errorf "duplicate flow block label"))
  (unless (hash-has-key? ids (flow-code-entry code))
    (errorf "flow entry block ~a does not exist" (flow-code-entry code)))
  (for ([b (in-list blocks)]
        [next (in-list (next-block-ids code))])
    (match (f-block-term b)
      [(f-jump id _) (check-target! ids id b)]
      [(f-branch _ then else _)
       (check-target! ids then b)
       (check-target! ids else b)
       ;; BIR 用 fallthrough 表示 then；flow 必须保持这个物理顺序。
       (unless (equal? then next)
         (errorf "block ~a: branch then block ~a is not the fallthrough block ~a"
                 (f-block-id b) then next))]
      [(f-return _ _) (void)]
      [(f-trap _ _) (void)]
      [(f-tailcall _ _ _ _) (void)]
      [(f-tailcall-ptr _ _ _ _) (void)]
      [term (errorf "block ~a: bad terminator ~a" (f-block-id b) term)]))
  (void))

;; ---------------------------------------------------------------------------
;; 定值

(define (atom-uses a)
  (cond [(f-var? a) (list (f-var-key a))] [else '()]))

(define (simple-uses e)
  (cond
    [(f-call? e) (append* (map atom-uses (f-call-rands e)))]
    [(f-lambda-ptr? e) '()]
    [(f-call-ptr? e) (append (atom-uses (f-call-ptr-target e))
                             (append* (map atom-uses (f-call-ptr-rands e))))]
    [(f-prim? e)
     ;; (get-addr x) 只取地址，不读取 x 的存储值；未初始化变量也可以取址。
     (if (eq? (f-prim-prim e) 'get-addr)
         '()
         (append* (for/list ([r (f-prim-rands e)]
                            #:unless (or (type? r) (symbol? r)))
                    (atom-uses r))))]
    [(f-field? e) (atom-uses (f-field-base e))]
    [(f-index? e) (append (atom-uses (f-index-base e)) (atom-uses (f-index-idx e)))]
    [(f-asm? e)
     (append* (for/list ([b (f-asm-bind e)]
                         #:when (and (memq (cadr b) '(in inout)) (caddr b)))
                (list (caddr b))))]
    [else '()]))

(define (simple-defs e)
  (cond
    [(f-asm? e)
     (append* (for/list ([b (f-asm-bind e)]
                         #:when (and (memq (cadr b) '(out inout)) (caddr b)))
                (list (caddr b))))]
    [else '()]))

(define (lvalue-uses lv)
  (match lv
    [(f-lvar _ _ _) '()]
    [(f-lfield base _ _ _) (atom-uses base)]
    [(f-lindex base _ idx _) (append (atom-uses base) (atom-uses idx))]))

(define (lvalue-defs lv)
  (match lv
    [(f-lvar k _ _) (list k)]
    [_ '()]))

(define (stmt-uses s)
  (match s
    [(f-define _ _ init _) (if init (atom-uses init) '())]
    [(f-set lv v _) (append (lvalue-uses lv) (atom-uses v))]
    [(f-eval e _ _) (simple-uses e)]))

(define (stmt-defs s)
  (match s
    ;; 无 init 的 define 只分配槽，不构成定值；读取仍由 DA 报错。
    [(f-define k _ init _) (if init (list k) '())]
    [(f-set lv _ _) (lvalue-defs lv)]
    [(f-eval e dst _) (append (simple-defs e) (if dst (list (f-var-key dst)) '()))]))

(define (term-uses t)
  (match t
    [(f-branch c _ _ _) (atom-uses c)]
    [(f-return v _) (if v (atom-uses v) '())]
    [(f-trap c _) (atom-uses c)]
    [(f-tailcall _ _ rands _) (append* (map atom-uses rands))]
    [(f-tailcall-ptr _ target rands _) (append (atom-uses target)
                                             (append* (map atom-uses rands)))]
    [_ '()]))

(define (local-keys code) (flow-code-locals code))

(define (hash-intersect a b) (hash-keep-keys a b))

(define (block-defs b)
  (set->hash (append* (for/list ([s (in-list (f-block-stmts b))]) (stmt-defs s)))))

(define (check-uses! cur locals uses phase)
  (for ([k (in-list uses)])
    ;; 非局部 key 是全局变量：定值由模块初始化顺序负责，不在函数内检查。
    (when (and (hash-has-key? locals k)
               (not (hash-has-key? cur k)))
      (errorf "~a: variable ~a may be used before it is initialized"
              phase (key-name k)))))

(define (core-da! code)
  (define blocks (flow-code-blocks code))
  (define reachable (core-reachable code))
  (define locals (set->hash (local-keys code)))
  (define all locals)
  (define init (set->hash (map cadr (flow-code-formals code))))
  (define defs
    (for/hash ([b (in-list blocks)])
      (values (f-block-id b) (block-defs b))))
  (define in (make-hash))
  (define out (make-hash))
  (for ([b (in-list blocks)])
    (define id (f-block-id b))
    (hash-set! in id (if (= id (flow-code-entry code)) init all))
    (hash-set! out id (hash-union (hash-ref in id) (hash-ref defs id))))
  (define preds (predecessors code))
  (let loop ([changed? #t])
    (when changed?
      (define now? #f)
      (for ([b (in-list blocks)])
        (define id (f-block-id b))
        (unless (= id (flow-code-entry code))
          (define ps (filter (lambda (p) (hash-has-key? reachable p))
                             (hash-ref preds id '())))
          (define new-in
            (cond
              [(null? ps) all]
              [else (foldl hash-intersect all
                           (for/list ([p (in-list ps)]) (hash-ref out p)))]))
          (define new-out (hash-union new-in (hash-ref defs id)))
          (unless (and (equal? new-in (hash-ref in id))
                       (equal? new-out (hash-ref out id)))
            (set! now? #t)
            (hash-set! in id new-in)
            (hash-set! out id new-out))))
      (loop now?)))
  ;; 顺序验证
  (for ([b (in-list blocks)])
    (define id (f-block-id b))
    (when (hash-has-key? reachable id)
      (define cur (hash-copy* (hash-ref in id)))
      (for ([s (in-list (f-block-stmts b))])
        (check-uses! cur locals (stmt-uses s) (format "block ~a" id))
        (for ([k (in-list (stmt-defs s))]) (hash-set! cur k #t)))
      (check-uses! cur locals (term-uses (f-block-term b)) (format "block ~a" id)))))

;; ---------------------------------------------------------------------------
;; 所有路径返回 + return / tailcall 类型

(define (atom-type a)
  (cond [(f-var? a) (f-var-type a)] [(f-lit? a) (f-lit-type a)] [(f-void? a) void-type] [else #f]))

(define (core-return! code)
  (define ret (ivar-resolved (flow-code-ret code)))
  (define reachable (core-reachable code))
  (for ([b (in-list (flow-code-blocks code))])
    (when (hash-has-key? reachable (f-block-id b))
      (match (f-block-term b)
        [(f-return v _)
         (cond
           [(type-void? ret)
            (when v (errorf "void function returns a value"))]
           [else
            (unless v (errorf "non-void function returns without a value"))
            (define vt (atom-type v))
            (unless (and vt
                         (check-core-equal? (type->check-core (ivar-resolved vt))
                                       (type->check-core ret)))
              (errorf "return type mismatch: expected ~a, got ~a"
                      (type->string ret)
                      (if vt (type->string (ivar-resolved vt)) "?")))])]
        [(f-tailcall t _ _ _)
         (check-tailcall-type! ret t)]
        [(f-tailcall-ptr t _ _ _)
         (check-tailcall-type! ret t)]
        [_ (void)]))))

(define (check-tailcall-type! ret t)
  (define rt (ivar-resolved t))
  ;; void 函数的尾表达式值被丢弃；其余情况 tailcall 类型必须是返回类型（never 可吸收）。
  (unless (or (type-void? ret)
              (type-never? rt)
              (check-core-equal? (type->check-core rt) (type->check-core ret)))
    (errorf "tailcall return type mismatch: expected ~a, got ~a"
            (type->string ret) (type->string rt))))

(define (core-check! code)
  (core-check-structure! code)
  (core-da! code)
  (core-return! code)
  code)
