#lang racket/base

;; e2e：asm entry + 静态首帧 + bind-rt-entry。
;; asm 只设置 s7-s11 并跳到 rt boot；rt boot 调 main，再调 rt.exit 输出换行。

(require rackunit
         "../../driver/api.rkt"
         "util.rkt")

(define forms
  '((module app rt
      (require rt)
      (provide boot)
      (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
      (bind-rt-entry boot)
      (define (main) void
        (set! (field-ref (b64->ptr #x10000000) Uart thr) (truncate b8 66))
        (return))
      (define (boot) void
        (main)
        (when #t (exit #x10000000))
        (return)))
    (module m layout
      (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
      (region rodata (after text)      (size #x1000)  (align 16) (flags r))
      (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
      (region bss    (after data)      (size #x20000) (align 16) (flags r w))
      (place rt.boot text text)
      (place app text text)
      (entry (rt.boot start)))))

(check-image-output!
 (lambda (img)
   (define c (compile-program forms))
   (call-with-output-file img #:exists 'replace
     (lambda (o) (write-bytes (program-compilation-image c) o))))
 #"B\n"
 "asm-boot")

(printf "e2e-asm-boot: ok\n")
