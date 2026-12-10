#lang racket/base

;; 0011 §4.3：局部定义区先绑定全部名字（letrec 绑定语义）；
;; initializer 仍按源码顺序执行，读取未初始化绑定由定值分析报错。

(require rackunit
         "../../rt/api.rkt"
         "../../rt/scope.rkt"
         "../../syntax/api.rkt")

(define (parse-src s)
  (parse-rt-program (stx->datum (car (read-syntax-string s)))))

(define (check-src s) (typecheck-module (parse-src s)))

;; let 的 initializer 能看到后面的绑定
(check-not-false
 (parse-src
  "(module m rt
     (define-fun f () s64
       (let (((s64 a) b)
             ((s64 b) 1))
         (return a))))")
 "letrec 绑定：a 的 initializer 能看到 b")

;; 但先读后初始化是定值错误
(check-exn exn:fail?
           (lambda ()
             (check-src
              "(module m rt
                 (define-fun f () s64
                   (let (((s64 a) b)
                         ((s64 b) 1))
                     (return a))))")))

;; 调换顺序即可
(check-not-false
 (check-src
  "(module m rt
     (define-fun f () s64
       (let (((s64 b) 1)
             ((s64 a) b))
         (return a))))"))

;; begin 的定义区同样先绑定全部名字
(check-not-false
 (parse-src
  "(module m rt
     (define-fun f () s64
       (begin
         (define-var (s64 a) b)
         (define-var (s64 b) 1)
         (return a))))")
 "begin 定义区 letrec 绑定")

(check-exn exn:fail?
           (lambda ()
             (check-src
              "(module m rt
                 (define-fun f () s64
                   (begin
                     (define-var (s64 a) b)
                     (define-var (s64 b) 1)
                     (return a))))")))

;; begin 顶层 define-var 不要求连续；声明前允许 set!
(check-not-false
 (parse-src
  "(module m rt
     (define-fun f () s64
       (begin
         (set! x 1)
         (define-var (s64 x) 2)
         (return x))))"))

;; 声明前读取仍然由定值分析报错
(check-exn exn:fail?
           (lambda ()
             (check-src
              "(module m rt
                 (define-fun f () s64
                   (begin
                     (return x)
                     (define-var (s64 x) 1))))")))

;; 同一 block 内重复声明仍然报错
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module m rt
                 (define-fun f () s64
                   (begin
                     (define-var (s64 x) 1)
                     (set! x 2)
                     (define-var (s64 x) 3)
                     (return x))))")))

;; 模块级函数前向引用仍然合法
(check-not-false
 (check-src
  "(module m rt
     (define-fun f () s64 (return (g)))
     (define-fun g () s64 (return 1)))"))

;; 类型前向引用：A 的字段引用后面声明的 B
(check-not-false
 (check-src
  "(module m rt
     (struct A ((b (struct B))))
     (struct B ((x s64)))
     (define-fun f ((ptr p)) s64
       (return (field-ref (field-addr p A b) B x))))"))

;; 类型/函数同名报错
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module m rt
                 (struct S ((x s64)))
                 (define-fun S () void (return)))")))

;; 同一 value 空间重复名报错
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module m rt
                 (define-fun x () void (return))
                 (define-var (s64 x) 0))")))

;; module-scope 记录 initializer 的源码顺序
(let* ([sc (build-module-scope
            'm
            '((define-var (s64 b) 1)
              (define-var (s64 a) b)
              (define-var (s64 c)))
            #:imports (hash))]
       [var-decls (filter module-var-decl? (module-scope-decls sc))]
       [inits (filter (lambda (d) (module-var-decl-init-form d)) var-decls)]
       [names (map (lambda (d) (key-name (var-binding-key (module-var-decl-binding d)))) inits)])
  (check-equal? names '(b a) "只有带 init 的变量；顺序保持源码序"))

;; 模块 defs 保持源码交错顺序（变量/函数不再分成两段）
(let* ([m (parse-src "(module m rt
                     (define-var (s64 a) 1)
                     (define-fun f () void (return))
                     (define-var (s64 b) 2))")]
       [names (map (lambda (d)
                     (cond
                       [(define-var-expr? d) (key-name (define-var-expr-key d))]
                       [(define-fun-expr? d) (key-name (define-fun-expr-key d))]
                       [else '?]))
                   (rt-module-defs m))])
  (check-equal? names '(a f b)))


;; ---------------------------------------------------------------------------
;; 表面 define：自动归一为 core define-var / define-fun（07 §3.1）

(define surface-m
  (parse-src
   "(module m rt
      (define (s64 x) 1)
      (define ((array b8 4) buf))
      (define (add (s64 a) (s64 b)) s64
        (return (+ a b)))
      (define id (lambda ((s64 a)) s64 (return a)))
      (define-fun main () void
        (begin
          (define (s64 y) (add 1 2))
          (define (s64 z) (id 3))
          (set! y (+ y z))
          (return))))"))
(define surface-defs (rt-module-defs surface-m))
(define (def-name d)
  (cond [(define-var-expr? d) (key-name (define-var-expr-key d))]
        [(define-fun-expr? d) (key-name (define-fun-expr-key d))]
        [else '?]))
(check-equal? (map def-name surface-defs) '(x buf add id main))
(check-true (define-var-expr? (car surface-defs)))
(check-equal? (type->string (define-var-expr-type (car surface-defs))) "s64")
(check-equal? (define-var-expr-init (car surface-defs)) (literal-expr #f 1))
(check-equal? (type->string (define-var-expr-type (cadr surface-defs))) "(array b8 4)")
(check-false (define-var-expr-init (cadr surface-defs)) "省略 init 的全局变量")
(check-true (define-fun-expr? (caddr surface-defs)))
(check-true (define-fun-expr? (cadddr surface-defs)))
(check-not-false (typecheck-module surface-m) "表面 define 的块内变量同样参与定值检查")

;; 块顶层 define 也是 letrec：后面的初始值可以引用后面的名字
(check-not-false
 (parse-src
  "(module m rt
     (define-fun f () s64
       (begin
         (define (s64 a) b)
         (define (s64 b) 1)
         (return a))))")
 "块顶层表面 define 的 letrec 绑定")

;; 块内只能定义变量；函数只在模块级
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module m rt
                 (define-fun f () void
                   (define (local (s64 x)) s64 (return x))
                   (return)))")))

;; 未知类型名：提示不是已声明类型
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define (nope x) 1))")))

;; 变量定义最多一个 initializer
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define (s64 x) 1 2))")))

;; 函数定义不使用 ->；旧写法明确报错
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define (f (s64 x)) -> s64 (return x)))")))

;; 函数名与类型名同名仍然报错
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module m rt
                 (struct S ((x s64)))
                 (define (S (s64 x)) s64 (return x)))")))

(printf "scope-test: ok\n")
