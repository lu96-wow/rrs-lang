#lang racket/base

;; First vertical slice: rt source -> macro expansion -> rt AST -> RV64 image
;; -> QEMU virt exit code check.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         "../../driver.rkt"
         "../../abi/api.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-rt-slice-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes bytes o)))
  (define-values (proc out in err)
    (subprocess #f #f #f qemu
                "-machine" "virt"
                "-bios" "none"
                "-nographic"
                "-monitor" "none"
                "-serial" "none"
                "-smp" "1"
                "-m" "128M"
                "-device" (format "loader,file=~a,addr=0x80000000,cpu-num=0" tmp)))
  (close-output-port in)
  (define done (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post done)))
  (define finished (sync/timeout 5 (semaphore-peek-evt done)))
  (unless finished
    (subprocess-kill proc #t)
    (subprocess-wait proc))
  (close-input-port out)
  (close-input-port err)
  (define status (if finished (subprocess-status proc) 'timeout))
  (delete-file tmp)
  (check-equal? status expected who)
  (void))

(unless qemu
  (printf "tests/backend/rt-slice: skipped (qemu-system-riscv64 not found)\n")
  (exit 0))

;; arithmetic + let -> 42
(define img1
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) 10) ((s64 b) 32))
          (return (+ a b))))
      (provide main))"))
(check-true (> (bytes-length img1) 0))
(exit-code img1 42 "arithmetic/let")

;; direct call + if/comparison -> 7
(define img2
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) (add 10 32)))
          (if (= a 42) (return 7) (return 8))))
      (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
      (provide main add))"))
(exit-code img2 7 "call/if")

;; default rt syntax module macro (cond) -> 5
(define img3
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (cond [#t (return 5)] [else (return 6)]))
      (provide main))"))
(exit-code img3 5 "cond macro")

;; tail-call reuse: deep tail recursion uses constant stack
(define img4
  (compile-rt-source
   "(module (app) rt
      (define (main) s64 (return (loop 10000)))
      (define (loop (s64 x)) s64
        (if (= x 0) (return 42) (return (loop (- x 1)))))
      (provide main loop))"))
(exit-code img4 42 "tail call")

;; deep non-tail recursion crosses multiple stack segments and returns
(define img5
  (compile-rt-source
   "(module (app) rt
      (define (main) s64 (return (loop 10000)))
      (define (loop (s64 x)) s64
        (if (= x 0) (return 42) (return (+ 0 (loop (- x 1))))))
      (provide main loop))"))
(exit-code img5 42 "segmented stack recursion")

;; multi-module globals + module init order (data/bss/global set!):
;; g1=10 (data), gzero=0 (bss), g2=g1+5 (init), g3=g2+1 (init),
;; counter=5 (data), bump increments counter -> 6; main = 10+15+16+6 = 47.
(define img6
  (compile-rt-source
   "(module (base) rt
      (define (s64 g1) 10)
      (define (s64 gzero) 0)
      (define (s64 g2) (+ g1 5))
      (define (s64 counter) 5)
      (define (bump) s64 (begin (set! counter (+ counter 1)) (return counter)))
      (provide g1 gzero g2 counter bump))
    (module (app) rt
      (require (base))
      (define (s64 g3) (+ g2 1))
      (define (main) s64 (return (+ (+ (+ g1 g2) g3) (bump))))
      (provide g3 main))"))
(exit-code img6 47 "multi-module globals/module init")

(printf "tests/backend/rt-slice: ok\n")
