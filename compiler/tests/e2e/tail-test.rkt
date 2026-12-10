#lang racket/base

;; e2e：尾递归 1000 次不涨栈；串口输出 'H' 'A' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/tail.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"A\n"
 "tail.rt")

(printf "e2e-tail: ok\n")
