#lang racket/base

;; Flat image + boot + QEMU smoke test for the rebuilt backend.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/port
         racket/path
         "../../core/api.rkt")

(define b32 '(bnum 32 #t))
(define b8 '(bnum 8 #f))

(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (c l) (core-c l))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))

(define (main-const-fun)
  (make-core-fun 'main 'main '() b32
                 (list (make-core-vreg 0 b32 'local "v" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'const #f (v 0) (im 42)))
                            (ins 'ret #f (v 0))))
                 #f))

(define (callee-fun)
  (make-core-fun 'callee 'callee
                 (list (make-core-param 0 b32 'x))
                 b32
                 (list (make-core-vreg 0 b32 'param "x" #f)
                       (make-core-vreg 1 b32 'local "r" #f))
                 (list (make-core-slot 0 b32 'param "x"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'load #f b32 (v 0) (s 0) (im 0))
                                  (ins 'binop #f 'add (v 1) (v 0) (im 1)))
                            (ins 'ret #f (v 1))))
                 #f))

(define (call-main-fun)
  (make-core-fun 'main 'main '() b32
                 (list (make-core-vreg 0 b32 'local "arg" #f)
                       (make-core-vreg 1 b32 'local "r" #f)
                       (make-core-vreg 2 '(ptr b8) 'local "uart" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'const #f (v 0) (im 7))
                                  (ins 'call #f (v 1) (c 'callee) (v 0) 'ret0)
                                  (ins 'const #f (v 2) (im #x10000000))
                                  (ins 'store #f b8 (v 2) (im 0) (im 65))
                                  )
                            (ins 'ret #f (v 1))))
                 #f))

(define (module-image module)
  (define result (run-module-backend module))
  (check-equal? (cadr (assq 'diagnostics (cdr result))) '())
  (define module-asm (cadr (assq 'asm (cdr result))))
  (define code-items (append (boot-items 'main 'halt) (asm-items module-asm)))
  (make-image code-items (boot-data-items)))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "compiler-rebuild-core-qemu.bin"))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define timeout-exe (or (find-executable-path "timeout")
                          (error 'image-qemu "timeout not found")))
  (define qemu-exe (or (find-executable-path "qemu-system-riscv64")
                       (error 'image-qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (subprocess #f #f #f
                timeout-exe "2"
                qemu-exe
                "-machine" "virt"
                "-nographic"
                "-bios" "none"
                "-kernel" (path->string path)))
  (close-output-port stdin)
  (define out (port->string stdout))
  (define err (port->string stderr))
  (subprocess-wait proc)
  (string-append out err))

;; ---------------------------------------------------------------------------
;; main returns a constant: boot setup + return sequence

(define const-image
  (module-image (make-core-module 'm '() (list (main-const-fun)))))
(check-true (image? const-image))
(check-true (> (bytes-length (image->bytes const-image)) 0))
(define const-output (run-qemu const-image))
(check-regexp-match #rx"OK" const-output)

;; ---------------------------------------------------------------------------
;; main calls callee, writes 'A' to UART, then returns: call/frame/return

(define call-image
  (module-image (make-core-module 'm '()
                                  (list (call-main-fun) (callee-fun)))))
(define call-output (run-qemu call-image))
(check-regexp-match #rx"AOK" call-output)

(printf "tests/core/image-qemu: ok\n")
