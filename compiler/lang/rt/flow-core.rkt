#lang racket/base
(require "../../types/api.rkt")

;; core-expr → flow-core（ANF + 基本块）（0011 §10.1）
;;
;; 目标：
;;   - 控制形式（if/while/begin/return）显式化成块和终结指令；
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
         (struct-out f-lderef)
         (struct-out f-call)
         (struct-out f-lambda-ptr)
         (struct-out f-prim)
         (struct-out f-field)
         (struct-out f-index)
         (struct-out f-zero)
         (struct-out f-deref)
         (struct-out f-addr-of)
         (struct-out f-asm)
         (struct-out f-var)
         (struct-out f-lit)
         (struct-out f-void)
         (struct-out f-jump)
         (struct-out f-branch)
         (struct-out f-return)
         (struct-out f-tailcall)
         flow-function
         f-src
         atom?)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "core-expr.rkt")

(define (errorf fmt . args) (apply error 'rt-flow fmt args))

;; ---------------------------------------------------------------------------
;; flow-core 数据

(struct flow-code (formals ret blocks entry locals) #:transparent)
;; locals : 函数体内所有局部 key（formals + 所有 define-var，含不可达声明）
(struct f-block (id stmts term src) #:transparent)

;; 每条 stmt / term 都带 source（design/notes/srcloc-mapping.md）。
(struct f-define (key type init src) #:transparent)      ; init : atom | #f
(struct f-set (target value src) #:transparent)
(struct f-eval (expr dst src) #:transparent) ; dst : f-var | #f

(struct f-lvar (key type src) #:transparent)
(struct f-lfield (base struct field src) #:transparent)
(struct f-lindex (base array idx src) #:transparent)
(struct f-lderef (ptr type src) #:transparent)

(struct f-call (type target rands src) #:transparent)
(struct f-lambda-ptr (type target src) #:transparent)
(struct f-prim (type prim rands src) #:transparent)
(struct f-field (type base struct field addr? src) #:transparent)
(struct f-index (type base array idx addr? src) #:transparent)
(struct f-zero (type src) #:transparent)
;; f-deref is a place/atom: the pointee type is `type`, `ptr` is the pointer atom.
(struct f-deref (type ptr src) #:transparent)
;; f-addr-of holds an lvalue place (f-lvar/f-lfield/f-lindex/f-lderef).
(struct f-addr-of (type place src) #:transparent)
(struct f-asm (type bind effects instrs src) #:transparent)

(struct f-var (key type src) #:transparent)
(struct f-lit (datum type src) #:transparent)
(struct f-void (src) #:transparent)

(struct f-jump (id src) #:transparent)
(struct f-branch (cond then else src) #:transparent)
(struct f-return (value src) #:transparent)              ; value : atom | #f
(struct f-tailcall (type target rands src) #:transparent)

(define (atom? a)
  (or (f-var? a) (f-lit? a) (f-void? a) (f-deref? a) (f-addr-of? a)))

(define (f-src s)
  (cond
    [(f-define? s) (f-define-src s)]
    [(f-set? s) (f-set-src s)]
    [(f-eval? s) (f-eval-src s)]
    [(f-lvar? s) (f-lvar-src s)]
    [(f-lfield? s) (f-lfield-src s)]
    [(f-lindex? s) (f-lindex-src s)]
    [(f-lderef? s) (f-lderef-src s)]
    [(f-call? s) (f-call-src s)]
    [(f-lambda-ptr? s) (f-lambda-ptr-src s)]
    [(f-prim? s) (f-prim-src s)]
    [(f-field? s) (f-field-src s)]
    [(f-index? s) (f-index-src s)]
    [(f-zero? s) (f-zero-src s)]
    [(f-deref? s) (f-deref-src s)]
    [(f-addr-of? s) (f-addr-of-src s)]
    [(f-asm? s) (f-asm-src s)]
    [(f-var? s) (f-var-src s)]
    [(f-lit? s) (f-lit-src s)]
    [(f-void? s) (f-void-src s)]
    [(f-jump? s) (f-jump-src s)]
    [(f-branch? s) (f-branch-src s)]
    [(f-return? s) (f-return-src s)]
    [(f-tailcall? s) (f-tailcall-src s)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; builder 内部用反序累加，push/finish 时再 reverse；避免每条指令 append。
(struct fb (id stmts-rev term blocks-rev next src) #:mutable)

(define (make-fb) (fb 0 '() #f '() 1 #f))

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
   b (cons (f-block (fb-id b) (reverse (fb-stmts-rev b)) term
                    (synthetic-source (current-src)))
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
;; source：进入一个表达式时设置，退出时恢复；没有 source 的宏生成节点继承外层。

(define current-src (make-parameter #f))

(define (with-expr-src e thunk)
  (parameterize ([current-src (or (expr-src e) (current-src))])
    (thunk)))

(define (derived-src) (derived-source (current-src)))

;; ---------------------------------------------------------------------------
;; 小工具

(define (resolved-type t)
  (define r (ivar-resolved t))
  (if (ivar? r) (int-type-by-name 's64) r))

(define (expr-type* e) (resolved-type (expr-type e)))

(define (temp! type name)
  (f-var (make-key name) (resolved-type type) (current-src)))

(define (void-temp) (f-void (current-src)))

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
      [(deref-expr? e) (walk (deref-expr-base e))]
      [(addr-of-expr? e) (walk (addr-of-expr-place e))]
      [(make-expr? e) (for-each (lambda (x) (walk (cdr x))) (make-expr-fields e))]
      [(zero-expr? e) (void)]
      [(array-of-expr? e) (for-each walk (array-of-expr-exprs e))]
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
    [(f-branch (? f-lit? c) then else _)
     (define src (f-branch-src term))
     (cond
       [(eq? (f-lit-datum c) #t) (f-jump then src)]
       [(eq? (f-lit-datum c) #f) (f-jump else src)]
       [else term])]
    [_ term]))

(define (fold-constant-branches blocks)
  (for/list ([b (in-list blocks)])
    (struct-copy f-block b [term (fold-constant-branch (f-block-term b))])))

(define (flow-function d)
  (define b (make-fb))
  (define body (define-fun-expr-body d))
  (define ret (resolved-type (define-fun-expr-ret d)))
  (define blocks
    (parameterize ([current-src (or (define-fun-expr-src d) (expr-src body))])
      (flow-tail b body ret)
      (fold-constant-branches (finish! b))))
  (define formals (define-fun-expr-formals d))
  (flow-code formals
             (define-fun-expr-ret d)
             blocks
             (f-block-id (car blocks))
             (append (map cadr formals) (collect-declared-keys body))))

;; ---------------------------------------------------------------------------
;; 尾位置

(define (flow-tail b e ret)
  (with-expr-src e (lambda () (flow-tail* b e ret))))

(define (flow-tail* b e ret)
  (cond
    [(if-expr? e)
     (define test (flow-expr b (if-expr-test e)))
     (define then-id (new-id! b))
     (define else-id (new-id! b))
     (terminate! b (f-branch test then-id else-id (current-src)))
     (start-block! b then-id)
     (flow-tail b (if-expr-then e) ret)
     (start-block! b else-id)
     (flow-tail b (if-expr-else e) ret)
     (f-void (current-src))]
    [(begin-expr? e)
     (flow-tail-exprs b (begin-expr-exprs e) ret)]
    [(return-expr? e) (flow-return b e)]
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
    [(null? es) (flow-tail-value b ret (f-void (current-src)))]
    [(fb-term b) (f-void (current-src))]
    [(null? (cdr es))
     (flow-tail b (car es) ret)]
    [else
     (flow-expr b (car es))
     (flow-tail-exprs b (cdr es) ret)]))

(define (flow-tail-value b ret v)
  (cond
    ;; never 函数没有合法 return；尾位置落空表示编译器无法证明发散。
    ;; rt 没有语言级 trap：生成一个不可达自旋块，保持 CFG 完整。
    [(type-never? ret)
     (define dead-id (new-id! b))
     (terminate! b (f-jump dead-id (derived-src)))
     (start-block! b dead-id)
     (terminate! b (f-jump dead-id (derived-src)))
     (f-void (current-src))]
    [else
     (terminate! b (f-return (if (type-void? ret) #f v) (current-src)))
     (f-void (current-src))]))

(define (flow-tailcall b e)
  (define rands (for/list ([r (call-expr-rands e)]) (flow-expr b r)))
  (terminate! b (f-tailcall (expr-type* e) (call-expr-target e) rands (current-src)))
  (f-void (current-src)))

;; ---------------------------------------------------------------------------
;; 表达式

(define (flow-expr b e)
  (with-expr-src e (lambda () (flow-expr* b e))))

(define (flow-expr* b e)
  (cond
    [(literal-expr? e) (f-lit (literal-expr-datum e) (expr-type* e) (current-src))]
    [(var-ref-expr? e) (f-var (var-ref-expr-key e) (expr-type* e) (current-src))]
    [(void-expr? e) (f-void (current-src))]
    [(define-var-expr? e) (flow-define b e)]
    [(assign-expr? e) (flow-assign b e)]
    [(if-expr? e) (flow-if b e)]
    [(when-expr? e) (flow-when b e)]
    [(while-expr? e) (flow-while b e)]
    [(begin-expr? e) (flow-exprs b (begin-expr-exprs e))]
    [(return-expr? e) (flow-return b e)]
    [(call-expr? e) (flow-call b e)]
    [(lambda-ptr-expr? e) (flow-lambda-ptr b e)]
    [(prim-app-expr? e) (flow-prim b e)]
    [(field-ref-expr? e) (flow-field b e)]
    [(index-ref-expr? e) (flow-index b e)]
    [(deref-expr? e) (flow-deref b e)]
    [(addr-of-expr? e) (flow-addr-of b e)]
    [(make-expr? e) (flow-make b e)]
    [(zero-expr? e) (flow-zero b e)]
    [(array-of-expr? e) (flow-array-of b e)]
    [(call-ptr-expr? e) (flow-call-ptr b e)]
    [(asm-expr? e) (flow-asm b e)]
    [else (errorf "cannot flow: ~a" e)]))

(define (flow-exprs b es)
  (cond
    [(null? es) (f-void (current-src))]
    [(fb-term b) (f-void (current-src))]
    [else
     (define v (flow-expr b (car es)))
     (if (null? (cdr es)) v (flow-exprs b (cdr es)))]))

(define (flow-define b e)
  (define init (and (define-var-expr-init e)
                    (flow-expr b (define-var-expr-init e))))
  (emit! b (f-define (define-var-expr-key e)
                     (resolved-type (define-var-expr-type e))
                     init
                     (current-src)))
  (f-void (current-src)))

(define (flow-assign b e)
  (define rhs (flow-expr b (assign-expr-rhs e)))
  (define target (assign-expr-target e))
  (define lv (flow-place b target))
  (emit! b (f-set lv rhs (current-src)))
  (f-void (current-src)))

(define (flow-if b e)
  (define test (flow-expr b (if-expr-test e)))
  (define result-type (expr-type* e))
  (define result (value-temp! result-type "if"))
  (when (f-var? result)
    (emit! b (f-define (f-var-key result) (f-var-type result) #f (derived-src))))
  (define then-id (new-id! b))
  (define else-id (new-id! b))
  (define join-id (new-id! b))
  (terminate! b (f-branch test then-id else-id (current-src)))

  (start-block! b then-id)
  (define tv (flow-expr b (if-expr-then e)))
  (unless (fb-term b)
    (when (f-var? result)
      (emit! b (f-set (f-lvar (f-var-key result) (f-var-type result) (derived-src))
                      tv (derived-src))))
    (terminate! b (f-jump join-id (derived-src))))

  (start-block! b else-id)
  (define ev (flow-expr b (if-expr-else e)))
  (unless (fb-term b)
    (when (f-var? result)
      (emit! b (f-set (f-lvar (f-var-key result) (f-var-type result) (derived-src))
                      ev (derived-src))))
    (terminate! b (f-jump join-id (derived-src))))

  (start-block! b join-id)
  result)

(define (flow-when b e)
  (define test (flow-expr b (when-expr-test e)))
  (define body-id (new-id! b))
  (define exit-id (new-id! b))
  (terminate! b (f-branch test body-id exit-id (current-src)))

  (start-block! b body-id)
  (flow-exprs b (when-expr-body e))
  (unless (fb-term b) (terminate! b (f-jump exit-id (derived-src))))

  (start-block! b exit-id)
  (f-void (current-src)))

(define (flow-while b e)
  (define head-id (new-id! b))
  (define body-id (new-id! b))
  (define exit-id (new-id! b))
  (terminate! b (f-jump head-id (derived-src)))

  (start-block! b head-id)
  (define test (flow-expr b (while-expr-test e)))
  (terminate! b (f-branch test body-id exit-id (current-src)))

  (start-block! b body-id)
  (flow-exprs b (while-expr-body e))
  (unless (fb-term b) (terminate! b (f-jump head-id (derived-src))))

  (start-block! b exit-id)
  (f-void (current-src)))

(define (flow-return b e)
  (define rv (return-expr-value e))
  (cond
    [(call-expr? rv) (flow-tailcall b rv)]
    [(call-ptr-expr? rv) (flow-tailcall-ptr b rv)]
    [else
     (define v (and rv (flow-expr b rv)))
     (terminate! b (f-return v (current-src)))
     (f-void (current-src))]))

(define (flow-call b e)
  (define rands (for/list ([r (call-expr-rands e)]) (flow-expr b r)))
  (define result (value-temp! (expr-type* e) "call"))
  (emit! b (f-eval (f-call (expr-type* e) (call-expr-target e) rands (current-src))
                     (dst-of result) (current-src)))
  result)

(define (flow-lambda-ptr b e)
  (define result (value-temp! (expr-type* e) "lptr"))
  (emit! b (f-eval (f-lambda-ptr (expr-type* e) (lambda-ptr-expr-target e) (current-src))
                     (dst-of result) (current-src)))
  result)


(define (flow-tailcall-ptr b e)
  ;; Target expression is evaluated for effects; the call itself is direct.
  (flow-expr b (call-ptr-expr-target e))
  (define rands (for/list ([r (call-ptr-expr-rands e)]) (flow-expr b r)))
  (terminate! b (f-tailcall (expr-type* e) (call-ptr-expr-key e) rands (current-src)))
  (f-void (current-src)))

(define (flow-call-ptr b e)
  (flow-expr b (call-ptr-expr-target e))
  (define rands (for/list ([r (call-ptr-expr-rands e)]) (flow-expr b r)))
  (define result (value-temp! (expr-type* e) "call*"))
  (emit! b (f-eval (f-call (expr-type* e) (call-ptr-expr-key e) rands (current-src))
                     (dst-of result) (current-src)))
  result)

(define (flow-prim b e)
  (define rands
    (for/list ([r (prim-app-expr-rands e)])
      (if (or (type? r) (symbol? r)) r (flow-expr b r))))
  (define result (value-temp! (expr-type* e) "prim"))
  (emit! b (f-eval (f-prim (expr-type* e) (prim-app-expr-prim e) rands (current-src))
                     (dst-of result) (current-src)))
  result)

(define (flow-field b e)
  (define base (flow-expr b (field-ref-expr-base e)))
  (define result (value-temp! (expr-type* e) "field"))
  (emit! b (f-eval (f-field (expr-type* e) base
                            (field-ref-expr-struct e)
                            (field-ref-expr-field e)
                            (field-ref-expr-addr? e)
                            (current-src))
                   (dst-of result) (current-src)))
  result)

(define (flow-index b e)
  (define base (flow-expr b (index-ref-expr-base e)))
  (define idx (flow-expr b (index-ref-expr-index e)))
  (define result (value-temp! (expr-type* e) "index"))
  (emit! b (f-eval (f-index (expr-type* e) base
                            (index-ref-expr-elem-type e) idx
                            (index-ref-expr-addr? e)
                            (current-src))
                   (dst-of result) (current-src)))
  result)

(define (flow-deref b e)
  (define ptr (flow-expr b (deref-expr-base e)))
  (f-deref (expr-type* e) ptr (current-src)))

;; The base of a nested place may itself be a place.  Keep a plain variable or
;; deref as the existing atom form so the old lower path is unchanged.
(define (flow-place-base b e)
  ;; A derived field/index base must stay a place; a variable, deref, or any
  ;; aggregate value expression is already represented by an atom.
  (if (or (field-ref-expr? e) (index-ref-expr? e))
      (flow-place b e)
      (flow-expr b e)))

(define (flow-place b e)
  (cond
    [(var-ref-expr? e)
     (f-lvar (var-ref-expr-key e) (expr-type* e) (current-src))]
    [(field-ref-expr? e)
     (define base (flow-place-base b (field-ref-expr-base e)))
     (f-lfield base (field-ref-expr-struct e) (field-ref-expr-field e) (current-src))]
    [(index-ref-expr? e)
     (define base (flow-place-base b (index-ref-expr-base e)))
     (define idx (flow-expr b (index-ref-expr-index e)))
     (f-lindex base (index-ref-expr-elem-type e) idx (current-src))]
    [(deref-expr? e)
     (define ptr (flow-expr b (deref-expr-base e)))
     (f-lderef ptr (expr-type* e) (current-src))]
    [else (errorf "not a place: ~a" e)]))

(define (flow-addr-of b e)
  (f-addr-of (expr-type* e) (flow-place b (addr-of-expr-place e)) (current-src)))

(define (flow-make b e)
  (define t (expr-type* e))
  (define temp (temp! t "make"))
  (for ([entry (in-list (make-expr-fields e))])
    (define fh (car entry))
    (define v (flow-expr b (cdr entry)))
    (emit! b (f-set (f-lfield temp t fh (current-src)) v (current-src))))
  temp)

(define (flow-zero b e)
  (define t (expr-type* e))
  (define temp (temp! t "zero"))
  (emit! b (f-eval (f-zero t (current-src)) (dst-of temp) (current-src)))
  temp)

(define (flow-array-of b e)
  (define t (expr-type* e))
  (define temp (temp! t "array-of"))
  (for ([x (in-list (array-of-expr-exprs e))] [i (in-naturals)])
    (define v (flow-expr b x))
    (define idx (f-lit i (int-type-by-name 'b64) (current-src)))
    (emit! b (f-set (f-lindex temp t idx (current-src)) v (current-src))))
  temp)

(define (flow-asm b e)
  (define result (value-temp! (expr-type* e) "asm"))
  (emit! b (f-eval (f-asm (expr-type* e)
                          (asm-expr-bind e)
                          (asm-expr-effects e)
                          (asm-expr-instrs e)
                          (asm-expr-src e))
                   (dst-of result) (current-src)))
  result)
