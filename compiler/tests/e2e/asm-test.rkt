#lang racket/base

;; e2e：asm 块的 li + out 绑定写回变量；串口输出 'H' 'A' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/asm.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HA\n"
 "asm.rt")

(printf "e2e-asm: ok\n")
