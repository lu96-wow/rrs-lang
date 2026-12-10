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
(check-equal? (length (flow-code-blocks f2)) 4) ; entry / then / else / join
(check-true (ormap (lambda (b) (f-branch? (f-block-term b))) (flow-code-blocks f2)))
(check-true (ormap (lambda (b) (f-jump? (f-block-term b))) (flow-code-blocks f2)))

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

(printf "flow-test: ok\n")
