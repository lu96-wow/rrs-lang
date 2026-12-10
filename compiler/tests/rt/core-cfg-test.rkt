#lang racket/base

;; 0011 §10.6：core CFG 的定值/全路径返回。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../rt/flow.rkt"
         "../../rt/core-cfg.rkt"
         "../../syntax/api.rkt")

(define (flow-src s)
  (define m (typecheck-module
             (parse-rt-program (stx->datum (car (read-syntax-string s))))))
  (flow-function (car (filter define-fun-expr? (rt-module-defs m)))))

;; 正常函数：隐式 return + DA 通过
(check-not-false (core-check! (flow-src "(module m rt (define-fun f ((s64 x)) s64 (+ x 1)))")))

;; if 两分支都返回值
(check-not-false
 (core-check!
  (flow-src "(module m rt (define-fun f ((bool c) (s64 a) (s64 b)) s64 (if c a b)))")))

;; void 函数丢弃尾表达式的值
(check-not-false
 (core-check! (flow-src "(module m rt (define-fun f () void (+ 1 2)))")))

;; 非 void 函数尾表达式是 void → 返回类型错误
(check-exn exn:fail?
           (lambda ()
             (core-check!
              (flow-src "(module m rt (define-fun f () s64 (begin (define-var (s64 x) 1))))"))))

;; 只有 while、没有 return → 不能保证返回
(check-exn exn:fail?
           (lambda ()
             (core-check!
              (flow-src "(module m rt (define-fun f ((bool c)) s64 (while c (return 1))))"))))

;; when 只在 true 分支赋值 → x 可能未初始化
(check-exn exn:fail?
           (lambda ()
             (core-check!
              (flow-src "(module m rt
                (define-fun f ((bool c)) s64
                  (define-var (s64 x))
                  (when c (set! x 1))
                  (return x)))"))))

;; when 之后显式 return：所有路径返回
(check-not-false
 (core-check!
  (flow-src "(module m rt
    (define-fun f ((bool c)) s64
      (when c (return 1))
      (return 2)))")))

;; 手工构造：读取未初始化的局部
(let* ([k (make-key 'x)]
       [b0 (f-block 0 (list (f-define k (int-type-by-name 's64) #f))
                    (f-jump 1))]
       [b1 (f-block 1 '() (f-return (f-var k (int-type-by-name 's64))))]
       [code (flow-code '() (int-type-by-name 's64) (list b0 b1) 0 (list k))])
  (check-exn exn:fail? (lambda () (core-check! code))))

;; 结构：branch 的 then 必须是物理 fallthrough 块
(let* ([b0 (f-block 0 '() (f-branch (f-lit #t bool-type) 2 1))]
       [b1 (f-block 1 '() (f-return #f))]
       [b2 (f-block 2 '() (f-return #f))]
       [code (flow-code '() void-type (list b0 b1 b2) 0 '())])
  (check-exn exn:fail? (lambda () (core-check! code))))

;; 结构：跳转目标必须存在
(let* ([b0 (f-block 0 '() (f-jump 9))]
       [code (flow-code '() void-type (list b0) 0 '())])
  (check-exn exn:fail? (lambda () (core-check! code))))

;; 结构：块 id 不得重复
(let* ([b0 (f-block 0 '() (f-return #f))]
       [b1 (f-block 0 '() (f-return #f))]
       [code (flow-code '() void-type (list b0 b1) 0 '())])
  (check-exn exn:fail? (lambda () (core-check! code))))

;; 尾调用类型必须匹配返回类型
(check-exn exn:fail?
           (lambda ()
             (flow-src "(module m rt
               (define-fun f () s64 (g))
               (define-fun g () void (return)))")))

;; 不可达块：保留语义分析，但裁剪后不进入 lower/BIR。
(let* ([f (flow-src "(module m rt
         (define-fun f ((bool c)) s64
           (begin
             (if c (return 1) (return 2))
             (return 3))))")]
       [unreachable (core-unreachable f)]
       [pruned (core-prune-unreachable f)])
  (check-true (pair? unreachable))
  (check-equal? (core-unreachable pruned) '())
  (check-equal? (length (flow-code-blocks pruned))
                (- (length (flow-code-blocks f)) (length unreachable)))
  (check-not-false (core-check! pruned)))

(printf "core-cfg-test: ok\n")
