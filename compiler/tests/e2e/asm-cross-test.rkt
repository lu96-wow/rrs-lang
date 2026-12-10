#lang racket/base

;; e2e：同一个 BIR 基本块内，两个 asm 块用同一个 temp vreg 携带值。
;; 期望串口：'H' 'A' '\n'。

(require rackunit
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path example "../../../examples/rt/asm-cross.rt")

(check-image-output!
 (lambda (img)
   (write-image! (compile-rt-file example) img))
 #"HA\n"
 "asm-cross.rt")

(printf "e2e-asm-cross: ok\n")
