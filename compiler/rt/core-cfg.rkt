#lang racket/base

;; flow-core 的 CFG 分析（0011 §10.6）
;;
;; 输入：flow-code（已是基本块 + 终结指令）。
;; 提供：
;;   - successors / reachability / unreachable
;;   - 定值数据流（must analysis）
;;   - 所有路径返回 + return 值类型检查

(provide core-reachable
         core-unreachable
         core-successors
         core-check!)

(require racket/list
         racket/match
         "../common/api.rkt"
         "./model.rkt"
         "./flow.rkt")

(define (errorf fmt . args) (apply error 'rt-core-cfg fmt args))

;; ---------------------------------------------------------------------------
;; 图

(define (block-map code)
  (for/hash ([b (in-list (flow-code-blocks code))]) (values (f-block-id b) b)))

(define (block-order code)
  (map f-block-id (flow-code-blocks code)))

(define (successors code b)
  (define blocks (flow-code-blocks code))
  (define ids (block-order code))
  (define (next-id id)
    (define rest (memq id ids))
    (and rest (pair? (cdr rest)) (cadr rest)))
  (match (f-block-term b)
    [(f-jump id) (list id)]
    [(f-branch _ t e) (list t e)]
    [(f-return _) '()]
    [(f-trap _) '()]
    [(f-tailcall _ _ _) '()]
    [(f-fallthrough) (let ([n (next-id (f-block-id b))]) (if n (list n) '()))]
    [_ '()]))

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
  (define seen (make-hash))
  (define (walk id)
    (unless (hash-has-key? seen id)
      (hash-set! seen id #t)
      (define b (hash-ref by-id id #f))
      (when b (for ([s (in-list (successors code b))]) (walk s)))))
  (walk (flow-code-entry code))
  seen)

(define (core-unreachable code)
  (define reachable (core-reachable code))
  (for/list ([id (in-list (block-order code))] #:unless (hash-has-key? reachable id))
    id))

;; ---------------------------------------------------------------------------
;; 定值

(define (atom-uses a)
  (cond [(f-var? a) (list (f-var-key a))] [else '()]))

(define (simple-uses e)
  (cond
    [(f-call? e) (append* (map atom-uses (f-call-rands e)))]
    [(f-prim? e)
     ;; (& x) 只取地址，不读取 x 的存储值；未初始化变量也可以取址。
     (if (eq? (f-prim-prim e) '&)
         '()
         (append* (for/list ([r (f-prim-rands e)] #:unless (type? r)) (atom-uses r))))]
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
    [(f-lvar _ _) '()]
    [(f-lfield base _ _ _) (atom-uses base)]
    [(f-lindex base _ idx _) (append (atom-uses base) (atom-uses idx))]))

(define (lvalue-defs lv)
  (match lv
    [(f-lvar k _) (list k)]
    [_ '()]))

(define (stmt-uses s)
  (match s
    [(f-define _ _ init) (if init (atom-uses init) '())]
    [(f-set lv v) (append (lvalue-uses lv) (atom-uses v))]
    [(f-eval e _) (simple-uses e)]))

(define (stmt-defs s)
  (match s
    ;; 无 init 的 define 只分配槽，不构成定值；读取仍由 DA 报错。
    [(f-define k _ init) (if init (list k) '())]
    [(f-set lv _) (lvalue-defs lv)]
    [(f-eval e dst) (append (simple-defs e) (if dst (list (f-var-key dst)) '()))]))

(define (term-uses t)
  (match t
    [(f-branch c _ _) (atom-uses c)]
    [(f-return v) (if v (atom-uses v) '())]
    [(f-trap c) (atom-uses c)]
    [(f-tailcall _ _ rands) (append* (map atom-uses rands))]
    [_ '()]))

(define (local-keys code)
  (append
   (map cadr (flow-code-formals code))
   (append* (for/list ([b (in-list (flow-code-blocks code))])
              (for/list ([s (in-list (f-block-stmts b))]
                         #:when (f-define? s))
                (f-define-key s))))))

(define (mutable-copy h)
  (for/fold ([m (make-hash)]) ([(k v) (in-hash h)]) (hash-set! m k v) m))

(define (hash-intersect a b)
  (for/hash ([(k v) (in-hash a)] #:when (hash-has-key? b k)) (values k v)))

(define (hash-union a b)
  (for/fold ([h (mutable-copy a)]) ([(k v) (in-hash b)]) (hash-set! h k v) h))

(define (set->hash ks) (for/hash ([k (in-list ks)]) (values k #t)))

(define (block-defs b)
  (set->hash (append* (for/list ([s (in-list (f-block-stmts b))]) (stmt-defs s)))))

(define (check-uses! b cur locals uses phase)
  (for ([k (in-list uses)])
    ;; 非局部 key 是全局变量：定值由模块初始化顺序负责，不在函数内检查。
    (when (and (hash-has-key? locals k)
               (not (hash-has-key? cur k)))
      (errorf "~a: variable ~a may be used before it is initialized"
              phase (key-name k)))))

(define (core-da! code)
  (define by-id (block-map code))
  (define reachable (core-reachable code))
  (define locals (set->hash (local-keys code)))
  (define all locals)
  (define init (set->hash (map cadr (flow-code-formals code))))
  (define in (make-hash))
  (define out (make-hash))
  (for ([b (in-list (flow-code-blocks code))])
    (define id (f-block-id b))
    (hash-set! in id (if (= id (flow-code-entry code)) init all))
    (hash-set! out id (hash-union (hash-ref in id) (block-defs b))))
  (define preds (predecessors code))
  (let loop ([changed? #t])
    (when changed?
      (define now? #f)
      (for ([b (in-list (flow-code-blocks code))])
        (define id (f-block-id b))
        (unless (= id (flow-code-entry code))
          (define ps (filter (lambda (p) (hash-has-key? reachable p))
                             (hash-ref preds id '())))
          (define new-in
            (cond
              [(null? ps) all]
              [else (foldl hash-intersect all
                           (for/list ([p (in-list ps)]) (hash-ref out p)))]))
          (define new-out (hash-union new-in (block-defs b)))
          (unless (and (equal? new-in (hash-ref in id))
                       (equal? new-out (hash-ref out id)))
            (set! now? #t)
            (hash-set! in id new-in)
            (hash-set! out id new-out))))
      (loop now?)))
  ;; 顺序验证
  (for ([b (in-list (flow-code-blocks code))])
    (define id (f-block-id b))
    (when (hash-has-key? reachable id)
      (define cur (mutable-copy (hash-ref in id)))
      (for ([s (in-list (f-block-stmts b))])
        (check-uses! b cur locals (stmt-uses s) (format "block ~a" id))
        (for ([k (in-list (stmt-defs s))]) (hash-set! cur k #t)))
      (check-uses! b cur locals (term-uses (f-block-term b)) (format "block ~a" id)))))

;; ---------------------------------------------------------------------------
;; 所有路径返回 + return 类型

(define (type-name t) (type->string t))

(define (atom-type a)
  (cond [(f-var? a) (f-var-type a)] [(f-lit? a) (f-lit-type a)] [(f-unit? a) unit-type] [else #f]))

(define (core-return! code)
  (define ret (ivar-resolved (flow-code-ret code)))
  (define reachable (core-reachable code))
  ;; “不落空”检查：flow-core 的块都以 jump/branch/return/trap 结束；
  ;; 只有显式 fallthrough 才算落空。无限循环不视为落空。
  (for ([b (in-list (flow-code-blocks code))])
    (when (hash-has-key? reachable (f-block-id b))
      (when (f-fallthrough? (f-block-term b))
        (errorf "block ~a falls through without returning" (f-block-id b)))))
  ;; 可达 return 的值类型
  (for ([b (in-list (flow-code-blocks code))])
    (when (hash-has-key? reachable (f-block-id b))
      (match (f-block-term b)
        [(f-return v)
         (cond
           [(type-unit? ret)
            (when v (errorf "unit function returns a value"))]
           [else
            (unless v (errorf "non-unit function returns without a value"))
            (define vt (atom-type v))
            (unless (and vt (type-equal? (ivar-resolved vt) ret))
              (errorf "return type mismatch: expected ~a, got ~a"
                      (type-name ret) (if vt (type-name (ivar-resolved vt)) "?")))])]
        [_ (void)]))))

(define (core-check! code)
  (core-da! code)
  (core-return! code)
  code)
