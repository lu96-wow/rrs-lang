#lang racket/base

;; core-expr → flow-core（ANF + 基本块）（0011 §10.1）
;;
;; 目标：
;;   - 控制形式（if/while/begin/return/trap）显式化成块和终结指令；
;;   - 子表达式先求值到 atom（var/lit/void），再进入语句；
;;   - 函数体最后的表达式按隐式 return 收口。
;;
;; 本层不做类型检查、不做定值分析、不做尾调用标记。

(provide (struct-out flow-code)
         (struct-out f-block)
         (struct-out f-define)
         (struct-out f-set)
         (struct-out f-eval)
         (struct-out f-lvar)
         (struct-out f-lfield)
         (struct-out f-lindex)
         (struct-out f-call)
         (struct-out f-lambda-ptr)
         (struct-out f-call-ptr)
         (struct-out f-prim)
         (struct-out f-field)
         (struct-out f-index)
         (struct-out f-asm)
         (struct-out f-var)
         (struct-out f-lit)
         (struct-out f-void)
         (struct-out f-jump)
         (struct-out f-branch)
         (struct-out f-return)
         (struct-out f-trap)
         (struct-out f-tailcall)
         (struct-out f-tailcall-ptr)
         flow-function
         atom?)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "./model.rkt")

(define (errorf fmt . args) (apply error 'rt-flow fmt args))

;; ---------------------------------------------------------------------------
;; flow-core 数据

(struct flow-code (formals ret blocks entry locals) #:transparent)
;; locals : 函数体内所有局部 key（formals + 所有 define-var，含不可达声明）
(struct f-block (id stmts term) #:transparent)

(struct f-define (key type init) #:transparent)      ; init : atom | #f
(struct f-set (target value) #:transparent)
(struct f-eval (expr dst) #:transparent) ; dst : f-var | #f

(struct f-lvar (key type) #:transparent)
(struct f-lfield (base struct field) #:transparent)
(struct f-lindex (base array idx) #:transparent)

(struct f-call (type target rands) #:transparent)
(struct f-lambda-ptr (type target) #:transparent)
(struct f-call-ptr (type target rands) #:transparent)
(struct f-prim (type prim rands) #:transparent)
(struct f-field (type base struct field addr?) #:transparent)
(struct f-index (type base array idx addr?) #:transparent)
(struct f-asm (type bind effects instrs) #:transparent)

(struct f-var (key type) #:transparent)
(struct f-lit (datum type) #:transparent)
(struct f-void () #:transparent)

(struct f-jump (id) #:transparent)
(struct f-branch (cond then else) #:transparent)
(struct f-return (value) #:transparent)              ; value : atom | #f
(struct f-trap (code) #:transparent)
(struct f-tailcall (type target rands) #:transparent)
(struct f-tailcall-ptr (type target rands) #:transparent)

(define (atom? a) (or (f-var? a) (f-lit? a) (f-void? a)))

;; ---------------------------------------------------------------------------
;; builder 内部用反序累加，push/finish 时再 reverse；避免每条指令 append。
(struct fb (id stmts-rev term blocks-rev next) #:mutable)

(define (make-fb) (fb 0 '() #f '() 1))

(define (new-id! b)
  (begin0 (fb-next b) (set-fb-next! b (add1 (fb-next b)))))

(define (emit! b s)
  (when (fb-term b) (errorf "emit after terminator"))
  (set-fb-stmts-rev! b (cons s (fb-stmts-rev b))))

(define (terminate! b t)
  (when (fb-term b) (errorf "duplicate terminator"))
  (set-fb-term! b t))

(define (push-current! b)
  (define term (fb-term b))
  (unless term (errorf "unterminated block"))
  (set-fb-blocks-rev!
   b (cons (f-block (fb-id b) (reverse (fb-stmts-rev b)) term)
           (fb-blocks-rev b))))

(define (start-block! b id)
  (unless (fb-term b) (errorf "starting block before terminator"))
  (push-current! b)
  (set-fb-id! b id)
  (set-fb-stmts-rev! b '())
  (set-fb-term! b #f))

(define (finish! b)
  (unless (fb-term b) (errorf "unterminated block"))
  (push-current! b)
  (reverse (fb-blocks-rev b)))

;; ---------------------------------------------------------------------------
;; 小工具

(define (resolved-type t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

(define (expr-type* e) (resolved-type (expr-type e)))

(define (temp! type name)
  (f-var (make-key name) (resolved-type type)))

(define (void-temp) (f-void))

(define (value-temp! type name)
  (define t (resolved-type type))
  (if (or (type-void? t) (type-never? t))
      (void-temp)
      (temp! t name)))

(define (dst-of a) (and (f-var? a) a))

;; ---------------------------------------------------------------------------
;; 入口

(define (collect-declared-keys e)
  (define acc (make-hasheq))
  (define (walk e)
    (cond
      [(define-var-expr? e)
       (hash-set! acc (define-var-expr-key e) #t)
       (when (define-var-expr-init e) (walk (define-var-expr-init e)))]
      [(assign-expr? e) (walk (assign-expr-target e)) (walk (assign-expr-rhs e))]
      [(if-expr? e) (walk (if-expr-test e)) (walk (if-expr-then e)) (walk (if-expr-else e))]
      [(when-expr? e) (walk (when-expr-test e)) (for-each walk (when-expr-body e))]
      [(while-expr? e) (walk (while-expr-test e)) (for-each walk (while-expr-body e))]
      [(return-expr? e) (when (return-expr-value e) (walk (return-expr-value e)))]
      [(begin-expr? e) (for-each walk (begin-expr-exprs e))]
      [(call-expr? e) (for-each walk (call-expr-rands e))]
      [(lambda-ptr-expr? e) (void)]
      [(call-ptr-expr? e) (walk (call-ptr-expr-target e)) (for-each walk (call-ptr-expr-rands e))]
      [(prim-app-expr? e)
       (for-each (lambda (r) (unless (or (type? r) (symbol? r)) (walk r)))
                 (prim-app-expr-rands e))]
      [(field-ref-expr? e) (walk (field-ref-expr-base e))]
      [(index-ref-expr? e) (walk (index-ref-expr-base e)) (walk (index-ref-expr-index e))]
      [(trap-expr? e) (walk (trap-expr-code e))]
      [else (void)]))
  (walk e)
  (hash-keys acc))

;; A constant `cond` has already been expanded to nested `if`s and its tests
;; were folded to literal booleans by `optimize.rkt`.  Turning a constant
;; branch into a jump makes the dead successor unreachable; `core-cfg` then
;; prunes those blocks before lowering.  The block order itself is untouched,
;; so non-constant branches still satisfy the then-fallthrough invariant.
(define (fold-constant-branch term)
  (match term
    [(f-branch (? f-lit? c) then else)
     (cond
       [(eq? (f-lit-datum c) #t) (f-jump then)]
       [(eq? (f-lit-datum c) #f) (f-jump else)]
       [else term])]
    [_ term]))

(define (fold-constant-branches blocks)
  (for/list ([b (in-list blocks)])
    (struct-copy f-block b [term (fold-constant-branch (f-block-term b))])))

(define (flow-function d)
  (define b (make-fb))
  (define body (define-fun-expr-body d))
  (define ret (resolved-type (define-fun-expr-ret d)))
  (flow-tail b body ret)
  (define blocks (fold-constant-branches (finish! b)))
  (define formals (define-fun-expr-formals d))
  (flow-code formals
             (define-fun-expr-ret d)
             blocks
             (f-block-id (car blocks))
             (append (map cadr formals) (collect-declared-keys body))))

;; ---------------------------------------------------------------------------
;; 尾位置

(define (flow-tail b e ret)
  (cond
    [(if-expr? e)
     (define test (flow-expr b (if-expr-test e)))
     (define then-id (new-id! b))
     (define else-id (new-id! b))
     (terminate! b (f-branch test then-id else-id))
     (start-block! b then-id)
     (flow-tail b (if-expr-then e) ret)
     (start-block! b else-id)
     (flow-tail b (if-expr-else e) ret)
     (f-void)]
    [(begin-expr? e)
     (flow-tail-exprs b (begin-expr-exprs e) ret)]
    [(return-expr? e) (flow-return b e)]
    [(trap-expr? e) (flow-trap b e)]
    [(call-expr? e) (flow-tailcall b e)]
    [(call-ptr-expr? e) (flow-tailcall-ptr b e)]
    [(while-expr? e)
     (define v (flow-expr b e))
     (flow-tail-value b ret v)]
    [else
     (define v (flow-expr b e))
     (flow-tail-value b ret v)]))

(define (flow-tail-exprs b es ret)
  (cond
    [(null? es) (flow-tail-value b ret (f-void))]
    [(fb-term b) (f-void)]
    [(null? (cdr es))
     (flow-tail b (car es) ret)]
    [else
     (flow-expr b (car es))
     (flow-tail-exprs b (cdr es) ret)]))

(define (flow-tail-value b ret v)
  (cond
    ;; never 函数没有合法 return；尾位置落空视为不可达的 trap。
    ;; 这样 `(define-fun trap () never (while #t 0))` 也能通过 CFG。
    [(type-never? ret)
     (terminate! b (f-trap (f-lit 0 (int-type-by-name 's64))))
     (f-void)]
    [else
     (terminate! b (f-return (if (type-void? ret) #f v)))
     (f-void)]))

(define (flow-tailcall b e)
  (define rands (for/list ([r (call-expr-rands e)]) (flow-expr b r)))
  (terminate! b (f-tailcall (expr-type* e) (call-expr-target e) rands))
  (f-void))

(define (flow-tailcall-ptr b e)
  (define target (flow-expr b (call-ptr-expr-target e)))
  (define rands (for/list ([r (call-ptr-expr-rands e)]) (flow-expr b r)))
  (terminate! b (f-tailcall-ptr (expr-type* e) target rands))
  (f-void))

;; ---------------------------------------------------------------------------
;; 表达式

(define (flow-expr b e)
  (cond
    [(literal-expr? e) (f-lit (literal-expr-datum e) (expr-type* e))]
    [(var-ref-expr? e) (f-var (var-ref-expr-key e) (expr-type* e))]
    [(void-expr? e) (f-void)]
    [(define-var-expr? e) (flow-define b e)]
    [(assign-expr? e) (flow-assign b e)]
    [(if-expr? e) (flow-if b e)]
    [(when-expr? e) (flow-when b e)]
    [(while-expr? e) (flow-while b e)]
    [(begin-expr? e) (flow-exprs b (begin-expr-exprs e))]
    [(return-expr? e) (flow-return b e)]
    [(trap-expr? e) (flow-trap b e)]
    [(call-expr? e) (flow-call b e)]
    [(lambda-ptr-expr? e) (flow-lambda-ptr b e)]
    [(call-ptr-expr? e) (flow-call-ptr b e)]
    [(prim-app-expr? e) (flow-prim b e)]
    [(field-ref-expr? e) (flow-field b e)]
    [(index-ref-expr? e) (flow-index b e)]
    [(asm-expr? e) (flow-asm b e)]
    [else (errorf "cannot flow: ~a" e)]))

(define (flow-exprs b es)
  (cond
    [(null? es) (f-void)]
    [(fb-term b) (f-void)]
    [else
     (define v (flow-expr b (car es)))
     (if (null? (cdr es)) v (flow-exprs b (cdr es)))]))

(define (flow-define b e)
  (define init (and (define-var-expr-init e)
                    (flow-expr b (define-var-expr-init e))))
  (emit! b (f-define (define-var-expr-key e)
                     (resolved-type (define-var-expr-type e))
                     init))
  (f-void))

(define (flow-assign b e)
  (define rhs (flow-expr b (assign-expr-rhs e)))
  (define target (assign-expr-target e))
  (define lv
    (cond
      [(var-ref-expr? target)
       (f-lvar (var-ref-expr-key target) (expr-type* target))]
      [(field-ref-expr? target)
       (define base (flow-expr b (field-ref-expr-base target)))
       (f-lfield base
                 (field-ref-expr-struct target)
                 (field-ref-expr-field target))]
      [(index-ref-expr? target)
       (define base (flow-expr b (index-ref-expr-base target)))
       (define idx (flow-expr b (index-ref-expr-index target)))
       (f-lindex base (index-ref-expr-elem-type target) idx)]
      [else (errorf "bad assign target: ~a" target)]))
  (emit! b (f-set lv rhs))
  (f-void))

(define (flow-if b e)
  (define test (flow-expr b (if-expr-test e)))
  (define result-type (expr-type* e))
  (define result (value-temp! result-type "if"))
  (when (f-var? result)
    (emit! b (f-define (f-var-key result) (f-var-type result) #f)))
  (define then-id (new-id! b))
  (define else-id (new-id! b))
  (define join-id (new-id! b))
  (terminate! b (f-branch test then-id else-id))

  (start-block! b then-id)
  (define tv (flow-expr b (if-expr-then e)))
  (unless (fb-term b)
    (when (f-var? result) (emit! b (f-set (f-lvar (f-var-key result) (f-var-type result)) tv)))
    (terminate! b (f-jump join-id)))

  (start-block! b else-id)
  (define ev (flow-expr b (if-expr-else e)))
  (unless (fb-term b)
    (when (f-var? result) (emit! b (f-set (f-lvar (f-var-key result) (f-var-type result)) ev)))
    (terminate! b (f-jump join-id)))

  (start-block! b join-id)
  result)

(define (flow-when b e)
  (define test (flow-expr b (when-expr-test e)))
  (define body-id (new-id! b))
  (define exit-id (new-id! b))
  (terminate! b (f-branch test body-id exit-id))

  (start-block! b body-id)
  (flow-exprs b (when-expr-body e))
  (unless (fb-term b) (terminate! b (f-jump exit-id)))

  (start-block! b exit-id)
  (f-void))

(define (flow-while b e)
  (define head-id (new-id! b))
  (define body-id (new-id! b))
  (define exit-id (new-id! b))
  (terminate! b (f-jump head-id))

  (start-block! b head-id)
  (define test (flow-expr b (while-expr-test e)))
  (terminate! b (f-branch test body-id exit-id))

  (start-block! b body-id)
  (flow-exprs b (while-expr-body e))
  (unless (fb-term b) (terminate! b (f-jump head-id)))

  (start-block! b exit-id)
  (f-void))

(define (flow-return b e)
  (define rv (return-expr-value e))
  (cond
    [(call-expr? rv) (flow-tailcall b rv)]
    [(call-ptr-expr? rv) (flow-tailcall-ptr b rv)]
    [else
     (define v (and rv (flow-expr b rv)))
     (terminate! b (f-return v))
     (f-void)]))

(define (flow-trap b e)
  (define code (flow-expr b (trap-expr-code e)))
  (terminate! b (f-trap code))
  (f-void))

(define (flow-call b e)
  (define rands (for/list ([r (call-expr-rands e)]) (flow-expr b r)))
  (define result (value-temp! (expr-type* e) "call"))
  (emit! b (f-eval (f-call (expr-type* e) (call-expr-target e) rands) (dst-of result)))
  result)

(define (flow-lambda-ptr b e)
  (define result (value-temp! (expr-type* e) "lptr"))
  (emit! b (f-eval (f-lambda-ptr (expr-type* e) (lambda-ptr-expr-target e)) (dst-of result)))
  result)

(define (flow-call-ptr b e)
  (define target (flow-expr b (call-ptr-expr-target e)))
  (define rands (for/list ([r (call-ptr-expr-rands e)]) (flow-expr b r)))
  (define result (value-temp! (expr-type* e) "call*"))
  (emit! b (f-eval (f-call-ptr (expr-type* e) target rands) (dst-of result)))
  result)

(define (flow-prim b e)
  (define rands
    (for/list ([r (prim-app-expr-rands e)])
      (if (or (type? r) (symbol? r)) r (flow-expr b r))))
  (define result (value-temp! (expr-type* e) "prim"))
  (emit! b (f-eval (f-prim (expr-type* e) (prim-app-expr-prim e) rands) (dst-of result)))
  result)

(define (flow-field b e)
  (define base (flow-expr b (field-ref-expr-base e)))
  (define result (value-temp! (expr-type* e) "field"))
  (emit! b (f-eval (f-field (expr-type* e) base
                            (field-ref-expr-struct e)
                            (field-ref-expr-field e)
                            (field-ref-expr-addr? e))
                   (dst-of result)))
  result)

(define (flow-index b e)
  (define base (flow-expr b (index-ref-expr-base e)))
  (define idx (flow-expr b (index-ref-expr-index e)))
  (define result (value-temp! (expr-type* e) "index"))
  (emit! b (f-eval (f-index (expr-type* e) base
                            (index-ref-expr-elem-type e) idx
                            (index-ref-expr-addr? e))
                   (dst-of result)))
  result)

(define (flow-asm b e)
  (define result (value-temp! (expr-type* e) "asm"))
  (emit! b (f-eval (f-asm (expr-type* e)
                          (asm-expr-bind e)
                          (asm-expr-effects e)
                          (asm-expr-instrs e))
                   (dst-of result)))
  result)
