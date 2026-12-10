#lang racket/base

;; 端到端：rt 源码 → 镜像 → QEMU virt 串口输出。
;;
;; count.rt 计算 0+1+2=3，然后写 'A'+3='D' 到 16550 THR；
;; _start 在调用 main 前写 'H'，返回后写 '\n'。
;; 期望串口输出：HD\n

(require rackunit
         racket/port
         racket/system
         racket/file
         racket/runtime-path
         "../../driver/api.rkt")

(define-runtime-path example-count "../../../examples/rt/count.rt")
(define-runtime-path example-array "../../../examples/rt/array.rt")
(define-runtime-path example-app "../../../examples/rt/app.rt")
(define-runtime-path example-lib "../../../examples/rt/lib.rt")
(define-runtime-path example-map "../../../examples/rt/uart-map.rt")
(define-runtime-path bind-map "../../../examples/rt/uart-bind-map.rt")
(define-runtime-path bind-app "../../../examples/rt/uart-bind.rt")

(define qemu (find-executable-path "qemu-system-riscv64"))
(define timeout-cmd (find-executable-path "timeout"))

(define (run-qemu image [secs 3])
  (define out (make-temporary-file "rt-e2e-~a.out"))
  (define cmd (format "~a ~a qemu-system-riscv64 -machine virt -nographic -bios none -kernel ~a > ~a 2>/dev/null"
                      timeout-cmd secs (path->string (path->complete-path image))
                      (path->string (path->complete-path out))))
  (system cmd)
  (define bs (file->bytes out))
  (delete-file out)
  bs)

(if (and qemu timeout-cmd)
    (let ([img (make-temporary-file "rt-e2e-~a.bin")])
      ;; 1) 全局变量 + 调用 + while：0+1+2=3 → 'D'
      (write-image! (compile-rt-file example-count) img)
      (check-equal? (run-qemu img) #"HD\n" "count.rt 串口输出")
      ;; 2) 局部数组 + 下标 + 字段写：'a''b''c'
      (write-image! (compile-rt-file example-array) img)
      (check-equal? (run-qemu img) #"Habc\n" "array.rt 串口输出")
      ;; 3) 多模块 + image-map：app -> lib，UART 地址来自 (image-addr uart)
      (define pc (compile-program-files (list example-app example-lib example-map) 'main))
      (call-with-output-file img #:exists 'replace
        (lambda (o) (write-bytes (program-compilation-image pc) o)))
      (check-equal? (run-qemu img) #"HC\n" "app.rt + lib.rt + uart-map.rt 串口输出")
      ;; 4) layout-bind：变量存储钉到 mmio 符号，( & uart) 就是符号地址
      (define bpc (compile-program-files (list bind-app bind-map) 'main))
      (call-with-output-file img #:exists 'replace
        (lambda (o) (write-bytes (program-compilation-image bpc) o)))
      (check-equal? (run-qemu img) #"HA\n" "uart-bind.rt layout-bind 串口输出")
      (delete-file img))
    (printf "e2e-test: skipped (no qemu/timeout)\n"))

(printf "e2e-test: ok\n")
