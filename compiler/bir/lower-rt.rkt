#lang racket/base

;; rt core-expr → BIR（08 §6）
;;
;; 槽与帧布局在这里定稿（08 §4）：
;;   - formals：参数槽（顺序即 C8）
;;   - 块内 define-var：按首次定义序进 raw/value 区
;;   - 表达式结果：临时槽（v1 不复用，13 §8 P8）
;;
;; 约定：`lower-expr` 返回 (values instrs slot)；语句用 `lower-stmt`。

(provide lower-module
         lower-program)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../rt/api.rkt"
         "../common/api.rkt")

(define (errorf fmt . args) (apply error 'rt-lower fmt args))

;; ---------------------------------------------------------------------------
;; 状态

(struct lctx (path layout keys globals funs labels) #:transparent)

(define (resolved t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

;; unit/never 不占语义存储；给它们一个 8 字节临时槽，让 IR 形状统一（值被忽略）
(define (temp! ctx t name)
  (define t* (let ([r (resolved t)]) (if (or (type-unit? r) (type-never? r)) (int-type-by-name 's64) r)))
  (layout-add-temp! (lctx-layout ctx) t* name))

(define (new-label! ctx)
  (define b (lctx-labels ctx))
  (begin0 (unbox b) (set-box! b (add1 (unbox b)))))

(define (chain path name) (append path (list name)))

;; ---------------------------------------------------------------------------
;; 入口

(define (lower-module m) (lower-program (list m) (rt-module-path m)))

;; 多模块：先建全程序的 key -> label 表，再逐模块 lower（别名导入指向提供者的 key）
(define (lower-program modules [path #f] #:pinned [pinned (hash)])
  (define globals (make-hash))
  (define funs (make-hash))
  (define gdefs '())
  (for ([m (in-list modules)])
    (define p (rt-module-path m))
    (for ([d (rt-module-defs m)])
      (cond
        [(define-var-expr? d)
         (define k (define-var-expr-key d))
         (cond
           ;; layout-bind：存储固定在布局地址，不进 data/bss
           [(hash-ref pinned k #f)
            => (lambda (sym) (hash-set! globals k (cons 'image sym)))]
           [else
            (define l (chain p (key-name k)))
            (hash-set! globals k (cons 'label l))
            (set! gdefs (append gdefs (list (bir-global l (define-var-expr-type d)
                                                           (global-init (define-var-expr-init d))))))])]
        [(define-fun-expr? d)
         (hash-set! funs (define-fun-expr-key d) (chain p (key-name (define-fun-expr-key d))))])))
  (define codes
    (append*
     (for/list ([m (in-list modules)])
       (for/list ([d (rt-module-defs m)] #:when (define-fun-expr? d))
         (lower-code m d globals funs)))))
  (bir-module (or path (and (pair? modules) (rt-module-path (car modules))) '(program))
              gdefs codes))

(define (global-init init)
  (cond
    [(not init) #f]
    [(literal-expr? init)
     (define d (literal-expr-datum init))
     (cond [(integer? d) d] [(boolean? d) (if d 1 0)] [else #f])]
    [else (errorf "module-level initializer must be a literal")]))

(define (lower-code m d globals funs)
  (define ctx (lctx (rt-module-path m) (make-builder) (make-hash) globals funs (box 0)))
  (define params
    (for/list ([f (define-fun-expr-formals d)])
      (match-define (list t k n) f)
      (define s (layout-add-param! (lctx-layout ctx) k t (key-name k)))
      (hash-set! (lctx-keys ctx) k s)
      s))
  ;; 0011 §10.1：lower 消费 flow-core/core CFG，而不是重新遍历 core-expr。
  (define fc (flow-function d))
  ;; flow block id 与 call 返回 label 共用一个计数器：先把计数器推到 flow id 之后。
  (define max-id (apply max 0 (map f-block-id (flow-code-blocks fc))))
  (set-box! (lctx-labels ctx) (add1 max-id))
  (define blocks (lower-flow-code ctx fc))
  (bir-code (chain (rt-module-path m) (key-name (define-fun-expr-key d)))
            (define-fun-expr-key d) params
            (layout-finish! (lctx-layout ctx))
            (flow-code-entry fc)
            blocks
            #f))

;; ---------------------------------------------------------------------------
;; flow-core lowering

(define (slot-for-key! ctx key type name)
  (or (hash-ref (lctx-keys ctx) key #f)
      (let ([s (layout-add-slot! (lctx-layout ctx) key (resolved type) name #f)])
        (hash-set! (lctx-keys ctx) key s)
        s)))

(define (atom->slot ctx a name)
  (cond
    [(f-var? a)
     (define k (f-var-key a))
     (cond
       [(hash-ref (lctx-keys ctx) k #f) => (lambda (s) (values '() s))]
       [(hash-ref (lctx-globals ctx) k #f)
        => (lambda (g)
             (lower-expr ctx (var-ref-expr (f-var-type a) k)))]
       [else (errorf "flow: unbound local ~a" (key-name k))])]
    [(f-lit? a)
     (lower-expr ctx (literal-expr (f-lit-type a) (f-lit-datum a)))]
    [(f-unit? a) (values '() (temp! ctx unit-type "unit"))]
    [else (errorf "flow: bad atom ~a" a)]))

(define (atom->core a)
  (cond
    [(f-var? a) (var-ref-expr (f-var-type a) (f-var-key a))]
    [(f-lit? a) (literal-expr (f-lit-type a) (f-lit-datum a))]
    [(f-unit? a) (unit-expr unit-type)]
    [else (errorf "flow: bad atom ~a" a)]))

(define (simple->core e)
  (cond
    [(f-call? e)
     (call-expr (f-call-type e) (f-call-target e)
                (map atom->core (f-call-rands e)))]
    [(f-prim? e)
     (prim-app-expr (f-prim-type e) (f-prim-prim e)
                    (for/list ([r (f-prim-rands e)])
                      (cond [(type? r) r] [(symbol? r) r] [else (atom->core r)])))]
    [(f-field? e)
     (field-ref-expr (f-field-type e) (atom->core (f-field-base e))
                     (f-field-struct e) (f-field-field e) (f-field-addr? e))]
    [(f-index? e)
     (index-ref-expr (f-index-type e) (atom->core (f-index-base e))
                     (f-index-array e) (atom->core (f-index-idx e))
                     (f-index-addr? e))]
    [(f-asm? e)
     (asm-expr (f-asm-type e) (f-asm-bind e) (f-asm-effects e) (f-asm-instrs e))]
    [else (errorf "flow: bad simple expr ~a" e)]))

(define (lower-flow-code ctx fc)
  (for/list ([b (in-list (flow-code-blocks fc))])
    (lower-fblock ctx b)))

(define (lower-fblock ctx b)
  (define stmt-is (append* (for/list ([s (in-list (f-block-stmts b))]) (lower-fstmt ctx s))))
  (define-values (term-is term) (lower-fterm ctx (f-block-term b)))
  (bir-block (f-block-id b) (append stmt-is term-is) term))

(define (lower-fstmt ctx s)
  (match s
    [(f-define k t init)
     (define slot (slot-for-key! ctx k t (key-name k)))
     (if init
         (let-values ([(is v) (atom->slot ctx init "init")])
           (append is (list (i-mov slot v))))
         '())]
    [(f-set lv v)
     (let-values ([(vis vs) (atom->slot ctx v "set")])
       (append vis (lower-fset ctx lv vs)))]
    [(f-eval e dst)
     (let-values ([(is v) (lower-expr ctx (simple->core e))])
       (if dst
           (let ([slot (slot-for-key! ctx (f-var-key dst) (f-var-type dst) (key-name (f-var-key dst)))])
             (append is (list (i-mov slot v))))
           is))]))

(define (lower-fset ctx lv value)
  (match lv
    [(f-lvar k t)
     (cond
       [(hash-ref (lctx-keys ctx) k #f) => (lambda (s) (list (i-mov s value)))]
       [(hash-ref (lctx-globals ctx) k #f)
        => (lambda (g)
             (case (car g)
               [(label) (list (i-global-set (cdr g) value))]
               [(image)
                (define a (temp! ctx ptr-type "pinned"))
                (list (i-const a (cons 'image (cdr g))) (i-store (resolved t) a 0 value))]))]
       [else (errorf "flow: assign to unknown local ~a" (key-name k))])]
    [(f-lfield base st fld _)
     (let-values ([(bis b) (atom->slot ctx base "base")])
       (define field (struct-field st fld))
       (append bis (list (i-store (cadr field) b (caddr field) value))))]
    [(f-lindex base at idx _)
     (let-values ([(bis b) (atom->slot ctx base "base")]
                  [(iis i) (atom->slot ctx idx "idx")])
       (define et (array-elem at))
       (define stride (align-up (type-size et) (max 1 (type-align et))))
       (define os (temp! ctx (int-type-by-name 'b64) "idx"))
       (define as (temp! ctx ptr-type "addr"))
       (append bis iis
               (if (zero? stride) '() (list (i-binop '* os i stride)))
               (list (i-addr as b (if (zero? stride) 0 os))
                     (i-store et as 0 value))))]))

(define (lower-fterm ctx t)
  (match t
    [(f-jump id) (values '() (i-jump id))]
    [(f-branch c _then else)
     ;; block 顺序保证 fallthrough 到 then；conditional term 只需指向 else。
     (let-values ([(is v) (atom->slot ctx c "cond")])
       (values is (i-brz v else)))]
    [(f-return v)
     (if v
         (let-values ([(is s) (atom->slot ctx v "ret")])
           (values is (i-ret s)))
         (values '() (i-ret #f)))]
    [(f-trap c)
     (define code
       (cond [(and (f-lit? c) (exact-integer? (f-lit-datum c))) (f-lit-datum c)]
             [else (errorf "flow: trap code must be a literal integer")]))
     (values '() (i-trap code))]
    [(f-tailcall _ target rands)
     (let-values ([(is vs) (stage-tail-args ctx rands)])
       (values is (i-tailcall target vs)))]
    [(f-fallthrough) (values '() #f)]))

(define (atom-type* a)
  (cond [(f-var? a) (f-var-type a)]
        [(f-lit? a) (f-lit-type a)]
        [(f-unit? a) unit-type]
        [else (errorf "flow: bad atom ~a" a)]))

;; 尾调用参数先落到新的高位临时槽，避免覆盖 callee 参数槽。
(define (stage-tail-args ctx rands)
  (for/fold ([is '()] [vs '()]) ([r (in-list rands)])
    (let-values ([(i v) (atom->slot ctx r "tailarg")])
      (define t (resolved (atom-type* r)))
      (define s (temp! ctx t "tailarg"))
      (values (append is i (list (i-mov s v)))
              (append vs (list s))))))

;; ---------------------------------------------------------------------------
;; 语句

(define (lower-stmts ctx exprs)
  (append* (for/list ([e exprs]) (lower-stmt ctx e))))

(define (lower-stmt ctx e)
  (cond
    [(define-var-expr? e)
     (define k (define-var-expr-key e))
     (define s (layout-add-slot! (lctx-layout ctx) k (define-var-expr-type e) (key-name k) #f))
     (hash-set! (lctx-keys ctx) k s)
     (define init (define-var-expr-init e))
     (if init
         (let-values ([(is v) (lower-value ctx init)])
           (append is (list (i-mov s v))))
         '())]
    [(assign-expr? e) (lower-assign ctx e)]
    [(while-expr? e)
     (define head (new-label! ctx))
     (define done (new-label! ctx))
     (let-values ([(tis tv) (lower-value ctx (while-expr-test e))])
       (append (list (i-label head)) tis
               (list (i-brz tv done))
               (lower-stmts ctx (while-expr-body e))
               (list (i-jump head) (i-label done))))]
    [(return-expr? e)
     (if (return-expr-value e)
         (let-values ([(is v) (lower-value ctx (return-expr-value e))])
           (append is (list (i-ret v))))
         (list (i-ret #f)))]
    [(begin-expr? e) (lower-stmts ctx (begin-expr-exprs e))]
    [(trap-expr? e) (list (i-trap (trap-code ctx (trap-expr-code e))))]
    [(asm-expr? e) (let-values ([(is _v) (lower-asm ctx e)]) is)]
    [else (let-values ([(is _v) (lower-value ctx e)]) is)]))

;; 语句或表达式，统一返回 (values instrs slot)
(define (lower-value ctx e)
  (cond
    [(define-var-expr? e) (values (lower-stmt ctx e) (temp! ctx unit-type "unit"))]
    [(assign-expr? e) (values (lower-stmt ctx e) (temp! ctx unit-type "unit"))]
    [(while-expr? e) (values (lower-stmt ctx e) (temp! ctx unit-type "unit"))]
    [(begin-expr? e) (lower-begin-value ctx e)]
    [(if-expr? e) (lower-if ctx e)]
    [else (lower-expr ctx e)]))

(define (lower-begin-value ctx e)
  (define es (begin-expr-exprs e))
  (cond
    [(null? es) (values '() (temp! ctx unit-type "unit"))]
    [else
     (define init (lower-stmts ctx (drop-right es 1)))
     (let-values ([(lis v) (lower-value ctx (last es))])
       (values (append init lis) v))]))

(define (lower-if ctx e)
  (define t (resolved (expr-type e)))
  (define dst (if (or (type-unit? t) (type-never? t)) #f (temp! ctx t "if")))
  (define els (new-label! ctx))
  (define end (new-label! ctx))
  (let-values ([(tis tv) (lower-value ctx (if-expr-test e))])
    (values (append tis
                    (list (i-brz tv els))
                    (lower-into ctx (if-expr-then e) dst)
                    (list (i-jump end) (i-label els))
                    (lower-into ctx (if-expr-else e) dst)
                    (list (i-label end)))
            (or dst (temp! ctx unit-type "unit")))))

;; 把结果写进 dst（dst = #f 表示丢弃）
(define (lower-into ctx e dst)
  (cond
    [(begin-expr? e)
     (define es (begin-expr-exprs e))
     (append (lower-stmts ctx (drop-right es 1)) (lower-into ctx (last es) dst))]
    [(or (return-expr? e) (trap-expr? e) (while-expr? e) (assign-expr? e) (define-var-expr? e))
     (lower-stmt ctx e)]
    [else
     (let-values ([(is v) (lower-value ctx e)])
       (append is (if dst (list (i-mov dst v)) '())))]))

(define (lower-assign ctx e)
  (define tgt (assign-expr-target e))
  (define rhs (assign-expr-rhs e))
  (cond
    [(var-ref-expr? tgt)
     (define k (var-ref-expr-key tgt))
     (let-values ([(is v) (lower-value ctx rhs)])
       (cond
         [(hash-ref (lctx-keys ctx) k #f) => (lambda (s) (append is (list (i-mov s v))))]
         [(hash-ref (lctx-globals ctx) k #f)
          => (lambda (g)
               (case (car g)
                 [(label) (append is (list (i-global-set (cdr g) v)))]
                 [(image)
                  (define t (resolved (expr-type tgt)))
                  (define a (temp! ctx ptr-type "pinned"))
                  (append is (list (i-const a (cons 'image (cdr g))) (i-store t a 0 v)))]))]
         [else (errorf "assign to unknown variable ~a" k)]))]
    [(field-ref-expr? tgt)
     (define-values (bis b) (lower-value ctx (field-ref-expr-base tgt)))
     (define-values (ris r) (lower-value ctx rhs))
     (define f (struct-field (field-ref-expr-struct tgt) (field-ref-expr-field tgt)))
     (append bis ris (list (i-store (cadr f) b (caddr f) r)))]
    [(index-ref-expr? tgt)
     (define-values (bis b) (lower-value ctx (index-ref-expr-base tgt)))
     (define-values (iis i) (lower-value ctx (index-ref-expr-index tgt)))
     (define-values (ris r) (lower-value ctx rhs))
     (define at (index-ref-expr-elem-type tgt))
     (define et (array-elem at))
     (define stride (align-up (type-size et) (max 1 (type-align et))))
     (define os (temp! ctx (int-type-by-name 'b64) "idx"))
     (define as (temp! ctx ptr-type "addr"))
     (append bis iis
             (if (zero? stride) '() (list (i-binop '* os i stride)))
             (list (i-addr as b (if (zero? stride) 0 os)))
             ris
             (list (i-store et as 0 r)))]
    [else (errorf "bad assignment target")]))

(define (trap-code ctx code)
  (cond [(exact-integer? code) code]
        [else (errorf "v1 slice: trap code must be a literal integer")]))

;; ---------------------------------------------------------------------------
;; 表达式

(define (lower-expr ctx e)
  (cond
    [(literal-expr? e)
     (define t (resolved (expr-type e)))
     (define s (temp! ctx t "lit"))
     (define d (literal-expr-datum e))
     (values (list (i-const s (cond
                                [(boolean? d) (if d 1 0)]
                                [(and (pair? d) (eq? (car d) 'image-ref)) (cons 'image (cadr d))]
                                [else d])))
             s)]
    [(var-ref-expr? e)
     (define k (var-ref-expr-key e))
     (cond
       [(hash-ref (lctx-keys ctx) k #f) => (lambda (s) (values '() s))]
       [(hash-ref (lctx-globals ctx) k #f)
        => (lambda (g)
             (define t (resolved (expr-type e)))
             (define s (temp! ctx t (key-name k)))
             (values (case (car g)
                       [(label) (list (i-global-get s (cdr g)))]
                       [(image)
                        (define a (temp! ctx ptr-type "pinned"))
                        (list (i-const a (cons 'image (cdr g))) (i-load t s a 0))])
                     s))]
       [else (errorf "unbound key in lowering: ~a" k)])]
    [(call-expr? e)
     (define t (resolved (expr-type e)))
     (define-values (is vs)
       (for/fold ([is '()] [vs '()]) ([r (call-expr-rands e)])
         (let-values ([(i v) (lower-value ctx r)])
           (values (append is i) (append vs (list v))))))
     (define dst (if (or (type-unit? t) (type-never? t))
                     #f
                     (temp! ctx t (format "ret~a" (key-name (call-expr-target e))))))
     (values (append is (list (i-call dst (call-expr-target e) vs (new-label! ctx)))) dst)]
    [(prim-app-expr? e) (lower-prim ctx e)]
    [(field-ref-expr? e)
     (define-values (bis b) (lower-value ctx (field-ref-expr-base e)))
     (define f (struct-field (field-ref-expr-struct e) (field-ref-expr-field e)))
     (define a (temp! ctx ptr-type "faddr"))
     (cond
       [(field-ref-expr-addr? e) (values (append bis (list (i-addr a b (caddr f)))) a)]
       [else
        (define d (temp! ctx (cadr f) "fref"))
        (values (append bis (list (i-addr a b (caddr f)) (i-load (cadr f) d a 0))) d)])]
    [(index-ref-expr? e)
     (define-values (bis b) (lower-value ctx (index-ref-expr-base e)))
     (define-values (iis i) (lower-value ctx (index-ref-expr-index e)))
     (define at (index-ref-expr-elem-type e))
     (define et (array-elem at))
     (define stride (align-up (type-size et) (max 1 (type-align et))))
     (define os (temp! ctx (int-type-by-name 'b64) "idx"))
     (define as (temp! ctx ptr-type "addr"))
     (define pre (append bis iis
                         (if (zero? stride) '() (list (i-binop '* os i stride)))
                         (list (i-addr as b (if (zero? stride) 0 os)))))
     (cond
       [(index-ref-expr-addr? e) (values pre as)]
       [else
        (define d (temp! ctx et "iref"))
        (values (append pre (list (i-load et d as 0))) d)])]
    [(unit-expr? e) (values '() (temp! ctx unit-type "unit"))]
    [(trap-expr? e) (values (list (i-trap (trap-code ctx (trap-expr-code e))))
                            (temp! ctx never-type "never"))]
    [(asm-expr? e) (lower-asm ctx e)]
    [else (errorf "cannot lower: ~a" e)]))


(define (lower-asm ctx e)
  ;; asm 的 in/out/inout 可以引用局部或全局/pinned 变量。
  ;; 全局访问在 lower 时变成 asm 前的 load / asm 后的 store；
  ;; i-asm 内部仍然只看到局部槽。
  (define out-box (box #f))
  (define bind/pieces
    (for/list ([b (in-list (asm-expr-bind e))])
      (rewrite-asm-bind ctx b out-box)))
  (define bind* (map car bind/pieces))
  (define pre (append* (map cadr bind/pieces)))
  (define post (append* (map caddr bind/pieces)))
  (define result (or (unbox out-box) (temp! ctx unit-type "asm")))
  ;; asm 指令保持原样；asm 不解析地址/全局名，也不含 la。
  (define instrs (asm-expr-instrs e))
  (values (append pre (list (i-asm bind* (asm-expr-effects e) instrs)) post)
          result))

;; 返回 (list bind pre post)
(define (rewrite-asm-bind ctx b out-box)
  (match-define (list v mode key type) b)
  (define t (resolved type))
  (cond
    [(eq? mode 'temp)
     (list (list v mode #f type) '() '())]
    [else
     (cond
       [(hash-ref (lctx-keys ctx) key #f)
        => (lambda (slot)
             (when (memq mode '(out inout)) (set-box! out-box slot))
             (list (list v mode slot type) '() '()))]
       [(hash-ref (lctx-globals ctx) key #f)
        => (lambda (g)
             (define tmp (temp! ctx t (key-name key)))
             (define-values (pre post)
               (case (car g)
                 [(label)
                  (values (if (memq mode '(in inout))
                              (list (i-global-get tmp (cdr g)))
                              '())
                          (if (memq mode '(out inout))
                              (list (i-global-set (cdr g) tmp))
                              '()))]
                 [(image)
                  (define addr (temp! ctx ptr-type "pinned-addr"))
                  (define c (i-const addr (cons 'image (cdr g))))
                  (values (append (list c)
                                  (if (memq mode '(in inout))
                                      (list (i-load t tmp addr 0))
                                      '()))
                          (if (memq mode '(out inout))
                              (list (i-store t addr 0 tmp))
                              '()))]
                 [else (errorf "bad global binding for asm: ~a" g)]))
             (when (memq mode '(out inout)) (set-box! out-box tmp))
             (list (list v mode tmp type) pre post))]
       [else (errorf "asm bind: unbound variable key ~a" (key-name key))])]))

;; ---------------------------------------------------------------------------
;; 原语

(define (lower-prim ctx e)
  (define prim (prim-app-expr-prim e))
  (define rands (prim-app-expr-rands e))
  (define (lower-rands)
    (for/fold ([is '()] [vs '()]) ([r rands])
      (if (type? r)
          (values is vs)
          (let-values ([(i v) (lower-value ctx r)])
            (values (append is i) (append vs (list v)))))))
  (define (emit-binop op t)
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx t (symbol->string op)))
    (values (append is (list (i-binop op d (car vs) (cadr vs)))) d))
  (define (emit-cmp cc)
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx bool-type "cmp"))
    (values (append is (list (i-cmp cc d (car vs) (cadr vs)))) d))
  (define (const t n)
    (define d (temp! ctx t "const"))
    (values (list (i-const d n)) d))
  (case prim
    [(+) (emit-binop 'add (resolved (expr-type e)))]
    [(-) (emit-binop 'sub (resolved (expr-type e)))]
    [(*) (emit-binop 'mul (resolved (expr-type e)))]
    [(/) (emit-binop 'div (resolved (expr-type e)))]
    [(rem) (emit-binop 'rem (resolved (expr-type e)))]
    [(band) (emit-binop 'and (resolved (expr-type e)))]
    [(bor) (emit-binop 'or (resolved (expr-type e)))]
    [(bxor) (emit-binop 'xor (resolved (expr-type e)))]
    [(shl) (emit-binop 'shl (resolved (expr-type e)))]
    [(shr) (emit-binop 'shr (resolved (expr-type e)))]
    [(sar) (emit-binop 'sar (resolved (expr-type e)))]
    [(neg)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (resolved (expr-type e)) "neg"))
     (values (append is (list (i-binop 'sub d 0 (car vs)))) d)]
    [(bnot)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (resolved (expr-type e)) "bnot"))
     (values (append is (list (i-binop 'xor d (car vs) -1))) d)]
    [(=) (emit-cmp 'eq)] [(!=) (emit-cmp 'ne)]
    [(<) (emit-cmp 'lt)] [(<=) (emit-cmp 'le)]
    [(>) (emit-cmp 'gt)] [(>=) (emit-cmp 'ge)]
    [(land) (emit-binop 'and bool-type)]
    [(lor) (emit-binop 'or bool-type)]
    [(lnot)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx bool-type "lnot"))
     (values (append is (list (i-binop 'xor d (car vs) 1))) d)]
    [(ptr-add) (emit-binop 'add ptr-type)]
    [(ptr-sub) (emit-binop 'sub ptr-type)]
    [(ptr-diff) (emit-binop 'sub (int-type-by-name 's64))]
    [(ptr-null) (const ptr-type 0)]
    [(ptr-null?)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx bool-type "null?"))
     (values (append is (list (i-cmp 'eq d (car vs) 0))) d)]
    [(&)
     ;; (& x)：局部取帧地址，全局直接取符号地址（07 §4.2）
     (define r (car rands))
     (unless (var-ref-expr? r) (errorf "(& x) needs a variable"))
     (define k (var-ref-expr-key r))
     (define d (temp! ctx ptr-type "addr-of"))
     (cond
       [(hash-ref (lctx-keys ctx) k #f)
        => (lambda (s) (values (list (i-addrof d s)) d))]
       [(hash-ref (lctx-globals ctx) k #f)
        => (lambda (g)
             (define op (if (eq? (car g) 'label)
                            (cons 'label (cdr g))
                            (cons 'image (cdr g))))
             (values (list (i-const d op)) d))]
       [else (errorf "(& unknown)")])]
    [(sizeof) (const (int-type-by-name 'b64) (type-size (car rands)))]
    [(alignof) (const (int-type-by-name 'b64) (type-align (car rands)))]
    [(array-bytes) (const (int-type-by-name 'b64) (type-size (car rands)))]
    [(offsetof)
     (const (int-type-by-name 'b64)
            (caddr (struct-field (car rands) (cadr rands))))]
    [(truncate zext sext)
     (define target (car rands))
     (define w (* 8 (type-size target)))
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx target (symbol->string prim)))
     (define signed? (and (eq? prim 'sext) #t))
     (define rev (if (or signed? (signed-type? target)) 'sar 'shr))
     (values (append is (list (i-binop 'shl d (car vs) (- 64 w))
                              (i-binop rev d d (- 64 w))))
             d)]
    [(bitcast ptr->b64 b64->ptr unsafe-borrow object-as-layout layout-as-object)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (resolved (expr-type e)) "cast"))
     (values (append is (list (i-mov d (car vs)))) d)]
    [(make-foreign)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx val-type "foreign"))
     (values (append is (list (i-binop 'or d (car vs) 4))) d)]
    [(foreign-ptr)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx ptr-type "foreign-ptr"))
     (values (append is (list (i-binop 'and d (car vs) -8))) d)]
    [(value-tag)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (int-type-by-name 'b8) "tag"))
     (values (append is (list (i-binop 'and d (car vs) 7))) d)]
    [(foreign?)
     (define-values (is vs) (lower-rands))
     (define tag (temp! ctx (int-type-by-name 'b8) "tag"))
     (define d (temp! ctx bool-type "foreign?"))
     (values (append is (list (i-binop 'and tag (car vs) 7)
                              (i-cmp 'eq d tag 4)))
             d)]
    [(load)
     ;; rands = (τ p off)；τ 是类型实参，不参与 lower-rands。
     (define t (car rands))
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx t "load"))
     (values (append is (list (i-load t d (car vs) (cadr vs)))) d)]
    [(store)
     ;; rands = (τ p off v)
     (define t (car rands))
     (define-values (is vs) (lower-rands))
     (values (append is (list (i-store t (car vs) (cadr vs) (caddr vs))))
             (temp! ctx unit-type "unit"))]
    [else (errorf "v1 slice: primitive ~a is not lowered" prim)]))
