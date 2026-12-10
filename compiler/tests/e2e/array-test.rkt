#lang racket/base

;; e2e：局部数组 + 下标 + 字段写；串口输出 'H' 'a' 'b' 'c' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/array.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"Habc\n"
 "array.rt")

(printf "e2e-array: ok\n")
