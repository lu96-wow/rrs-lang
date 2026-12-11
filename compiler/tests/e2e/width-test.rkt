#lang racket/base

;; e2e：自然宽度布局：b8 参数/局部、bool 字段、b8 全局、lambda-ptr、asm inout。
;; 期望串口：'4' 'q' '9' '2' 'A' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/width.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"4q92A\n"
 "width.rt")

(printf "e2e-width: ok\n")
