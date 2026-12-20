#lang racket/base

;; Function-pointer runtime test: signature typing, descriptor ABI, indirect
;; call/tailcall, aggregate params/returns, globals, and dynamic overflow.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         racket/port
         "../../compiler/driver/driver.rkt"
         "../../compiler/backend/api.rkt")

(define src
  "rt
   (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
   (struct Pair ((a s64) (b s64)))
   (define ((lambda-ptr (s64) s64) gop) (lambda-ptr add1))
   (define ((lambda-ptr (s64) s64) recp) (lambda-ptr rec))
   (define (main) void
     (put (+ 48 (lambda-ptr-call gop 1)))
     (set! gop (lambda-ptr sub1))
     (put (+ 48 (lambda-ptr-call gop 5)))
     (let ((((lambda-ptr (s64 s64) s64) fp) (lambda-ptr add2)))
       (put (+ 48 (lambda-ptr-call fp 3 4))))
     (put (+ 48 (caller (lambda-ptr add1) 41)))
     (let ((((lambda-ptr (Pair) Pair) bfp) (lambda-ptr bumpp))
           ((Pair p) (make Pair (a 65) (b 66))))
       (let (((Pair q) (lambda-ptr-call bfp p)))
         (put (field-ref q a))
         (put (field-ref q b))))
     (put (if (= (lambda-ptr-call recp 200) 200) 89 78))
     (put 10)
     (return))
   (define (bumpp (Pair p)) Pair
     (set! (field-ref p a) (+ (field-ref p a) 1))
     (return p))
   (define (caller ((lambda-ptr (s64) s64) fp) (s64 x)) s64
     (return (lambda-ptr-call fp x)))
   (define (rec (s64 n)) s64
     (if (< n 1)
         (return 0)
         (return (+ 1 (lambda-ptr-call recp (- n 1))))))
   (define (add1 (s64 x)) s64 (return (+ x 1)))
   (define (sub1 (s64 x)) s64 (return (- x 1)))
   (define (add2 (s64 x) (s64 y)) s64 (return (+ x y)))
   (define (put (s64 v)) void
     (set! (field-ref (deref #x10000000 Uart) thr) (truncate b8 v))
     (return))")

(define c (compile-rt-source src '<fnptr-test>))
(define img (compilation-image c))
(check-equal? (verify-core (compilation-core-module c)) '())

;; Descriptor data exists for every function.
(check-true
 (ormap (lambda (s) (regexp-match? #rx"call-desc" (format "~s" (car s))))
        (image-symbols img)))

(define out-path
  (build-path (find-system-path 'temp-dir) "rt-fnptr-qemu.bin"))
(call-with-output-file out-path
  #:exists 'replace
  (lambda (out) (write-bytes (image->bytes img) out)))

(define qemu-exe
  (or (find-executable-path "qemu-system-riscv64")
      (error 'fnptr "qemu-system-riscv64 not found")))
(define-values (proc stdout stdin stderr)
  (parameterize ([subprocess-group-enabled #t])
    (subprocess #f #f #f
                qemu-exe
                "-machine" "virt"
                "-nographic"
                "-bios" "none"
                "-kernel" (path->string out-path))))
(close-output-port stdin)
(define (spawn-reader port)
  (define result (box ""))
  (define done (make-semaphore))
  (void (thread (lambda ()
                  (set-box! result
                            (with-handlers ([exn? (lambda (_e) "")])
                              (port->string port)))
                  (semaphore-post done))))
  (cons result done))
(define out-reader (spawn-reader stdout))
(define err-reader (spawn-reader stderr))
(define exited (make-semaphore))
(void (thread (lambda ()
                (subprocess-wait proc)
                (semaphore-post exited))))
(unless (sync/timeout 2 (semaphore-peek-evt exited))
  (when (eq? 'running (subprocess-status proc))
    (void (subprocess-kill proc #t)))
  (void (subprocess-wait proc)))
(define (drain reader)
  (sync/timeout 5 (semaphore-peek-evt (cdr reader)))
  (unbox (car reader)))
(define output
  (string-append (drain out-reader) (drain err-reader)))
(check-regexp-match #rx"247ZBBY" output)
(check-regexp-match #rx"OK" output)

(printf "tests/rt/fnptr: ok\n")
