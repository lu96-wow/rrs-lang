#lang racket/base

;; First scheme vertical slice: scheme module source -> macro expansion ->
;; resolved scheme core -> MIR -> RV64 image -> QEMU virt exit code check.
;;
;; Main returns a tagged scheme value; halt writes rv directly to the QEMU
;; exit device, so expected exit codes are tagged fixnums modulo 256.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         "../../driver.rkt"
         "../../abi/api.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (tagged-fixnum-exit n)
  (modulo (bitwise-ior (arithmetic-shift n abi-tag-bits) abi-tag-fixnum)
          256))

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

;; fixnum literal + module init/global closure call: main returns fixnum 5
(define img1
  (compile-scheme-source
   "(module (app) scheme
      (define (main) 5)
      (provide main))"))
(exit-code img1 (tagged-fixnum-exit 5) "fixnum literal/global call")

;; fixnum arithmetic + if + only #f is false: main returns fixnum 5
(define img2
  (compile-scheme-source
   "(module (app) scheme
      (define (main) (if #f 0 (if (= (+ 1 2) 3) 5 0)))
      (provide main))"))
(exit-code img2 (tagged-fixnum-exit 5) "fixnum arithmetic/if")

;; closure captures a parameter from its maker: ((make-adder 10) 32) => 42
(define img3
  (compile-scheme-source
   "(module (app) scheme
      (define (make-adder n) (lambda (x) (+ n x)))
      (define (main) ((make-adder 10) 32))
      (provide main))"))
(exit-code img3 (tagged-fixnum-exit 42) "closure capture/indirect call")

;; nested closures propagate captured variables through intervening lambdas:
;; (((f 1) 2) 3) => 6
(define img4
  (compile-scheme-source
   "(module (app) scheme
      (define (f a) (lambda (b) (lambda (c) (+ (+ a b) c))))
      (define (main) (((f 1) 2) 3))
      (provide main))"))
(exit-code img4 (tagged-fixnum-exit 6) "nested closures/capture propagation")

;; mutable module global via set!: (next) twice => fixnum 2
(define img5
  (compile-scheme-source
   "(module (app) scheme
      (define counter 0)
      (define (next) (begin (set! counter (+ counter 1)) counter))
      (define (main) (begin (next) (next)))
      (provide main))"))
(exit-code img5 (tagged-fixnum-exit 2) "global set!/module init")

;; pair/list basics via bump allocation + core primitives: car/cdr/cons/pair?/null?
(define img6
  (compile-scheme-source
   "(module (app) scheme
      (define (main) (car (cdr (cons 1 (cons 2 '())))))
      (provide main))"))
(exit-code img6 (tagged-fixnum-exit 2) "pair cons/car/cdr")

(define img7
  (compile-scheme-source
   "(module (app) scheme
      (define (f x) x)
      (define (main)
        (if (if (pair? (cons 1 2))
                (if (pair? 5) #f
                    (if (pair? f) #f
                        (if (eq? 3 3) (null? '()) #f)))
                #f)
            7 0))
      (provide main))"))
(exit-code img7 (tagged-fixnum-exit 7) "pair?/eq?/null?/if")

;; multi-module require/provide + provider-first module init + cross-module set!
;; base=10 -> set! base=11 -> (add base 32)=43
(define img8
  (compile-scheme-source
   "(module (lib) scheme
      (define (add x y) (+ x y))
      (define base 10)
      (provide add base))
    (module (app) scheme
      (require (lib))
      (define (main) (begin (set! base (+ base 1)) (add base 32)))
      (provide main))"))
(exit-code img8 (tagged-fixnum-exit 43) "multi-module require/provide")

(printf "tests/backend/scheme-slice: ok\n")
