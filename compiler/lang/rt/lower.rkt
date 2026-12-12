#lang racket/base
(require "../../types/api.rkt")

;; rt flow-core → BIR（08 §5、0011 §10.1）
;;
;; lower 只消费 flow-core；不再从 flow-core 构造 core-expr 再遍历一遍。
;; 槽与帧布局在这里定稿（08 §4）：
;;   - formals：参数槽（顺序即 C8）
;;   - 块内 define-var：按首次定义序进 raw/value 区
;;   - 表达式结果：临时槽（v1 不复用，13 §8 P8）
;;
;; 约定：`lower-atom` / `lower-simple` 返回 (values instrs slot)。

(provide lower-module
         lower-program)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../types/api.rkt"
         "../../core/api.rkt"
         "core-expr.rkt"
         "flow-core.rkt"
         "flow-cfg.rkt")

(define (errorf fmt . args) (apply error 'rt-lower fmt args))

;; 当前 f-stmt / f-term 的来源；lower 助手直接读取，不需要逐个参数传递。
(define current-src (make-parameter #f))

;; ---------------------------------------------------------------------------
;; 状态

;; locals  : key -> slot（本函数内）
;; globals : key -> global-ref（整程序，含导入与 layout-bind）
;; code-labels : function key -> code label（不含 desc）
(struct lctx (layout locals globals labels code-labels fun-rets sret) #:transparent)

;; 绑定解析结果：局部槽，或模块级 label / image 地址。
(struct local-ref (slot) #:transparent)
(struct global-ref (kind target) #:transparent)   ; kind : label | image

(define (resolved t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

;; Lowering still needs a canonical bnum type for backend instructions such as
;; `norm`; addr's front identity is kept on the slot, while its bnum core is
;; used for width/signedness.
(define (type-core* t) (type->check-core (resolved t)))
(define (bnum-core? t) (check-bnum? (type-core* t)))
(define (bnum-width* t) (and (bnum-core? t) (check-bnum-width (type-core* t))))
(define (bnum-signed?* t) (and (bnum-core? t) (check-bnum-signed? (type-core* t))))
(define (canonical-bnum-type t)
  (define c (type-core* t))
  (unless (check-bnum? c)
    (errorf "expected integer-compatible type, got ~a" (type->string (resolved t))))
  (int-type-by-name
   (string->symbol (format "~a~a"
                           (if (check-bnum-signed? c) "s" "b")
                           (check-bnum-width c)))))

;; void/never 不占语义存储；给它们一个 8 字节临时槽，让 IR 形状统一（值被忽略）
(define (temp! ctx t name)
  (define t* (let ([r (resolved t)]) (if (or (type-void? r) (type-never? r)) (int-type-by-name 's64) r)))
  (layout-add-temp! (lctx-layout ctx) t* name))

(define (new-label! ctx)
  (define b (lctx-labels ctx))
  (begin0 (unbox b) (set-box! b (add1 (unbox b)))))

(define (chain path name) (append path (list name)))

(define (lookup-ref ctx k)
  (cond
    [(hash-ref (lctx-locals ctx) k #f) => local-ref]
    [(hash-ref (lctx-globals ctx) k #f) => values]
    [else #f]))

(define (ref-of ctx k what)
  (or (lookup-ref ctx k)
      (errorf "~a: unbound key ~a" what (key-name k))))

;; ---------------------------------------------------------------------------
;; 入口

(define (lower-module m) (lower-program (list m) (rt-module-path m)))

;; 多模块：先建全程序的 key -> label 表，再逐模块 lower（别名导入指向提供者的 key）
(define (lower-program modules [path #f] #:pinned [pinned (hash)])
  (define code-labels
    (for*/hash ([m (in-list modules)]
                [d (in-list (rt-module-defs m))]
                #:when (define-fun-expr? d))
      (values (define-fun-expr-key d)
              (chain (rt-module-path m) (key-name (define-fun-expr-key d))))))
  (define-values (globals gdefs-rev)
    (for*/fold ([globals (make-hash)] [gdefs '()])
               ([m (in-list modules)]
                [d (in-list (rt-module-defs m))])
      (define p (rt-module-path m))
      (cond
        [(define-var-expr? d)
         (define k (define-var-expr-key d))
         (cond
           ;; layout-bind：存储固定在布局地址，不进 data/bss
           [(hash-ref pinned k #f)
            => (lambda (sym)
                 (hash-set! globals k (global-ref 'image sym))
                 (values globals gdefs))]
           [else
            (define l (chain p (key-name k)))
            (hash-set! globals k (global-ref 'label l))
            (values globals
                    (cons (bir-global l
                                      (define-var-expr-type d)
                                      (global-init (define-var-expr-init d) code-labels))
                          gdefs))])]
        [else (values globals gdefs)])))
  (define fun-rets
    (for*/hash ([m (in-list modules)]
                [d (in-list (rt-module-defs m))]
                #:when (define-fun-expr? d))
      (values (define-fun-expr-key d) (define-fun-expr-ret d))))
  (define codes
    (append*
     (for/list ([m (in-list modules)])
       (for/list ([d (rt-module-defs m)] #:when (define-fun-expr? d))
         (lower-code m d globals code-labels fun-rets)))))
  (bir-module (or path (and (pair? modules) (rt-module-path (car modules))) '(program))
              (reverse gdefs-rev)
              codes))

(define (global-init init code-labels)
  (cond
    [(not init) #f]
    [(literal-expr? init)
     (define d (literal-expr-datum init))
     (cond
       [(integer? d) d]
       [(boolean? d) (if d 1 0)]
       [(and (pair? d) (eq? (car d) 'layout-ref))
        (list 'layout (cadr d) (caddr d))]
       [else #f])]
    [(lambda-ptr-expr? init)
     (define label (hash-ref code-labels (lambda-ptr-expr-target init)
                             (lambda () (errorf "lambda-ptr: unknown function"))))
     label]
    [else (errorf "module-level initializer must be a literal or lambda-ptr")]))

(define (lower-code m d globals code-labels fun-rets)
  (define ret (resolved (define-fun-expr-ret d)))
  (define b (make-builder))
  (define sret
    (and (or (type-struct? ret) (type-array? ret))
         (layout-add-param! b (make-key 'sret) (ptr-to-type ret) "sret")))
  (define ctx (lctx b (make-hash) globals (box 0) code-labels fun-rets sret))
  (define params
    (for/list ([f (define-fun-expr-formals d)])
      (match-define (list t k n) f)
      (define s (layout-add-param! (lctx-layout ctx) k t (key-name k)))
      (hash-set! (lctx-locals ctx) k s)
      s))
  (define params* (if sret (append params (list sret)) params))
  (define fc (core-prune-unreachable (flow-function d)))
  ;; flow block id 与 call 返回 label 共用一个计数器：先把计数器推到 flow id 之后。
  (define max-id (apply max 0 (map f-block-id (flow-code-blocks fc))))
  (set-box! (lctx-labels ctx) (add1 max-id))
  (define blocks (lower-flow-code ctx fc))
  (bir-code (chain (rt-module-path m) (key-name (define-fun-expr-key d)))
            (define-fun-expr-key d) params*
            ret
            (layout-finish! (lctx-layout ctx))
            (flow-code-entry fc)
            blocks
            #f
            #f
            (define-fun-expr-src d)
            #f
            #f))

;; ---------------------------------------------------------------------------
;; flow-core blocks

(define (lower-flow-code ctx fc)
  (define blocks (flow-code-blocks fc))
  (define nexts (append (map f-block-id (cdr blocks)) (list #f)))
  (for/list ([b (in-list blocks)] [next (in-list nexts)])
    (lower-fblock ctx b next)))

(define (lower-fblock ctx b next-id)
  (define stmt-is (append* (for/list ([s (in-list (f-block-stmts b))]) (lower-fstmt ctx s))))
  (define-values (term-is term) (lower-fterm ctx (f-block-term b) next-id))
  (bir-block (f-block-id b) (append stmt-is term-is) term (f-block-src b)))

(define (lower-fstmt ctx s)
  (parameterize ([current-src (f-src s)])
    (lower-fstmt* ctx s)))

(define (lower-copy-slots ctx dst src type)
  (define da (temp! ctx ptr-type "copy-dst"))
  (define sa (temp! ctx ptr-type "copy-src"))
  (list (i-addrof da dst (current-src))
        (i-addrof sa src (current-src))
        (i-copy-at da sa (type-size type) (current-src))))

(define (lower-fstmt* ctx s)
  (match s
    [(f-define k t init src)
     (define slot (slot-for-key! ctx k t (key-name k)))
     (if init
         (let-values ([(is v) (lower-atom ctx init)])
           (append is
                   (if (aggregate-type? (resolved t))
                       (lower-copy-slots ctx slot v t)
                       (list (i-mov slot v (current-src))))))
         '())]
    [(f-set lv v src)
     ;; flow 已按源码顺序求值 RHS；这里保持“先 materialize RHS，再 materialize lvalue”。
     (let-values ([(vis vs) (lower-atom ctx v)])
       (append vis (lower-fset ctx lv vs)))]
    [(f-eval e dst src)
     (let-values ([(is v) (lower-simple ctx e)])
       (if dst
           (let* ([t (resolved (f-var-type dst))]
                  [slot (slot-for-key! ctx (f-var-key dst) (f-var-type dst)
                                       (key-name (f-var-key dst)))])
             (append is
                     (if (aggregate-type? t)
                         (lower-copy-slots ctx slot v t)
                         (list (i-mov slot v (current-src))))))
           is))]))

(define (lower-fterm ctx t next-id)
  (parameterize ([current-src (f-src t)])
    (lower-fterm* ctx t next-id)))

(define (lower-fterm* ctx t next-id)
  (match t
    [(f-jump id src) (values '() (i-jump id (current-src)))]
    [(f-branch c then else src)
     ;; BIR 用 fallthrough 表示 then；因此 flow 必须把 then 紧接在本块之后。
     (unless (equal? then next-id)
       (errorf "flow branch then block ~a is not the fallthrough block ~a" then next-id))
     (let-values ([(is v) (lower-atom ctx c)])
       (values is (i-brz v else (current-src))))]
    [(f-return v src)
     (if v
         (let-values ([(is s) (lower-atom ctx v)])
           (values is (i-ret s (current-src))))
         (values '() (i-ret #f (current-src))))]
    [(f-tailcall _ target rands src)
     (define target-ret (hash-ref (lctx-fun-rets ctx) target
                                  (lambda () (errorf "tailcall: unknown function ~a" target))))
     (define-values (is vs0) (stage-tail-args ctx rands))
     (define vs
       (if (aggregate-type? (resolved target-ret))
           (let ([sret (lctx-sret ctx)])
             (unless sret (errorf "tailcall: aggregate return without sret slot"))
             (append vs0 (list sret)))
           vs0))
     (values is (i-tailcall target vs (new-label! ctx) (current-src)))]))

;; ---------------------------------------------------------------------------
;; 槽与引用

(define (slot-for-key! ctx key type name)
  (or (hash-ref (lctx-locals ctx) key #f)
      (let ([s (layout-add-slot! (lctx-layout ctx) key (resolved type) name #f)])
        (hash-set! (lctx-locals ctx) key s)
        s)))

;; 读绑定：局部直接给槽；全局 label 用 global-get；image 用绝对地址 + load。
(define (lower-read-ref ctx k t name)
  (define rt (resolved t))
  (match (ref-of ctx k "read")
    [(local-ref s) (values '() s)]
    [(global-ref 'label target)
     (if (aggregate-type? rt)
         (let ([s (temp! ctx rt name)]
               [a (temp! ctx ptr-type "agg-label")]
               [da (temp! ctx ptr-type "agg-dst")])
           (values (list (i-const a target (current-src))
                         (i-addrof da s (current-src))
                         (i-copy-at da a (type-size rt) (current-src)))
                   s))
         (let ([s (temp! ctx t name)])
           (values (list (i-global-get s target (current-src))) s)))]
    [(global-ref 'image target)
     (define s (temp! ctx rt name))
     (define a (temp! ctx ptr-type "pinned"))
     (if (aggregate-type? rt)
         (let ([da (temp! ctx ptr-type "agg-dst")])
           (values (list (i-const a (list 'layout target 'addr) (current-src))
                         (i-addrof da s (current-src))
                         (i-copy-at da a (type-size rt) (current-src)))
                   s))
         (values (list (i-const a (list 'layout target 'addr) (current-src))
                       (i-load t s a 0 (current-src)))
                 s))]))

;; 写绑定：局部 mov；全局 label 用 global-set；image 用绝对地址 + store。
;; 块顶层声明前允许 set!；此时槽尚未在 f-define 处分配，按需建槽。
(define (lower-store-ref ctx k t value)
  (match (or (lookup-ref ctx k)
             (local-ref (slot-for-key! ctx k t (key-name k))))
    [(local-ref s) (list (i-mov s value (current-src)))]
    [(global-ref 'label target)
     (list (i-global-set target value (current-src)))]
    [(global-ref 'image target)
     (define a (temp! ctx ptr-type "pinned"))
     (list (i-const a (list 'layout target 'addr) (current-src))
           (i-store (resolved t) a 0 value (current-src)))]))

;; (get-addr x)：局部取帧地址；全局 label/image 直接取符号地址。
(define (lower-address-ref ctx k)
  (define d (temp! ctx ptr-type "addr-of"))
  (match (ref-of ctx k "address")
    [(local-ref s) (values (list (i-addrof d s (current-src))) d)]
    [(global-ref kind target)
     (values (list (i-const d (cons kind target) (current-src))) d)]))

(define (literal-op datum)
  (cond
    [(boolean? datum) (if datum 1 0)]
    [(and (pair? datum) (eq? (car datum) 'layout-ref))
     (list 'layout (cadr datum) (caddr datum))]
    [else datum]))

;; ---------------------------------------------------------------------------
;; atom / simple expression

(define (aggregate-type? t)
  (or (type-struct? t) (type-array? t)))

(define (local-slot! ctx k t name)
  (or (hash-ref (lctx-locals ctx) k #f)
      (slot-for-key! ctx k t name)))

(define (lower-place-address ctx p)
  (match p
    [(f-lvar k t _)
     (if (lookup-ref ctx k)
         (lower-address-ref ctx k)
         (let ([s (local-slot! ctx k t (key-name k))]
               [d (temp! ctx ptr-type "paddr")])
           (values (list (i-addrof d s (current-src))) d)))]
    [(f-lfield base st fld _)
     (let-values ([(is a _) (lower-field-address ctx base st fld)])
       (values is a))]
    [(f-lindex base at idx _)
     (let-values ([(is a _) (lower-index-address ctx base at idx)])
       (values is a))]
    [(f-lderef ptr _ _) (lower-atom ctx ptr)]
    [else (errorf "lower: not a place ~a" p)]))

;; Address of the storage denoted by an atom used as a field/index base.
(define (lower-base-address ctx base)
  (cond
    [(f-var? base)
     (define t (resolved (f-var-type base)))
     (if (aggregate-type? t)
         (lower-place-address ctx (f-lvar (f-var-key base) t (f-var-src base)))
         (lower-atom ctx base))]
    [(f-deref? base) (lower-atom ctx (f-deref-ptr base))]
    [(or (f-lvar? base) (f-lfield? base) (f-lindex? base) (f-lderef? base))
     (lower-place-address ctx base)]
    [else (lower-atom ctx base)]))

;; Address of an aggregate value atom (a local aggregate slot, deref, or place).
(define (lower-agg-value-address ctx a)
  (cond
    [(f-var? a)
     (define t (resolved (f-var-type a)))
     (unless (aggregate-type? t)
       (errorf "lower: expected aggregate value, got ~a" (type->string t)))
     (lower-place-address ctx (f-lvar (f-var-key a) t (f-var-src a)))]
    [(f-deref? a) (lower-atom ctx (f-deref-ptr a))]
    [(or (f-lvar? a) (f-lfield? a) (f-lindex? a) (f-lderef? a))
     (lower-place-address ctx a)]
    [else (errorf "lower: cannot take address of aggregate atom ~a" a)]))

(define (lower-atom ctx a)
  ;; 操作数（literal / var）有自己的 source；不要一律用外层 stmt 的来源。
  (parameterize ([current-src (or (f-src a) (current-src))])
    (lower-atom* ctx a)))

(define (lower-atom* ctx a)
  (cond
    [(f-var? a)
     (define k (f-var-key a))
     (if (lookup-ref ctx k)
         (lower-read-ref ctx k (f-var-type a) (key-name k))
         (values '() (local-slot! ctx k (f-var-type a) (key-name k))))]
    [(f-lit? a)
     (define t (resolved (f-lit-type a)))
     (define s (temp! ctx t "lit"))
     (values (list (i-const s (literal-op (f-lit-datum a)) (current-src))) s)]
    [(f-void? a)
     (values '() (temp! ctx void-type "void"))]
    [(f-deref? a)
     (define t (resolved (f-deref-type a)))
     (define-values (pis ps) (lower-atom ctx (f-deref-ptr a)))
     (if (aggregate-type? t)
         (let ([d (temp! ctx t "deref")]
               [da (temp! ctx ptr-type "deref-dst")])
           (values (append pis
                           (list (i-addrof da d (current-src))
                                 (i-copy-at da ps (type-size t) (current-src))))
                   d))
         (let ([d (temp! ctx t "deref")])
           (values (append pis (list (i-load t d ps 0 (current-src)))) d)))]
    [(f-addr-of? a)
     (lower-place-address ctx (f-addr-of-place a))]
    [else (errorf "flow: bad atom ~a" a)]))

;; (values instrs slots)，保持 rands 的求值顺序。
(define (lower-atoms ctx rands)
  (define lowered
    (for/list ([r (in-list rands)])
      (let-values ([(is v) (lower-atom ctx r)])
        (cons is v))))
  (values (append* (map car lowered)) (map cdr lowered)))

(define (lower-simple ctx e)
  (match e
    [(f-call t target rands src)
     (define-values (is vs) (lower-atoms ctx rands))
     (define rt (resolved t))
     (define dst
       (if (or (type-void? rt) (type-never? rt))
           #f
           (temp! ctx rt (format "ret~a" (key-name target)))))
     (define-values (sret-is sret-vs)
       (if (and dst (aggregate-type? rt))
           (let ([a (temp! ctx ptr-type "sret")])
             (values (list (i-addrof a dst (current-src))) (list a)))
           (values '() '())))
     (values (append is sret-is
                     (list (i-call dst target (append vs sret-vs)
                                   (new-label! ctx) (current-src))))
             dst)]
    [(f-lambda-ptr t target src)
     (define label (hash-ref (lctx-code-labels ctx) target
                             (lambda () (errorf "lambda-ptr: unknown function key"))))
     (define d (temp! ctx t "lptr"))
     (values (list (i-const d (cons 'entry label) (current-src))) d)]
    [(f-field t base struct field addr? src)
     (define-values (is a ft) (lower-field-address ctx base struct field))
     (cond
       [addr? (values is a)]
       [(aggregate-type? (resolved ft))
        (define d (temp! ctx ft "fref"))
        (define da (temp! ctx ptr-type "fref-dst"))
        (values (append is
                        (list (i-addrof da d (current-src))
                              (i-copy-at da a (type-size ft) (current-src))))
                d)]
       [else
        (define d (temp! ctx ft "fref"))
        (values (append is (list (i-load ft d a 0 (current-src)))) d)])]
    [(f-index t base at idx addr? src)
     (define-values (is as et) (lower-index-address ctx base at idx))
     (cond
       [addr? (values is as)]
       [(aggregate-type? (resolved et))
        (define d (temp! ctx et "iref"))
        (define da (temp! ctx ptr-type "iref-dst"))
        (values (append is
                        (list (i-addrof da d (current-src))
                              (i-copy-at da as (type-size et) (current-src))))
                d)]
       [else
        (define d (temp! ctx et "iref"))
        (values (append is (list (i-load et d as 0 (current-src)))) d)])]
    [(f-zero t src)
     (define rt (resolved t))
     (define d (temp! ctx rt "zero"))
     (values (list (i-zero d rt (current-src))) d)]
    [(f-asm t bind effects instrs src)
     (lower-asm ctx t bind effects instrs src)]
    [(f-prim t prim rands src)
     (lower-prim ctx t prim rands)]
    [else (errorf "flow: bad simple expr ~a" e)]))

;; field/index 地址计算只写一次，右值与 set! 共用。
(define (lower-field-address ctx base struct field)
  (define-values (is b) (lower-base-address ctx base))
  (define f (struct-field struct field))
  (unless f (errorf "unknown field ~a in ~a" field (type->string struct)))
  (define a (temp! ctx ptr-type "faddr"))
  (values (append is (list (i-addr a b (caddr f) (current-src)))) a (cadr f)))

(define (lower-index-address ctx base at idx)
  (define-values (bis b) (lower-base-address ctx base))
  (define-values (iis i) (lower-atom ctx idx))
  (define et (array-elem at))
  (define stride (align-up (type-size et) (max 1 (type-align et))))
  (define as (temp! ctx ptr-type "addr"))
  (cond
    [(zero? stride)
     (values (append bis iis (list (i-addr as b 0 (current-src)))) as et)]
    [else
     (define os (temp! ctx (int-type-by-name 'b64) "idx"))
     (values (append bis iis
                     (list (i-binop '* os i stride (current-src))
                           (i-addr as b os (current-src))))
             as et)]))

;; ---------------------------------------------------------------------------
;; 赋值

(define (lower-fset ctx lv value)
  (define (copy-to target-addr type)
    (define saddr (temp! ctx ptr-type "copy-src"))
    (list (i-addrof saddr value (current-src))
          (i-copy-at target-addr saddr (type-size type) (current-src))))
  (match lv
    [(f-lvar k t _)
     (if (aggregate-type? (resolved t))
         (let-values ([(tis taddr)
                       (lower-place-address ctx (f-lvar k (resolved t) (current-src)))])
           (append tis (copy-to taddr t)))
         (lower-store-ref ctx k t value))]
    [(f-lfield base st fld _)
     (define-values (is a ft) (lower-field-address ctx base st fld))
     (if (aggregate-type? (resolved ft))
         (append is (copy-to a ft))
         (append is (list (i-store ft a 0 value (current-src)))))]
    [(f-lindex base at idx _)
     (define-values (is as et) (lower-index-address ctx base at idx))
     (if (aggregate-type? (resolved et))
         (append is (copy-to as et))
         (append is (list (i-store et as 0 value (current-src)))))]
    [(f-lderef ptr t _)
     (define-values (pis ps) (lower-atom ctx ptr))
     (if (aggregate-type? (resolved t))
         (append pis (copy-to ps t))
         (append pis (list (i-store (resolved t) ps 0 value (current-src))))) ]))

;; 尾调用参数先落到新的高位临时槽，避免覆盖 callee 参数槽。
(define (stage-tail-args ctx rands)
  (for/fold ([is '()] [vs '()]) ([r (in-list rands)])
    (define-values (i v) (lower-atom ctx r))
    (define t (resolved (atom-type* r)))
    (define s (temp! ctx t "tailarg"))
    (values (append is i
                    (if (aggregate-type? t)
                        (lower-copy-slots ctx s v t)
                        (list (i-mov s v (current-src)))))
            (append vs (list s)))))

(define (atom-type* a)
  (cond [(f-var? a) (f-var-type a)]
        [(f-lit? a) (f-lit-type a)]
        [(f-void? a) void-type]
        [(f-deref? a) (f-deref-type a)]
        [(f-addr-of? a) (f-addr-of-type a)]
        [else (errorf "flow: bad atom ~a" a)]))

;; ---------------------------------------------------------------------------
;; asm

(struct asm-bind-lowering (bind pre post) #:transparent)

(define (lower-asm ctx type bind effects instrs src)
  ;; asm 的 in/out/inout 可以引用局部或全局/pinned 变量。
  ;; 全局访问在 lower 时变成 asm 前的 load / asm 后的 store；
  ;; i-asm 内部仍然只看到局部槽。
  (define out-box (box #f))
  (define pieces
    (for/list ([b (in-list bind)])
      (rewrite-asm-bind ctx b out-box)))
  (define bind* (map asm-bind-lowering-bind pieces))
  (define pre (append* (map asm-bind-lowering-pre pieces)))
  (define post (append* (map asm-bind-lowering-post pieces)))
  (define result (or (unbox out-box) (temp! ctx type "asm")))
  (values (append pre (list (i-asm bind* effects instrs src)) post)
          result))

;; asm 表达式的结果与 typecheck 一致：第一个 out/inout。
(define (note-asm-result! out-box slot)
  (unless (unbox out-box) (set-box! out-box slot)))

(define (rewrite-asm-bind ctx b out-box)
  (match-define (list v mode key type) b)
  (define t (resolved type))
  (cond
    [(eq? mode 'temp)
     (asm-bind-lowering (list v mode #f type) '() '())]
    [else
     (match (ref-of ctx key "asm bind")
       [(local-ref slot)
        (when (memq mode '(out inout)) (note-asm-result! out-box slot))
        (asm-bind-lowering (list v mode slot type) '() '())]
       [(global-ref 'label target)
        (define tmp (temp! ctx t (key-name key)))
        (when (memq mode '(out inout)) (note-asm-result! out-box tmp))
        (asm-bind-lowering
         (list v mode tmp type)
         (if (memq mode '(in inout)) (list (i-global-get tmp target (current-src))) '())
         (if (memq mode '(out inout)) (list (i-global-set target tmp (current-src))) '()))]
       [(global-ref 'image target)
        (define tmp (temp! ctx t (key-name key)))
        (define addr (temp! ctx ptr-type "pinned-addr"))
        (define c (i-const addr (list 'layout target 'addr) (current-src)))
        (when (memq mode '(out inout)) (note-asm-result! out-box tmp))
        (asm-bind-lowering
         (list v mode tmp type)
         (append (list c)
                 (if (memq mode '(in inout)) (list (i-load t tmp addr 0 (current-src))) '()))
         (if (memq mode '(out inout)) (list (i-store t addr 0 tmp (current-src))) '()))])]))

;; ---------------------------------------------------------------------------
;; 原语

(define (lower-prim ctx result-type prim rands)
  (define (lower-rands)
    (lower-atoms ctx (for/list ([r (in-list rands)] #:unless (or (type? r) (symbol? r))) r)))
  (define (int-with-signed t signed?)
    (if (bnum-core? t)
        (int-type-by-name
         (string->symbol (format "~a~a" (if signed? "s" "b") (bnum-width* t))))
        (resolved t)))
  ;; 规范化到新临时槽，避免改写源变量/参数槽。
  (define (norm-to-temp s t)
    (define w (bnum-width* t))
    (if (and w (< w 64))
        (let ([tmp (temp! ctx (canonical-bnum-type t) "norm")])
          (values (list (i-norm tmp s (canonical-bnum-type t) (current-src))) tmp))
        (values '() s)))
  (define (norm-result d t)
    (define w (bnum-width* t))
    (if (and w (< w 64))
        (list (i-norm d d (canonical-bnum-type t) (current-src)))
        '()))
  (define (emit-binop op t0 [operand-t0 t0])
    (define t (resolved t0))
    (define ot (resolved operand-t0))
    (define-values (is vs) (lower-rands))
    (define op* (cond
                  [(and (bnum-core? t) (not (bnum-signed?* t)) (eq? op 'div)) 'divu]
                  [(and (bnum-core? t) (not (bnum-signed?* t)) (eq? op 'rem)) 'remu]
                  [else op]))
    (define d (temp! ctx t (symbol->string op)))
    (define-values (nis a) (norm-to-temp (car vs) ot))
    (define-values (n2is b) (norm-to-temp (cadr vs) ot))
    (values (append is nis n2is
                    (list (i-binop op* d a b (current-src)))
                    (norm-result d t))
            d))
  (define (emit-shift op t0)
    (define t (resolved t0))
    ;; shr 按位逻辑右移：源先按 unsigned 规范化；sar 按 signed 规范化。
    (define src-t (case op
                    [(shr) (int-with-signed t #f)]
                    [(sar) (int-with-signed t #t)]
                    [else t]))
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx t (symbol->string op)))
    (define-values (nis a) (norm-to-temp (car vs) src-t))
    (values (append is nis
                    (list (i-binop op d a (cadr vs) (current-src)))
                    (norm-result d t))
            d))
  (define (emit-neg t0)
    (define t (resolved t0))
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx t "neg"))
    (define-values (nis a) (norm-to-temp (car vs) t))
    (values (append is nis
                    (list (i-binop 'sub d 0 a (current-src)))
                    (norm-result d t))
            d))
  (define (emit-bnot t0)
    (define t (resolved t0))
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx t "bnot"))
    (define-values (nis a) (norm-to-temp (car vs) t))
    (values (append is nis
                    (list (i-binop 'xor d a -1 (current-src)))
                    (norm-result d t))
            d))
  (define (unsigned-order? t)
    (define c (type-core* t))
    (or (check-address? c)
        (and (check-bnum? c) (not (check-bnum-signed? c)))))
  (define (emit-cmp prim)
    (define t (resolved (atom-type* (car rands))))
    (define-values (is vs) (lower-rands))
    (define d (temp! ctx bool-type "cmp"))
    (define-values (nis a) (norm-to-temp (car vs) t))
    (define-values (n2is b) (norm-to-temp (cadr vs) t))
    (define cc
      (case prim
        [(=) 'eq] [(!=) 'ne]
        [(<) (if (unsigned-order? t) 'ltu 'lt)]
        [(<=) (if (unsigned-order? t) 'leu 'le)]
        [(>) (if (unsigned-order? t) 'gtu 'gt)]
        [(>=) (if (unsigned-order? t) 'geu 'ge)]
        [else (errorf "bad comparison primitive ~a" prim)]))
    (values (append is nis n2is (list (i-cmp cc d a b (current-src)))) d))
  (define (const t n)
    (define d (temp! ctx t "const"))
    (values (list (i-const d n (current-src))) d))
  (case prim
    [(+) (emit-binop 'add (resolved result-type))]
    [(-) (emit-binop 'sub (resolved result-type))]
    [(*) (emit-binop 'mul (resolved result-type))]
    [(/) (emit-binop 'div (resolved result-type))]
    [(rem) (emit-binop 'rem (resolved result-type))]
    [(band) (emit-binop 'and (resolved result-type))]
    [(bor) (emit-binop 'or (resolved result-type))]
    [(bxor) (emit-binop 'xor (resolved result-type))]
    [(shl) (emit-shift 'shl (resolved result-type))]
    [(shr) (emit-shift 'shr (resolved result-type))]
    [(sar) (emit-shift 'sar (resolved result-type))]
    [(neg) (emit-neg (resolved result-type))]
    [(bnot) (emit-bnot (resolved result-type))]
    [(=) (emit-cmp '=)] [(!=) (emit-cmp '!=)]
    [(<) (emit-cmp '<)] [(<=) (emit-cmp '<=)]
    [(>) (emit-cmp '>)] [(>=) (emit-cmp '>=)]
    [(land) (emit-binop 'and bool-type bool-type)]
    [(lor) (emit-binop 'or bool-type bool-type)]
    [(lnot)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx bool-type "lnot"))
     (values (append is (list (i-binop 'xor d (car vs) 1 (current-src)))) d)]
    [(ptr-add) (emit-binop 'add ptr-type ptr-type)]
    [(ptr-sub) (emit-binop 'sub ptr-type ptr-type)]
    [(ptr-diff) (emit-binop 'sub (int-type-by-name 's64) ptr-type)]
    [(ptr-null) (const ptr-type 0)]
    [(ptr-null?)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx bool-type "null?"))
     (values (append is (list (i-cmp 'eq d (car vs) 0 (current-src)))) d)]
    [(get-addr)
     ;; (get-addr x)：局部取帧地址，全局直接取符号地址（07 §4.2）
     (define r (car rands))
     (unless (f-var? r) (errorf "(get-addr x) needs a variable"))
     (lower-address-ref ctx (f-var-key r))]
    [(sizeof) (const (int-type-by-name 'b64) (type-size (car rands)))]
    [(alignof) (const (int-type-by-name 'b64) (type-align (car rands)))]
    [(array-bytes) (const (int-type-by-name 'b64) (type-size (car rands)))]
    [(offsetof)
     (define f (struct-field (car rands) (cadr rands)))
     (unless f (errorf "offsetof: unknown field ~a" (cadr rands)))
     (const (int-type-by-name 'b64) (caddr f))]
    [(truncate zext sext)
     (define target (resolved (car rands)))
     (define target* (canonical-bnum-type target))
     (define src-t (resolved (atom-type* (cadr rands))))
     (define tw (bnum-width* target))
     (define sw (bnum-width* src-t))
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx target (symbol->string prim)))
     (define-values (nis s*) (norm-to-temp (car vs) src-t))
     (cond
       ;; truncate 的目标宽度可能小于 64：不能先 shl 再写进窄槽，
       ;; 否则第一次 store 就把高位截掉了。直接按目标宽度规范化+截断。
       [(eq? prim 'truncate)
        (values (append is nis (list (i-norm d s* target* (current-src)))) d)]
       [else
        (define sh (- 64 sw))
        (define rev (if (eq? prim 'zext) 'shr 'sar))
        (values (append is nis
                        (list (i-binop 'shl d s* sh (current-src))
                              (i-binop rev d d sh (current-src)))
                        (norm-result d target))
                d)])]
    [(bitcast)
     (define target (resolved (car rands)))
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx target "bitcast"))
     (values (append is
                     (list (i-mov d (car vs) (current-src)))
                     (norm-result d target))
             d)]
    [(ptr->b64 b64->ptr unsafe-borrow object-as-layout layout-as-object)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (resolved result-type) "cast"))
     (values (append is (list (i-mov d (car vs) (current-src)))) d)]
    [(make-foreign)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx val-type "foreign"))
     (values (append is (list (i-binop 'or d (car vs) 4 (current-src)))) d)]
    [(foreign-ptr)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx ptr-type "foreign-ptr"))
     (values (append is (list (i-binop 'and d (car vs) -8 (current-src)))) d)]
    [(value-tag)
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx (int-type-by-name 'b8) "tag"))
     (values (append is (list (i-binop 'and d (car vs) 7 (current-src)))) d)]
    [(foreign?)
     (define-values (is vs) (lower-rands))
     (define tag (temp! ctx (int-type-by-name 'b8) "tag"))
     (define d (temp! ctx bool-type "foreign?"))
     (values (append is (list (i-binop 'and tag (car vs) 7 (current-src))
                              (i-cmp 'eq d tag 4 (current-src))))
             d)]
    [(load)
     ;; rands = (τ p off)；τ 是类型实参，不参与 lower-rands。
     (define t (car rands))
     (define-values (is vs) (lower-rands))
     (define d (temp! ctx t "load"))
     (values (append is (list (i-load t d (car vs) (cadr vs) (current-src)))) d)]
    [(store)
     ;; rands = (τ p off v)
     (define t (car rands))
     (define-values (is vs) (lower-rands))
     (values (append is (list (i-store t (car vs) (cadr vs) (caddr vs) (current-src))))
             (temp! ctx void-type "void"))]
    [else (errorf "v1 slice: primitive ~a is not lowered" prim)]))
