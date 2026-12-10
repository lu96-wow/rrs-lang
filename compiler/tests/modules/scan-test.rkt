#lang racket/base

;; 0011 §10.4：require/provide/layout-bind 任意顶层位置；module 顶层 begin 展平。

(require rackunit
         "../../modules/scan.rkt")

(define (scan s) (scan-module s))

(define m
  (scan
   '(module app rt
      (define-fun main () void (return))
      (require lib)
      (provide main)
      (begin
        (require (prefix-in l: lib2))
        (layout-bind uart uart-sym)
        (bind-rt-entry main))
      (define-var (s64 x) 1))))

(check-equal? (module-scan-path m) 'app)
(check-equal? (module-scan-lang m) 'rt)
(check-equal? (module-scan-requires m) '(lib (prefix-in l: lib2)))
(check-equal? (module-scan-provides m) '(main))
(check-equal? (map (lambda (d) (car d)) (module-scan-layout-binds m)) '(layout-bind))
(check-equal? (module-scan-rt-entries m) '((bind-rt-entry main)))
(check-equal? (module-scan-body m)
              '((define-fun main () void (return))
                (define-var (s64 x) 1))
              "协议形式从 body 移除；begin 展平")

;; 协议形式全部在定义之前也可以
(define m2
  (scan
   '(module m rt
      (provide a)
      (require b)
      (define-fun a () void (return)))))

(check-equal? (module-scan-requires m2) '(b))
(check-equal? (module-scan-provides m2) '(a))
(check-equal? (module-scan-body m2) '((define-fun a () void (return))))

;; 非 module 形式报错
(check-exn exn:fail?
           (lambda () (scan '(define x 1))))

(printf "scan-test: ok\n")
