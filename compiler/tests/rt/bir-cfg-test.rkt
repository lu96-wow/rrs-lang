#lang racket/base

;; 0011 §10.6：BIR 显式 blocks 的 CFG 校验。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../bir/api.rkt"
         "../../syntax/api.rkt")

(define (bir-src s)
  (lower-module
   (typecheck-module
    (parse-rt-program (stx->datum (car (read-syntax-string s)))))))

(define b (bir-src "(module m rt
  (define-fun f ((s64 n)) s64
    (let (((s64 i) 0))
      (while (< i n)
        (set! i (+ i 1)))
      (return i))))"))
(define c (car (bir-module-codes b)))
(check-true (pair? (bir-code-blocks c)))
(check-equal? (bir-code-entry c) 0)
(check-not-false (bir-check! c))
(check-true (>= (hash-count (bir-reachable c)) 4))
(check-equal? (bir-unreachable c) '())

;; successors：branch 有 taken + fallthrough 两条边
(define branch-block
  (findf (lambda (b) (i-brz? (bir-block-term b))) (bir-code-blocks c)))
(check-not-false branch-block)
(check-equal? (length (bir-successors c branch-block)) 2)

;; 手工构造：不可达 block + 缺失目标
(let* ([ret (i-ret #f)]
       [b0 (bir-block 0 '() (i-jump 1))]
       [b1 (bir-block 1 '() ret)]
       [b2 (bir-block 2 '() ret)]
       [code (bir-code '(m f) (make-key 'f) '() void-type (empty-frame-layout) 0 (list b0 b1 b2) #f)])
  (check-equal? (bir-unreachable code) '(2))
  (check-not-false (bir-check! code)))

(let* ([b0 (bir-block 0 '() (i-jump 99))]
       [code (bir-code '(m f) (make-key 'f) '() void-type (empty-frame-layout) 0 (list b0) #f)])
  (check-exn exn:fail? (lambda () (bir-check! code))))

(printf "bir-cfg-test: ok\n")
