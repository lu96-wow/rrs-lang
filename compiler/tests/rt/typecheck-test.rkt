#lang racket/base

(require rackunit
         racket/list
         "../../rt/model.rkt"
         "../../rt/parse.rkt"
         "../../rt/typecheck.rkt"
         "../../syntax/reader.rkt"
         "../../common/syntax.rkt")

(define (check-src str)
  (define m (parse-rt-program (stx->datum (car (read-syntax-string str)))))
  (typecheck-module m))

(define (int-type-name t) (type->string t))

;; 字面量未受约束时默认 s64（07 §2.2）
(define m1 (check-src "(module m rt (define-fun f () s64 (return 42)))"))
(define body (define-fun-expr-body (car (rt-module-defs m1))))
(define ret (car (begin-expr-exprs body)))
(check-equal? (int-type-name (expr-type (return-expr-value ret))) "s64")

;; 上下文中被约束成 b64
(define m2 (check-src "(module m rt (define-fun f ((b64 x)) b64 (return x)))"))
(check-equal? (int-type-name (define-fun-expr-ret (car (rt-module-defs m2)))) "b64")

;; 参数与实参统一
(check-not-false
 (check-src "(module m rt
   (define-fun g ((s64 x)) s64 (return x))
   (define-fun f () s64 (return (g 3))))"))

;; 类型不匹配
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun g ((s64 x)) s64 (return x))
               (define-fun f () s64 (return (g #t))))")))

;; 返回类型不匹配
(check-exn exn:fail?
           (lambda () (check-src "(module m rt (define-fun f () s64 (return #t)))")))

;; void 函数不能返回值
(check-exn exn:fail?
           (lambda () (check-src "(module m rt (define-fun f () void (return 1)))")))

;; when 是 void；body 独立检查，不会把 + 和字面量统一成 void
(check-equal?
 (let* ([m (check-src "(module m rt (define-fun f ((bool c)) void (when c (+ 1 2))))")]
        [w (car (begin-expr-exprs (define-fun-expr-body (car (rt-module-defs m)))))])
   (list (int-type-name (expr-type w))
         (int-type-name (expr-type (car (when-expr-body w))))))
 '("void" "s64"))

;; 块顶层声明前允许写；initializer 仍在声明位置按源码顺序执行
(check-not-false
 (check-src "(module m rt
   (define-fun f () s64
     (begin
       (set! x 1)
       (define-var (s64 x) 2)
       (return x))))"))

;; 块顶层 define-var 可与表达式交错
(check-not-false
 (check-src "(module m rt
   (define-fun f () s64
     (begin
       (define-var (s64 x) 1)
       (set! x (+ x 1))
       (define-var (s64 y) x)
       (return y))))"))

;; let initializer 写后面的 let 绑定：槽按需分配，initializer 顺序不变
(check-not-false
 (check-src "(module m rt
   (define-fun f () s64
     (let (((s64 a) (begin (set! b 1) 2))
           ((s64 b) 2))
       (return b))))"))

;; if 不再允许省略 else
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt (define-fun f ((bool c)) s64 (if c 1) (return 0)))")))

;; 显式 if 两支类型必须一致：void 不吸收非 void
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((bool c) (s64 x)) s64
                 (if c 1 (set! x 2))
                 (return x)))")))

;; if 两支 join；各自返回 different 类型
(check-equal?
 (let* ([m (check-src "(module m rt (define-fun f ((bool c)) s64 (return (if c 1 2))))")]
        [b (begin-expr-exprs (define-fun-expr-body (car (rt-module-defs m))))]
        [r (car b)])
   (int-type-name (expr-type (return-expr-value r))))
 "s64")

(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (struct P ((a s64)))
               (define-fun f ((bool c) (P p)) s64 (return (if c p 1))))")))

;; struct 字段访问（07 §4.2）
(check-equal?
 (let* ([m (check-src "(module m rt
              (struct P ((a s64) (b ptr)))
              (define-fun f ((ptr p)) s64 (return (field-ref p P a))))")]
        [b (begin-expr-exprs (define-fun-expr-body (car (rt-module-defs m))))]
        [r (car b)])
   (int-type-name (expr-type (return-expr-value r))))
 "s64")

;; field-ref 不能返回聚合（07 §4.2）
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (struct P ((a s64)))
               (struct Q ((p P)))
               (define-fun f ((ptr q)) s64 (return (field-ref q Q p))))")))

;; field-addr 可以
(check-not-false
 (check-src "(module m rt
   (struct P ((a s64)))
   (struct Q ((p P)))
   (define-fun f ((ptr q)) ptr (return (field-addr q Q p))))"))

;; array 下标是 b64，元素可为标量
(check-not-false
 (check-src "(module m rt
   (define-fun f ((ptr p) (b64 i)) b8 (return (index-ref p (array b8 8) i))))"))

;; get-addr 之后指针算加减
(check-not-false
 (check-src "(module m rt
   (define-fun f () ptr (let (((s64 x) 0)) (return (ptr-add (get-addr x) 8)))))"))

;; val 不能参与算术（R4）
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt (define-fun f ((val v)) val (return (+ v 1))))")))

;; val 不能当 if 条件
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt (define-fun f ((val v)) s64 (return (if v 1 2))))")))

;; 定值：未初始化就读
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt (define-fun f () s64 (define-var (s64 x)) (return x)))")))

;; 定值：只在 while 体内赋值的变量，循环之后不成立（08 §3.3）
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((bool c)) s64
                 (define-var (s64 y))
                 (while c (set! y 1))
                 (return y)))")))

;; 循环前已定值则可以用
(check-not-false
 (check-src "(module m rt
   (define-fun f ((bool c)) s64
     (define-var (s64 y) 0)
     (while c (set! y 1))
     (return y)))"))

;; 定值：when 只在 true 分支赋值，之后不成立
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((bool c)) s64
                 (define-var (s64 x))
                 (when c (set! x 1))
                 (return x)))")))
;; 定值：if 两支都赋值才行
(check-not-false
 (check-src "(module m rt
   (define-fun f ((bool c)) s64
     (define-var (s64 x))
     (if c (set! x 1) (set! x 2))
     (return x)))"))

;; lambda-ptr：局部/全局/调用/尾调用
(check-not-false
 (check-src "(module m rt
   (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
   (define-fun sub ((s64 a) (s64 b)) s64 (return (- a b)))
   (define-fun f ((s64 a) (s64 b)) s64
     (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
     (set! op (lambda-ptr sub))
     (return (lambda-ptr-call op a b))))"))

(check-not-false
 (check-src "(module m rt
   (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
   (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
   (define-fun f () s64 (return (lambda-ptr-call op 1 2))))"))

;; lambda-ptr 赋值签名必须一致
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
               (define-fun one ((s64 a)) s64 (return a))
               (define-fun f () s64
                 (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
                 (set! op (lambda-ptr one))
                 (return 0)))")))

;; lambda-ptr-call 参数个数/类型
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
               (define-fun f () s64
                 (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
                 (return (lambda-ptr-call op 1))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
               (define-fun f () s64
                 (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
                 (return (lambda-ptr-call op 1 #t))))")))

;; 整数 literal 不能隐式变成 lambda-ptr
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () s64
                 (define-var ((lambda-ptr (s64 s64) s64) op) 1)
                 (return 0)))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
               (define-fun f ((bool c)) (lambda-ptr (s64 s64) s64)
                 (return (if c (lambda-ptr add) 1))))")))

;; 目标必须是 lambda-ptr
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () s64 (return (lambda-ptr-call 1 2))))")))

;; 全局变量不进定值检查
(check-not-false
 (check-src "(module m rt (define-var (s64 g)) (define-fun f () s64 (return g)))"))

;; 字面量在 sizeof / offsetof 上被约束
(check-equal?
 (let* ([m (check-src "(module m rt (struct P ((a s64) (b b32))) (define-fun f () b64 (return (offsetof P b))))")]
        [b (begin-expr-exprs (define-fun-expr-body (car (rt-module-defs m))))]
        [r (car b)])
   (int-type-name (expr-type (return-expr-value r))))
 "b64")

;; load/store：τ 决定结果/值类型，基址必须是 ptr
(check-not-false
 (check-src "(module m rt
   (define-fun f ((ptr p) (ptr q)) b64
     (store b64 p 0 (load b64 q 8))
     (return (load b64 p 0))))"))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((ptr p)) b64 (return (load val p 0))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((ptr p)) void
                 (store b64 p 0 #t)
                 (return)))")))


;; ---------------------------------------------------------------------------
;; bnum 属性层（0014）
;;
;; width + signed? 是唯一身份；不允许隐式宽度/符号转换。

;; 同属性：允许
(check-not-false
 (check-src "(module m rt
   (define-fun f ((b8 a) (b8 b)) b8 (return (+ a b))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f ((s64 a) (s64 b)) s64 (return (+ a b))))"))

;; literal 可以由上下文推断为 b8
(check-not-false
 (check-src "(module m rt
   (define-fun f ((b8 a)) b8 (return (+ a 1))))"))

;; 宽度/符号不一致：拒绝
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 a) (s8 b)) b8 (return (+ a b))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 a) (b16 b)) b8 (return (+ a b))))")))

;; literal 不能变成 bool/struct/ptr
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((bool c)) bool (return (if c #t 1))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (struct P ((a s64)))
               (define-fun f ((bool c) (P p)) void
                 (if c p 1)
                 (return)))")))

;; literal 范围：上下文推断出的 b8 必须放得下
(check-not-false
 (check-src "(module m rt
   (define-fun f () b8 (return 255)))"))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () b8 (return 300)))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () b8 (return -1)))")))

;; 编译器只拒绝静态可判定的除零（0016）；运行期除零/溢出交给用户
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () s64 (return (/ 1 0))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () s64 (return (rem 1 0))))")))
(check-not-false
 (check-src "(module m rt
   (define-fun f ((s64 a) (s64 b)) s64 (return (/ a b))))"))

;; 显式 truncate 仍可截断大 literal
(check-not-false
 (check-src "(module m rt
   (define-fun f () b8 (return (truncate b8 300))))"))

;; 转换关系
(check-not-false
 (check-src "(module m rt
   (define-fun f ((s64 x)) b8 (return (truncate b8 x))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f ((b8 x)) b64 (return (zext b64 x))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f ((s8 x)) s64 (return (sext s64 x))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f ((b8 x)) s8 (return (bitcast s8 x))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f () b64 (return (zext b64 (truncate b8 1)))))"))
(check-not-false
 (check-src "(module m rt
   (define-fun f () s64 (return (sext s64 (truncate s8 -1)))))"))

(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 x)) b64 (return (truncate b64 x))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((s64 x)) b64 (return (zext b64 x))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 x)) s64 (return (sext s64 x))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 x)) s16 (return (bitcast s16 x))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f ((b8 x)) ptr (return (truncate ptr x))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () b64 (return (zext b64 1))))")))
(check-exn exn:fail?
           (lambda ()
             (check-src "(module m rt
               (define-fun f () b8 (return (bitcast b8 300)))")))

(printf "typecheck-test: ok\n")
