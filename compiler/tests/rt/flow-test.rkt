#lang racket/base

;; 0011 §10.1：core-expr → flow-core（ANF + 基本块）。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../rt/flow.rkt"
         "../../syntax/api.rkt")

(define (flow-src s)
  (define m (typecheck-module
             (parse-rt-program (stx->datum (car (read-syntax-string s))))))
  (flow-function (car (filter define-fun-expr? (rt-module-defs m)))))

(define (flow-src-fun s name)
  (define m (typecheck-module
             (parse-rt-program (stx->datum (car (read-syntax-string s))))))
  (define d (findf (lambda (d) (and (define-fun-expr? d)
                                   (eq? (key-name (define-fun-expr-key d)) name)))
                   (rt-module-defs m)))
  (flow-function d))

(define f1 (flow-src "(module m rt
  (define-fun f ((s64 x)) s64
    (+ x 1)))"))
(check-true (flow-code? f1))
(check-equal? (length (flow-code-blocks f1)) 1)
(check-true (f-return? (f-block-term (car (flow-code-blocks f1)))))
(check-true (f-var? (f-return-value (f-block-term (car (flow-code-blocks f1))))))

(define f2 (flow-src "(module m rt
  (define-fun f ((bool c) (s64 a) (s64 b)) s64
    (if c a b)))"))
(check-equal? (length (flow-code-blocks f2)) 3) ; entry / then / else；尾 if 不需要 join
(check-true (ormap (lambda (b) (f-branch? (f-block-term b))) (flow-code-blocks f2)))
(check-equal? (length (filter (lambda (b) (f-return? (f-block-term b))) (flow-code-blocks f2))) 2)

;; when：入口 branch / body / exit；body 结束后跳 exit。
(define f-when (flow-src "(module m rt
  (define-fun f ((bool c) (s64 x)) s64
    (when c (set! (s64 x) 1))
    (return x)))"))
(check-equal? (length (flow-code-blocks f-when)) 3)
(check-true (ormap (lambda (b) (f-branch? (f-block-term b))) (flow-code-blocks f-when)))
(check-true (ormap (lambda (b) (f-jump? (f-block-term b))) (flow-code-blocks f-when)))

(define f3 (flow-src "(module m rt
  (define-fun f ((s64 n)) s64
    (let (((s64 i) 0))
      (while (< i n)
        (set! (s64 i) (+ i 1)))
      (return i))))"))
(check-true (ormap (lambda (b) (f-branch? (f-block-term b))) (flow-code-blocks f3)))
(check-true (ormap (lambda (b) (f-jump? (f-block-term b))) (flow-code-blocks f3)))
(check-true (ormap (lambda (b) (f-return? (f-block-term b))) (flow-code-blocks f3)))

;; 显式 return 之后的代码不进入流图
(define f4 (flow-src "(module m rt
  (define-fun f ((s64 x)) s64
    (return x)
    (+ x 1)))"))
(check-equal? (length (flow-code-blocks f4)) 1)

;; 尾调用：显式 return 中的直接 call
(define f5 (flow-src-fun "(module m rt
  (define-fun g ((s64 x)) s64 (return x))
  (define-fun f ((s64 x)) s64 (return (g x))))" 'f))
(check-true (ormap (lambda (b) (f-tailcall? (f-block-term b))) (flow-code-blocks f5)))

;; 尾 if 的分支各自成为尾调用
(define f6 (flow-src-fun "(module m rt
  (define-fun g ((s64 x)) s64 (return x))
  (define-fun h ((s64 x)) s64 (return x))
  (define-fun f ((bool c) (s64 x)) s64 (if c (g x) (h x))))" 'f))
(check-true (ormap (lambda (b) (f-tailcall? (f-block-term b))) (flow-code-blocks f6)))

(printf "flow-test: ok\n")
