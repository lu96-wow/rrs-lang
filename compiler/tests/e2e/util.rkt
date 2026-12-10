#lang racket/base

;; QEMU e2e 公共工具。
;;
;; 每个 e2e 用例单独一个文件，run.rkt 会把它们作为独立进程并行跑；
;; 这样慢的 QEMU 等待不会串行累加。

(require rackunit
         racket/file
         racket/system
         racket/port)

(provide qemu-available?
         check-image-output!)

(define qemu (find-executable-path "qemu-system-riscv64"))
(define timeout-cmd (find-executable-path "timeout"))

(define (qemu-available?)
  (and qemu timeout-cmd))

(define (run-qemu image [secs 2])
  (define out (make-temporary-file "rt-e2e-~a.out"))
  (define cmd (format "~a ~a qemu-system-riscv64 -machine virt -nographic -bios none -kernel ~a > ~a 2>/dev/null"
                      timeout-cmd secs
                      (path->string (path->complete-path image))
                      (path->string (path->complete-path out))))
  (system cmd)
  (define bs (file->bytes out))
  (delete-file out)
  bs)

;; write! 接收镜像输出路径；只有 qemu 可用时才真正编译、运行。
(define (check-image-output! write! expected label [secs 2])
  (cond
    [(qemu-available?)
     (define img (make-temporary-file "rt-e2e-~a.bin"))
     (dynamic-wind
      void
      (lambda ()
        (write! img)
        (check-equal? (run-qemu img secs) expected label))
      (lambda ()
        (when (file-exists? img)
          (delete-file img))))]
    [else
     (printf "e2e: skipped ~a (no qemu/timeout)\n" label)]))
