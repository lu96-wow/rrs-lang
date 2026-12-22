#lang racket/base

;; First scheme vertical slice: scheme source -> macro expansion -> scheme
;; frontend -> scheme Core IR -> RV64 image -> QEMU virt exit code check.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         "../../driver.rkt"
         "../../abi/api.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-scheme-slice-~a.bin"))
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
  (printf "tests/backend/scheme-slice: skipped (qemu-system-riscv64 not found)\n")
  (exit 0))

;; arithmetic / if / let / tagged fixnum checks -> 42
(define img1
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let ((a 10) (b 32))
          (if (= (+ a b) 42) 42 0)))
      (provide main))"))
(check-true (> (bytes-length img1) 0))
(exit-code img1 42 "arithmetic/if/let")
;; deterministic image output
(check-equal? img1
              (compile-scheme-source
               "(module (app) scheme
                  (define (main)
                    (let ((a 10) (b 32))
                      (if (= (+ a b) 42) 42 0)))
                  (provide main))"))

;; closures, free variables, nested dynamic calls -> 42
(define img2
  (compile-scheme-source
   "(module (app) scheme
      (define (make x)
        (lambda (y) (lambda (z) (+ (+ x y) z))))
      (define (main)
        (let ((a (make 10)))
          (let ((b (a 20)))
            (b 12))))
      (provide main make))"))
(exit-code img2 42 "closures/free-vars")

;; module globals + provider-first multi-module init/require/provide -> 42
(define img3
  (compile-scheme-source
   "(module (base) scheme
      (define base 10)
      (define (add x) (+ x base))
      (provide base add))
    (module (app) scheme
      (require (base))
      (define (main) (add 32))
      (provide main))"))
(exit-code img3 42 "multi-module globals/init")

;; pairs / constructors / predicates -> 42
(define img4
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let ((p (cons 40 2)))
          (if (pair? p)
              (if (null? (quote ())) (+ (car p) (cdr p)) 0)
              0)))
      (provide main))"))
(exit-code img4 42 "pairs/car/cdr/pair?/null?")

;; local/global set! and boolean primitives -> 42
(define img5
  (compile-scheme-source
   "(module (app) scheme
      (define g 10)
      (define (f x) (begin (set! x (+ x 1)) x))
      (define (main)
        (if (not (eq? (f 41) 42)) 0
            (begin (set! g (+ g 32)) g)))
      (provide main))"))
(exit-code img5 42 "set!/not/eq?")

;; deep non-tail recursion crosses multiple stack segments and returns -> 42
(define img6
  (compile-scheme-source
   "(module (app) scheme
      (define (loop n)
        (if (= n 0) 42 (+ 0 (loop (- n 1)))))
      (define (main) (loop 10000))
      (provide main loop))"))
(exit-code img6 42 "segmented stack recursion")

;; deep recursion with multiple parameters exercises argument copying in the
;; overflow path -> 42
(define img7
  (compile-scheme-source
   "(module (app) scheme
      (define (loop n a b)
        (if (= n 0)
            (if (= a 2010) (if (= b 2032) 42 0) 0)
            (loop (- n 1) (+ a 1) (+ b 1))))
      (define (main) (loop 2000 10 32))
      (provide main loop))"))
(exit-code img7 42 "segmented stack multi-arg recursion")

(printf "tests/backend/scheme-slice: ok\n")
