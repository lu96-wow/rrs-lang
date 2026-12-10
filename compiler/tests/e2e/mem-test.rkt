#lang racket/base

;; e2e：runtime/rt/mem.rt 的 memset/memcpy 由 (require rt) 导入。
;; 期望串口：'H' + src[1]='B' + '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/mem.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HB\n"
 "mem.rt")

(printf "e2e-mem: ok\n")
