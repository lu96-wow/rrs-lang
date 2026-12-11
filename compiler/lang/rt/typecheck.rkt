#lang racket/base

;; rt 类型检查（08 §3）
;;
;; - 每个节点填满 `type`；整数字面量是 IntVar，由上下文统一，未约束时默认 s64。
;; - 定值检查按 08 §3.3：局部变量按前向数据流；全局变量只做顺序检查（模块级初值
;;   在 v1 只允许字面量，因此这里不查）。
;; - 不推断、不隐式转换（R9）。

(provide typecheck-module)

(require racket/list
         racket/match
         "./model.rkt"
         "./parse.rkt"
         "./declare.rkt")

(define (errorf fmt . args) (apply error 'rt-typecheck fmt args))

(struct tctx (keys funs ret ivars locals) #:transparent)
;; keys   : hash key -> type
;; funs   : hash key -> fun-info
;; ret    : 当前函数返回类型
;; ivars  : box of (listof ivar)
;; locals : hash key -> #t（局部变量；全局不在其中）

;; ---------------------------------------------------------------------------
;; 入口

(define (typecheck-module m #:funs [imported-funs (hash)] #:globals [imported-globals (hash)])
  (define funs (make-hash))
  (for ([(k v) (in-hash imported-funs)]) (hash-set! funs k v))
  (for ([d (rt-module-defs m)] #:when (define-fun-expr? d))
    (define key (define-fun-expr-key d))
    (hash-set! funs key (fun-info key (define-fun-expr-formals d) (define-fun-expr-ret d))))

  (define globals (make-hash))
  (for ([(k t) (in-hash imported-globals)]) (hash-set! globals k t))
  (for ([d (rt-module-defs m)] #:when (define-var-expr? d))
    (hash-set! globals (define-var-expr-key d) (define-var-expr-type d)))

  (define new-defs
    (for/list ([d (rt-module-defs m)])
      (cond
        [(define-var-expr? d)
         (define ctx (tctx (hash-copy globals) funs void-type (box '()) (make-hash)))
         (define init (and (define-var-expr-init d) (check-expr ctx (define-var-expr-init d))))
         (default-ivars! ctx)
         (struct-copy define-var-expr d [init init])]
        [(define-fun-expr? d)
         (define keys (hash-copy globals))
         (define locals (make-hash))
         (for ([f (define-fun-expr-formals d)])
           (match-define (list t k _) f)
           (hash-set! keys k t)
           (hash-set! locals k #t))
         (define ctx (tctx keys funs (define-fun-expr-ret d) (box '()) locals))
         (define body (define-fun-expr-body d))
         (define checked (check-stmts ctx (begin-expr-exprs body)))
         (default-ivars! ctx)
         (define checked-fn (struct-copy define-fun-expr d [body (begin-expr #f checked (expr-src body))]))
         checked-fn]
        [else d])))
  (for ([d (in-list new-defs)]) (check-literal-ranges! d))
  (struct-copy rt-module m [defs new-defs]))

;; ---------------------------------------------------------------------------
;; IntVar 统一

(define (unify! ctx a b what)
  (define ra (ivar-resolved a))
  (define rb (ivar-resolved b))
  (cond
    [(eq? ra rb) ra]
    [(type-never? ra) rb]
    [(type-never? rb) ra]
    [(type-void? ra)
     (if (type-void? rb)
         ra
         (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb)))]
    [(type-void? rb)
     (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb))]
    [(and (ivar? ra) (ivar? rb)) (ivar-set! ra rb) rb]
    [(ivar? ra)
     (unless (check-bnum? (type->check-core rb))
       (errorf "~a: integer literal cannot be used as ~a" what (type->string rb)))
     (ivar-set! ra rb) rb]
    [(ivar? rb)
     (unless (check-bnum? (type->check-core ra))
       (errorf "~a: integer literal cannot be used as ~a" what (type->string ra)))
     (ivar-set! rb ra) ra]
    ;; Type checking compares check cores, not front-end identities.  In
    ;; particular addr and b64 are different front-end types with the same core.
    [(check-core-equal? (type->check-core ra) (type->check-core rb)) ra]
    [else (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb))]))

(define (fresh-int ctx)
  (define v (fresh-ivar))
  (set-box! (tctx-ivars ctx) (cons v (unbox (tctx-ivars ctx))))
  v)

(define (default-ivars! ctx)
  (for ([v (in-list (unbox (tctx-ivars ctx)))])
    (define r (ivar-resolved v))
    (when (ivar? r) (ivar-set! r (int-type-by-name 's64)))))

;; 期望整数 core；ivar 允许保持未约束（由 default 收口到 s64）。
;; 返回前端类型，调用方不应把检查 core 写回表达式节点。
(define (expect-int! ctx t what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r) r]
    [(check-bnum? (type->check-core r)) r]
    [else (errorf "~a: expects an integer, got ~a" what (type->string r))]))

;; pred : check-type -> boolean
(define (expect! ctx t pred what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r) (errorf "~a: cannot infer type" what)]
    [(pred (type->check-core r)) r]
    [else (errorf "~a: unexpected type ~a" what (type->string r))]))

;; Address positions give an unconstrained integer literal the front-end `addr`
;; type.  This is what makes `(field-ref #x10000000 Uart thr)` work without
;; writing `(b64->ptr #x10000000)`.
(define (expect-address! ctx t what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r)
     (ivar-set! r addr-type)
     addr-type]
    [(check-address? (type->check-core r)) r]
    [else (errorf "~a: unexpected type ~a" what (type->string r))]))

;; ---------------------------------------------------------------------------
;; 语句

(define (check-stmts ctx exprs)
  ;; 0011 §4.3：块顶层 define-var 名字先进入类型环境；
  ;; initializer / 表达式仍按源码顺序检查，读取未初始化由 core CFG 报错。
  (for ([e (in-list exprs)] #:when (define-var-expr? e))
    (hash-set! (tctx-keys ctx) (define-var-expr-key e) (define-var-expr-type e)))
  (cond
    [(null? exprs) (list (void-expr void-type #f))]
    [else (map (lambda (e) (check-expr ctx e)) exprs)]))

(define (seq-type checked)
  (if (null? checked) void-type (expr-type (last checked))))

;; ---------------------------------------------------------------------------
;; 表达式

(define (check-expr ctx e)
  (cond
    [(literal-expr? e)
     (cond
       [(exact-integer? (literal-expr-datum e)) (struct-copy literal-expr e [type (fresh-int ctx)])]
       [(boolean? (literal-expr-datum e)) (struct-copy literal-expr e [type bool-type])]
       [(and (pair? (literal-expr-datum e)) (eq? (car (literal-expr-datum e)) 'layout-ref))
        (struct-copy literal-expr e [type (int-type-by-name 'b64)])]
       [else (errorf "unsupported literal: ~a" (literal-expr-datum e))])]
    [(var-ref-expr? e)
     (define k (var-ref-expr-key e))
     (define t (hash-ref (tctx-keys ctx) k (lambda () (errorf "unbound key: ~a" k))))
     (struct-copy var-ref-expr e [type t])]
    [(void-expr? e) (struct-copy void-expr e [type void-type])]
    [(define-var-expr? e)
     (hash-set! (tctx-locals ctx) (define-var-expr-key e) #t)
     (define declared (define-var-expr-type e))
     (hash-set! (tctx-keys ctx) (define-var-expr-key e) declared)
     (define init (and (define-var-expr-init e) (check-expr ctx (define-var-expr-init e))))
     (when init (unify! ctx declared (expr-type init) "initializer"))
     (struct-copy define-var-expr e [init init])]
    [(assign-expr? e)
     (define tgt (check-lvalue ctx (assign-expr-target e)))
     (define rhs (check-expr ctx (assign-expr-rhs e)))
     (unify! ctx (expr-type tgt) (expr-type rhs) "assignment")
     (assign-expr void-type tgt rhs (expr-src e))]
    [(if-expr? e)
     (define test (check-expr ctx (if-expr-test e)))
     (expect! ctx (expr-type test) check-bool? "if test")
     (define then (check-expr ctx (if-expr-then e)))
     (define else (check-expr ctx (if-expr-else e)))
     (if-expr (join ctx (expr-type then) (expr-type else) "if branches") test then else (expr-src e))]
    [(when-expr? e)
     (define test (check-expr ctx (when-expr-test e)))
     (expect! ctx (expr-type test) check-bool? "when test")
     (when-expr void-type test (check-stmts ctx (when-expr-body e)) (expr-src e))]
    [(while-expr? e)
     (define test (check-expr ctx (while-expr-test e)))
     (expect! ctx (expr-type test) check-bool? "while test")
     (while-expr void-type test (check-stmts ctx (while-expr-body e)) (expr-src e))]
    [(begin-expr? e)
     (define checked (check-stmts ctx (begin-expr-exprs e)))
     (begin-expr (seq-type checked) checked (expr-src e))]
    [(return-expr? e)
     (define ret (tctx-ret ctx))
     (cond
       [(return-expr-value e)
        (define v (check-expr ctx (return-expr-value e)))
        (when (type-void? (ivar-resolved ret))
          (errorf "a function returning void cannot return a value"))
        (unify! ctx ret (expr-type v) "return")
        (return-expr ret v (expr-src e))]
       [else
        (unless (type-void? (ivar-resolved ret))
          (errorf "return without a value in a function returning ~a" (type->string (ivar-resolved ret))))
        (return-expr ret #f (expr-src e))])]
    [(lambda-ptr-expr? e)
     (define k (lambda-ptr-expr-target e))
     (define info (hash-ref (tctx-funs ctx) k (lambda () (errorf "lambda-ptr: unknown function: ~a" k))))
     (lambda-ptr-expr (lambda-ptr-type (map car (fun-info-formals info)) (fun-info-ret info)) k (expr-src e))]
    [(call-ptr-expr? e)
     (define target (check-expr ctx (call-ptr-expr-target e)))
     (define tt (ivar-resolved (expr-type target)))
     (unless (type-lambda-ptr? tt)
       (errorf "lambda-ptr-call target must be lambda-ptr, got ~a" (type->string tt)))
     (define params (lambda-ptr-params tt))
     (define ret (lambda-ptr-result tt))
     (define rands (for/list ([r (call-ptr-expr-rands e)]) (check-expr ctx r)))
     (unless (= (length rands) (length params))
       (errorf "lambda-ptr-call arity mismatch: ~a vs ~a" (length rands) (length params)))
     (for ([r rands] [p params])
       (unify! ctx p (expr-type r) "lambda-ptr-call argument"))
     (call-ptr-expr ret target rands (expr-src e))]
    [(call-expr? e)
     (define k (call-expr-target e))
     (define info (hash-ref (tctx-funs ctx) k (lambda () (errorf "call to unknown function: ~a" k))))
     (define formals (fun-info-formals info))
     (define rands (for/list ([r (call-expr-rands e)]) (check-expr ctx r)))
     (unless (= (length rands) (length formals))
       (errorf "arity mismatch calling ~a: ~a vs ~a" (key-name k) (length rands) (length formals)))
     (for ([r rands] [f formals])
       (unify! ctx (car f) (expr-type r) (format "argument of ~a" (key-name k))))
     (call-expr (fun-info-ret info) k rands (expr-src e))]
    [(prim-app-expr? e) (check-prim ctx e)]
    [(field-ref-expr? e)
     (define base (check-expr ctx (field-ref-expr-base e)))
     (expect-address! ctx (expr-type base) "field-ref base")
     (define st (field-ref-expr-struct e))
     (define f (struct-field st (field-ref-expr-field e)))
     (unless f (errorf "no field ~a" (field-ref-expr-field e)))
     (define ft (cadr f))
     (cond
       [(field-ref-expr-addr? e) (field-ref-expr ptr-type base st (field-ref-expr-field e) #t (expr-src e))]
       [(check-load-store? (type->check-core ft))
        (field-ref-expr ft base st (field-ref-expr-field e) #f (expr-src e))]
       [else (errorf "field-ref on aggregate field ~a; use field-addr" (field-ref-expr-field e))])]
    [(index-ref-expr? e)
     (define base (check-expr ctx (index-ref-expr-base e)))
     (expect-address! ctx (expr-type base) "index-ref base")
     (define idx (check-expr ctx (index-ref-expr-index e)))
     (unify! ctx (int-type-by-name 'b64) (expr-type idx) "index-ref index")
     (define at (index-ref-expr-elem-type e))
     (define et (array-elem at))
     (cond
       [(index-ref-expr-addr? e) (index-ref-expr ptr-type base at idx #t (expr-src e))]
       [(check-load-store? (type->check-core et)) (index-ref-expr et base at idx #f (expr-src e))]
       [else (errorf "index-ref on aggregate element; use index-addr")])]
    [(trap-expr? e) (trap-expr never-type (trap-expr-code e) (expr-src e))]
    [(asm-expr? e) (check-asm e)]
    [else (errorf "cannot typecheck: ~a" e)]))

(define (join ctx a b what)
  (define ra (ivar-resolved a))
  (define rb (ivar-resolved b))
  (cond
    [(type-never? ra) rb]
    [(type-never? rb) ra]
    [(or (ivar? ra) (ivar? rb)) (unify! ctx ra rb what)]
    [(check-core-equal? (type->check-core ra) (type->check-core rb)) ra]
    [(type-void? ra) (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]
    [(type-void? rb) (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]
    [else (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]))

(define (check-lvalue ctx e)
  (cond
    [(var-ref-expr? e) (check-expr ctx e)]
    [(field-ref-expr? e) (check-expr ctx e)]
    [(index-ref-expr? e) (check-expr ctx e)]
    [else (errorf "not an assignable place: ~a" e)]))

;; ---------------------------------------------------------------------------
;; asm（07 §5）：结果类型取第一个 out/inout 绑定的类型

(define (check-asm e)
  (define out (findf (lambda (b) (memq (cadr b) '(out inout))) (asm-expr-bind e)))
  (asm-expr (if out (cadddr out) void-type) (asm-expr-bind e) (asm-expr-effects e)
            (asm-expr-instrs e) (asm-expr-src e)))

;; ---------------------------------------------------------------------------
;; 原语（06 §1.2）

(define (check-prim ctx e)
  (define prim (prim-app-expr-prim e))
  (define rands (prim-app-expr-rands e))
  (define (checked) (map (lambda (r) (check-expr ctx r)) rands))
  (define (same-int what)
    (define rs (checked))
    (define t (unify! ctx (expr-type (car rs)) (expr-type (cadr rs)) what))
    (prim-app-expr (expect-int! ctx t what) prim rs (expr-src e)))
  (case prim
    [(+ - * band bor bxor) (same-int prim)]
    [(/ rem)
     (define rs (checked))
     (define t (unify! ctx (expr-type (car rs)) (expr-type (cadr rs)) prim))
     (define rt (expect-int! ctx t prim))
     ;; 编译器只做静态可判定的事：literal 0 除数直接报错；
     ;; 其它除零/INT_MIN/-1 交给运行期（0016）。
     (when (and (literal-expr? (cadr rs))
                (eqv? (literal-expr-datum (cadr rs)) 0))
       (errorf "~a: division by zero is statically determined" prim))
     (prim-app-expr rt prim rs (expr-src e))]
    [(neg bnot)
     (define rs (checked))
     (prim-app-expr (expect-int! ctx (expr-type (car rs)) prim) prim rs (expr-src e))]
    [(shl shr sar)
     (define rs (checked))
     (define t (expect-int! ctx (expr-type (car rs)) prim))
     (unify! ctx (int-type-by-name 'b64) (expr-type (cadr rs)) prim)
     (prim-app-expr t prim rs (expr-src e))]
    [(= != < <= > >=)
     (define rs (checked))
     (define a (ivar-resolved (expr-type (car rs))))
     (define b (ivar-resolved (expr-type (cadr rs))))
     (cond
       [(or (ivar? a) (ivar? b)) (unify! ctx a b prim)]
       [(and (check-bnum? (type->check-core a))
             (check-bnum? (type->check-core b)))
        (unify! ctx a b prim)]
       [else (errorf "~a: cannot compare ~a and ~a" prim (type->string a) (type->string b))])
     (prim-app-expr bool-type prim rs (expr-src e))]
    [(land lor lnot)
     (define rs (checked))
     (for ([r rs]) (expect! ctx (expr-type r) check-bool? prim))
     (prim-app-expr bool-type prim rs (expr-src e))]
    [(ptr-add ptr-sub)
     (define rs (checked))
     (expect-address! ctx (expr-type (car rs)) prim)
     (unify! ctx (int-type-by-name 'b64) (expr-type (cadr rs)) prim)
     ;; Preserve the left operand's front-end type (addr or b64).
     (prim-app-expr (expr-type (car rs)) prim rs (expr-src e))]
    [(ptr-diff)
     (define rs (checked))
     (for ([r rs]) (expect-address! ctx (expr-type r) prim))
     (prim-app-expr (int-type-by-name 's64) prim rs (expr-src e))]
    [(ptr-null) (prim-app-expr addr-type prim '() (expr-src e))]
    [(ptr-null?)
     (define rs (checked))
     (expect-address! ctx (expr-type (car rs)) prim)
     (prim-app-expr bool-type prim rs (expr-src e))]
    [(get-addr)
     (define rs (checked))
     (prim-app-expr addr-type prim rs (expr-src e))]
    [(sizeof alignof array-bytes)
     (prim-app-expr (int-type-by-name 'b64) prim rands (expr-src e))]
    [(offsetof)
     (prim-app-expr (int-type-by-name 'b64) prim rands (expr-src e))]
    [(truncate zext sext bitcast)
     ;; 第一参数是目标类型；转换的宽度/符号关系按 check core 检查。
     (define target (car rands))
     (define tc (and (type? target) (type->check-core target)))
     (unless (and tc (check-bnum? tc))
       (errorf "~a: target must be an integer-compatible type, got ~a"
               prim (if (type? target) (type->string target) target)))
     (define v (check-expr ctx (cadr rands)))
     (define vt0 (ivar-resolved (expr-type v)))
     (define vt
       (cond
         [(ivar? vt0)
          (case prim
            [(truncate)
             (define t (int-type-by-name 's64))
             (ivar-set! vt0 t)
             t]
            [(bitcast)
             ;; 同宽重解释：literal 可以直接成为目标类型。
             (ivar-set! vt0 target)
             target]
            [else
             (errorf "~a: source type must be explicit (unconstrained literal)" prim)])]
         [(check-bnum? (type->check-core vt0)) vt0]
         [else (errorf "~a: source must be an integer, got ~a" prim (type->string vt0))]))
     (define vc (type->check-core vt))
     (define tw (check-bnum-width tc))
     (define sw (check-bnum-width vc))
     (case prim
       [(truncate)
        (unless (<= tw sw)
          (errorf "truncate: target ~a is wider than source ~a"
                  (type->string target) (type->string vt)))]
       [(zext)
        (when (check-bnum-signed? vc)
          (errorf "zext: source must be unsigned, got ~a" (type->string vt)))
        (unless (> tw sw)
          (errorf "zext: target ~a must be wider than source ~a"
                  (type->string target) (type->string vt)))]
       [(sext)
        (unless (check-bnum-signed? vc)
          (errorf "sext: source must be signed, got ~a" (type->string vt)))
        (unless (> tw sw)
          (errorf "sext: target ~a must be wider than source ~a"
                  (type->string target) (type->string vt)))]
       [(bitcast)
        (unless (= tw sw)
          (errorf "bitcast: target ~a and source ~a must have the same width"
                  (type->string target) (type->string vt)))])
     (prim-app-expr target prim (list target v) (expr-src e))]
    [(ptr->b64)
     (define rs (checked))
     (expect-address! ctx (expr-type (car rs)) prim)
     (prim-app-expr (int-type-by-name 'b64) prim rs (expr-src e))]
    [(b64->ptr)
     (define rs (checked))
     (unify! ctx (int-type-by-name 'b64) (expr-type (car rs)) prim)
     (prim-app-expr addr-type prim rs (expr-src e))]
    [(make-foreign)
     (define rs (checked))
     (expect-address! ctx (expr-type (car rs)) prim)
     (prim-app-expr val-type prim rs (expr-src e))]
    [(foreign?)
     (define rs (checked))
     (expect! ctx (expr-type (car rs)) check-value? prim)
     (prim-app-expr bool-type prim rs (expr-src e))]
    [(value-tag)
     (define rs (checked))
     (expect! ctx (expr-type (car rs)) check-value? prim)
     (prim-app-expr (int-type-by-name 'b8) prim rs (expr-src e))]
    [(foreign-ptr unsafe-borrow)
     (define rs (checked))
     (expect! ctx (expr-type (car rs)) check-value? prim)
     (prim-app-expr addr-type prim rs (expr-src e))]
    [(object-as-layout layout-as-object)
     (define base (check-expr ctx (car rands)))
     (expect-address! ctx (expr-type base) prim)
     (prim-app-expr addr-type prim (list base (cadr rands)) (expr-src e))]
    [(load)
     ;; (load τ p off)：τ 决定宽度；只允许标量/addr/lambda-ptr，聚合与 val 走别的路径。
     (define target (car rands))
     (unless (and (type? target)
                  (check-load-store? (type->check-core target)))
       (errorf "load: element type must be scalar, addr, or lambda-ptr, got ~a"
               (if (type? target) (type->string target) target)))
     (define p (check-expr ctx (cadr rands)))
     (expect-address! ctx (expr-type p) "load base")
     (define off (check-expr ctx (caddr rands)))
     (unify! ctx (int-type-by-name 'b64) (expr-type off) "load offset")
     (prim-app-expr target prim (list target p off) (expr-src e))]
    [(store)
     ;; (store τ p off v)：τ 决定宽度；值必须同型。
     (define target (car rands))
     (unless (and (type? target)
                  (check-load-store? (type->check-core target)))
       (errorf "store: element type must be scalar, addr, or lambda-ptr, got ~a"
               (if (type? target) (type->string target) target)))
     (define p (check-expr ctx (cadr rands)))
     (expect-address! ctx (expr-type p) "store base")
     (define off (check-expr ctx (caddr rands)))
     (unify! ctx (int-type-by-name 'b64) (expr-type off) "store offset")
     (define v (check-expr ctx (cadddr rands)))
     (unify! ctx target (expr-type v) "store value")
     (prim-app-expr void-type prim (list target p off v) (expr-src e))]
    [else (errorf "unknown primitive: ~a" prim)]))


;; ---------------------------------------------------------------------------
;; 属性收口后的 literal 范围检查
;;
;; literal 先由上下文推断成某个 bnum；这里再检查它的值是否真的能放进该
;; width + signedness。显式 truncate/bitcast 仍可用于“故意截断”。

(define (literal-fits? v c)
  (define w (check-bnum-width c))
  (if (check-bnum-signed? c)
      (let ([half (expt 2 (sub1 w))])
        (and (>= v (- half)) (< v half)))
      (and (>= v 0) (< v (expt 2 w)))))

(define (check-literal-ranges! e)
  (cond
    [(literal-expr? e)
     (define d (literal-expr-datum e))
     (define t (ivar-resolved (expr-type e)))
     (define c (and (not (ivar? t)) (type->check-core t)))
     (when (and (exact-integer? d)
                c
                (check-bnum? c)
                (not (literal-fits? d c)))
       (errorf "literal ~a does not fit ~a" d (type->string t)))]
    [(define-var-expr? e)
     (define init (define-var-expr-init e))
     (when init (check-literal-ranges! init))]
    [(define-fun-expr? e)
     (check-literal-ranges! (define-fun-expr-body e))]
    [(assign-expr? e)
     (check-literal-ranges! (assign-expr-target e))
     (check-literal-ranges! (assign-expr-rhs e))]
    [(if-expr? e)
     (check-literal-ranges! (if-expr-test e))
     (check-literal-ranges! (if-expr-then e))
     (check-literal-ranges! (if-expr-else e))]
    [(when-expr? e)
     (check-literal-ranges! (when-expr-test e))
     (for-each check-literal-ranges! (when-expr-body e))]
    [(while-expr? e)
     (check-literal-ranges! (while-expr-test e))
     (for-each check-literal-ranges! (while-expr-body e))]
    [(return-expr? e)
     (define v (return-expr-value e))
     (when v (check-literal-ranges! v))]
    [(begin-expr? e)
     (for-each check-literal-ranges! (begin-expr-exprs e))]
    [(call-expr? e)
     (for-each check-literal-ranges! (call-expr-rands e))]
    [(call-ptr-expr? e)
     (check-literal-ranges! (call-ptr-expr-target e))
     (for-each check-literal-ranges! (call-ptr-expr-rands e))]
    [(prim-app-expr? e)
     ;; rands 里可能混有类型实参；expr-type 返回 #f 的跳过。
     (for-each (lambda (r) (when (expr-type r) (check-literal-ranges! r)))
               (prim-app-expr-rands e))]
    [(field-ref-expr? e)
     (check-literal-ranges! (field-ref-expr-base e))]
    [(index-ref-expr? e)
     (check-literal-ranges! (index-ref-expr-base e))
     (check-literal-ranges! (index-ref-expr-index e))]
    [else (void)]))
