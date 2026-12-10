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

;; unit 函数丢弃尾表达式的值
(check-not-false
 (core-check! (flow-src "(module m rt (define-fun f () unit (+ 1 2)))")))

;; 非 unit 函数尾表达式是 unit → 返回类型错误
(check-exn exn:fail?
           (lambda ()
             (core-check!
              (flow-src "(module m rt (define-fun f () s64 (begin (define-var (s64 x) 1))))"))))

;; 只有 while、没有 return → 不能保证返回
(check-exn exn:fail?
           (lambda ()
             (core-check!
              (flow-src "(module m rt (define-fun f ((bool c)) s64 (while c (return 1))))"))))

;; 手工构造：读取未初始化的局部
(let* ([k (make-key 'x)]
       [b0 (f-block 0 (list (f-define k (int-type-by-name 's64) #f))
                    (f-jump 1))]
       [b1 (f-block 1 '() (f-return (f-var k (int-type-by-name 's64))))]
       [code (flow-code '(flow f) (make-key 'f) '() (int-type-by-name 's64)
                        (list b0 b1) 0)])
  (check-exn exn:fail? (lambda () (core-check! code))))

(printf "core-cfg-test: ok\n")
