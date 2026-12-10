#lang racket/base

;; e2e：begin 顶层 define-var 可出现在表达式之后；声明前 set! 合法，
;; initializer 在声明位置执行并覆盖之前的写入。期望串口：'H' 'A' 'B' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/scope-order.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HAB\n"
 "scope-order.rt")

(printf "e2e-scope-order: ok\n")
