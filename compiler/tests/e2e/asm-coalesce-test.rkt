#lang racket/base

;; e2e：asm inout 绑定到局部槽，槽与 vreg 共用 s0/s1，边界 move 被省略。
;; 期望串口：'H' 'B' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/asm-coalesce.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HB\n"
 "asm-coalesce.rt")

(printf "e2e-asm-coalesce: ok\n")
