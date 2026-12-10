#lang racket/base

;; e2e：layout-bind 把变量存储钉到 mmio 符号，(get-addr uart) 就是符号地址。
;; 串口输出 'H' 'A' '\n'。

(require rackunit
         racket/file
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path map-path "../../../examples/rt/uart-bind-map.rt")
(define-runtime-path app "../../../examples/rt/uart-bind.rt")

(check-image-output!
 (lambda (img)
   (define pc (compile-program-files (list app map-path) 'main))
   (call-with-output-file img #:exists 'replace
     (lambda (o)
       (write-bytes (program-compilation-image pc) o))))
 #"HA\n"
 "uart-bind.rt layout-bind")

(printf "e2e-bind: ok\n")
