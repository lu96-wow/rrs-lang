#lang racket/base

;; e2e：全局变量 + 函数调用 + while；0+1+2=3，所以串口输出 'H' 'D' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/count.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HD\n"
 "count.rt")

(printf "e2e-count: ok\n")
