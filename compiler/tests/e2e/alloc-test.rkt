#lang racket/base

;; e2e：runtime/alloc/alloc.rt 的 bump allocator。
;; 期望串口：'H' + 'A' + '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/alloc.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HA\n"
 "alloc.rt")

(printf "e2e-alloc: ok\n")
