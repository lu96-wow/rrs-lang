#lang racket/base

;; e2e：lambda-ptr 的全局 init、间接调用、间接尾调用（就地/回退）。
;; 期望串口：'H' '6' '5' ';' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/lambda-ptr.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"H65;\n"
 "lambda-ptr.rt")

(printf "e2e-lambda-ptr: ok\n")
