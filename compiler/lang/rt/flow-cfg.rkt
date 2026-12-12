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
         racket/string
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
    [(f-tailcall _ _ _ _) '()]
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
      [(f-tailcall _ _ _ _) (void)]
      [term (errorf "block ~a: bad terminator ~a" (f-block-id b) term)]))
  (void))

;; ---------------------------------------------------------------------------
;; 定值

(define (whole-need k) (list 'whole k))
(define (field-need k fields) (append (list 'field k) fields))
(define (need-root n) (cadr n))
(define (need-kind n) (car n))
(define (need-fields n) (cddr n))

(define (resolved* t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

(define (local-type-map code)
  (define h (make-hash))
  (define allowed (set->hash (flow-code-locals code)))
  (for ([f (in-list (flow-code-formals code))])
    (match-define (list t k _) f)
    (hash-set! h k (resolved* t)))
  (for* ([b (in-list (flow-code-blocks code))]
         [s (in-list (f-block-stmts b))])
    (when (and (f-define? s)
               (hash-has-key? allowed (f-define-key s)))
      (hash-set! h (f-define-key s) (resolved* (f-define-type s)))))
  h)

(define (type-of-key lt k) (hash-ref lt k #f))

(define (field-type-at t fields)
  (for/fold ([t t]) ([fh (in-list fields)])
    (define f (and (type-struct? t) (struct-field t fh)))
    (unless f
      (errorf "definite assignment: unknown field ~a in ~a"
              (hname-display fh) (type->string t)))
    (cadr f)))

(define (path-initialized? cur k fields)
  (or (hash-has-key? cur (whole-need k))
      (for/or ([i (in-range 0 (add1 (length fields)))])
        (hash-has-key? cur (field-need k (take fields i))))))

(define (fully-initialized? cur k fields t)
  (or (path-initialized? cur k fields)
      (cond
        ;; Arrays are leaf storage: their elements are not tracked.
        [(type-array? t) #t]
        [(type-struct? t)
         (for/and ([f (in-list (struct-fields t))])
           (fully-initialized? cur k (append fields (list (car f))) (cadr f)))]
        [else #f])))

;; Address/field base: a root aggregate field write does not read the struct;
;; a pointer variable's value, however, must be initialized.
(define (base-uses lt base)
  (cond
    [(f-var? base)
     (define k (f-var-key base))
     (define t (type-of-key lt k))
     (cond
       [(and t (type-struct? t)) '()]
       [(and t (type-array? t)) '()]
       [(and t (or (type-addr? t) (type-typed-ptr? t) (type-lambda-ptr? t)))
        (list (whole-need k))]
       [else '()])]
    [(f-deref? base) (atom-uses lt (f-deref-ptr base))]
    [(or (f-lfield? base) (f-lindex? base) (f-lderef? base) (f-lvar? base))
     (place-uses lt base)]
    [else '()]))

(define (atom-uses lt a)
  (cond
    [(f-var? a) (list (whole-need (f-var-key a)))]
    [(f-deref? a) (atom-uses lt (f-deref-ptr a))]
    [(f-addr-of? a) (place-uses lt (f-addr-of-place a))]
    [else '()]))

(define (field-read-uses lt base struct fh)
  (cond
    [(f-var? base)
     (define k (f-var-key base))
     (define t (type-of-key lt k))
     (cond
       [(and t (type-struct? t)) (list (field-need k (list fh)))]
       [(and t (or (type-addr? t) (type-typed-ptr? t))) (list (whole-need k))]
       [else '()])]
    [else (base-uses lt base)]))

(define (index-read-uses lt base at idx)
  (append
   (cond
     [(f-var? base)
      (define k (f-var-key base))
      (define t (type-of-key lt k))
      (cond
        [(and t (type-array? t)) '()]
        [(and t (or (type-addr? t) (type-typed-ptr? t))) (list (whole-need k))]
        [else '()])]
     [else (base-uses lt base)])
   (atom-uses lt idx)))

(define (simple-uses lt e)
  (cond
    [(f-call? e) (append* (map (lambda (r) (atom-uses lt r)) (f-call-rands e)))]
    [(f-lambda-ptr? e) '()]
    [(f-prim? e)
     ;; (get-addr x) 只取地址，不读取 x 的存储值；未初始化变量也可以取址。
     (if (eq? (f-prim-prim e) 'get-addr)
         '()
         (append* (for/list ([r (f-prim-rands e)]
                            #:unless (or (type? r) (symbol? r)))
                    (atom-uses lt r))))]
    [(f-field? e) (field-read-uses lt (f-field-base e) (f-field-struct e) (f-field-field e))]
    [(f-index? e) (index-read-uses lt (f-index-base e) (f-index-array e) (f-index-idx e))]
    [(f-zero? e) '()]
    [(f-deref? e) (atom-uses lt (f-deref-ptr e))]
    [(f-addr-of? e) (place-uses lt (f-addr-of-place e))]
    [(f-asm? e)
     (append* (for/list ([b (f-asm-bind e)]
                         #:when (and (memq (cadr b) '(in inout)) (caddr b)))
                (list (whole-need (caddr b)))))]
    [else '()]))

(define (simple-defs e)
  (cond
    [(f-asm? e)
     (append* (for/list ([b (f-asm-bind e)]
                         #:when (and (memq (cadr b) '(out inout)) (caddr b)))
                (list (whole-need (caddr b)))))]
    [else '()]))

(define (place-or-atom-uses lt x)
  (cond
    [(atom? x) (atom-uses lt x)]
    [(or (f-lfield? x) (f-lindex? x) (f-lderef? x) (f-lvar? x))
     (place-uses lt x)]
    [else '()]))

(define (place-path lv)
  (match lv
    [(f-lvar k _ _) (values k '())]
    [(f-var k _ _) (values k '())]
    [(f-lfield base _ fh _)
     (define-values (k fs) (place-path base))
     (if k (values k (append fs (list fh))) (values #f '()))]
    [(f-lindex _ _ _ _) (values #f '())]
    [(f-lderef _ _ _) (values #f '())]
    [else (values #f '())]))

(define (lvalue-uses lt lv)
  (match lv
    [(f-lvar _ _ _) '()]
    [(f-lfield base _ _ _) (base-uses lt base)]
    [(f-lindex base _ idx _) (append (base-uses lt base) (atom-uses lt idx))]
    [(f-lderef ptr _ _) (atom-uses lt ptr)]))

;; Address-of does not read the designated storage, but evaluating a derived
;; place still needs its base pointer/index operands.
(define (place-uses lt p)
  (match p
    [(f-lvar _ _ _) '()]
    [(f-lfield base _ _ _) (base-uses lt base)]
    [(f-lindex base _ idx _) (append (base-uses lt base) (atom-uses lt idx))]
    [(f-lderef ptr _ _) (atom-uses lt ptr)]))

(define (lvalue-defs lv)
  (match lv
    [(f-lvar k _ _) (list (whole-need k))]
    [(f-lfield _ _ _ _)
     (define-values (k fs) (place-path lv))
     (if (and k (pair? fs)) (list (field-need k fs)) '())]
    [(f-lindex _ _ _ _) '()] ; arrays are leaf storage
    [(f-lderef _ _ _) '()]))

(define (stmt-uses lt s)
  (match s
    [(f-define _ _ init _) (if init (atom-uses lt init) '())]
    [(f-set lv v _) (append (lvalue-uses lt lv) (atom-uses lt v))]
    [(f-eval e _ _) (simple-uses lt e)]))

(define (stmt-defs s)
  (match s
    ;; 无 init 的 define 只分配槽，不构成定值；读取仍由 DA 报错。
    [(f-define k _ init _) (if init (list (whole-need k)) '())]
    [(f-set lv _ _) (lvalue-defs lv)]
    [(f-eval e dst _)
     (append (simple-defs e) (if dst (list (whole-need (f-var-key dst))) '()))]))

(define (term-uses lt t)
  (match t
    [(f-branch c _ _ _) (atom-uses lt c)]
    [(f-return v _) (if v (atom-uses lt v) '())]
    [(f-tailcall _ _ rands _) (append* (map (lambda (r) (atom-uses lt r)) rands))]
    [_ '()]))

(define (local-keys code) (flow-code-locals code))

(define (hash-intersect a b) (hash-keep-keys a b))

(define (block-defs b)
  (set->hash (append* (for/list ([s (in-list (f-block-stmts b))]) (stmt-defs s)))))

(define (check-need! cur lt n phase)
  (define k (need-root n))
  (define t (type-of-key lt k))
  (when t ; non-local key is global; module init order is handled elsewhere
    (define ok?
      (case (need-kind n)
        [(whole) (fully-initialized? cur k '() t)]
        [(field)
         (define fields (need-fields n))
         (define ft (field-type-at t fields))
         (or (type-array? ft)
             (path-initialized? cur k fields))]
        [else #t]))
    (unless ok?
      (errorf "~a: ~a may be used before it is initialized"
              phase
              (case (need-kind n)
                [(whole) (format "variable ~a" (key-name k))]
                [(field) (format "field ~a.~a" (key-name k)
                                 (string-join (map hname-display (need-fields n)) "."))]
                [else (key-name k)])))))

(define (check-uses! cur lt uses phase)
  (for ([n (in-list uses)]) (check-need! cur lt n phase)))

(define (core-da! code)
  (define blocks (flow-code-blocks code))
  (define reachable (core-reachable code))
  (define lt (local-type-map code))
  (define locals (set->hash (local-keys code)))
  (define all (set->hash (for/list ([k (in-list (local-keys code))]) (whole-need k))))
  (define init
    (set->hash (for/list ([f (in-list (flow-code-formals code))])
                 (whole-need (cadr f)))))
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
        (check-uses! cur lt (stmt-uses lt s) (format "block ~a" id))
        (for ([n (in-list (stmt-defs s))]) (hash-set! cur n #t)))
      (check-uses! cur lt (term-uses lt (f-block-term b)) (format "block ~a" id)))))

;; ---------------------------------------------------------------------------
;; 所有路径返回 + return / tailcall 类型

(define (atom-type a)
  (cond
    [(f-var? a) (f-var-type a)]
    [(f-lit? a) (f-lit-type a)]
    [(f-void? a) void-type]
    [(f-deref? a) (f-deref-type a)]
    [(f-addr-of? a) (f-addr-of-type a)]
    [else #f]))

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
