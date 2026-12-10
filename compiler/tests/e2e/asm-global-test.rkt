#lang racket/base

;; e2e：asm bind 读写全局变量；全局访问落成 asm 前 load / asm 后 store。
;; 期望串口：'H' 'A' 'B' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/asm-global.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HAB\n"
 "asm-global.rt")

(printf "e2e-asm-global: ok\n")
