#lang racket/base

;; e2e：多模块 + image-map；app -> lib，UART 地址来自 (image-addr uart)。
;; 串口输出 'H' 'C' '\n'。

(require rackunit
         racket/file
         racket/runtime-path
         "../../driver/api.rkt"
         "util.rkt")

(define-runtime-path app "../../../examples/rt/app.rt")
(define-runtime-path lib "../../../examples/rt/lib.rt")
(define-runtime-path map-path "../../../examples/rt/uart-map.rt")

(check-image-output!
 (lambda (img)
   (define pc (compile-program-files (list app lib map-path) 'main))
   (call-with-output-file img #:exists 'replace
     (lambda (o)
       (write-bytes (program-compilation-image pc) o))))
 #"HC\n"
 "app.rt + lib.rt + uart-map.rt")

(printf "e2e-program: ok\n")
