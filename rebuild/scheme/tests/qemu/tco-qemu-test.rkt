#lang racket/base

;; Tail-call optimization (scheme):
;;   - direct static calls (self and mutual recursion) emit core `tailcall`;
;;   - dynamic fixed-arity closure calls (local lambdas / named let) emit
;;     `tailcall-app`, reusing the current frame and copying hidden env slots;
;;   - rest-arity dynamic tail calls use the semantic call+return fallback;
;;   - tailcall-app still compiles rest-closure fallback allocation/GC safely.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-scheme-tco-~a.bin" tag)))
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f qemu-exe
                  "-machine" "virt" "-nographic" "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)
  (define out-box (box ""))
  (define done (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define c (read-char stdout))
                (unless (eof-object? c)
                  (set-box! out-box (string-append (unbox out-box) (string c)))
                  (loop))))
            (semaphore-post done)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"AOK" o)
                (regexp-match? #rx"TRAP" o)
                (regexp-match? #rx"STACK OVERFLOW" o)
                (>= n 240))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (compile-program src)
  (compile-scheme-source src 'tco #:expected (scheme-tag-fixnum 42)))

(define (check-program tag src)
  (define comp (compile-program src))
  (check-equal? (verify-core (scheme-compilation-core-module comp)) '())
  (define output (run-qemu (scheme-compilation-image comp) tag))
  (unless (regexp-match? #rx"AOK" output)
    (error 'check-program "~a failed: ~s" tag output)))

;; deep direct self recursion
(check-program
 "tail-self"
 "(module m scheme
    (define (loop n acc)
      (if (zero? n) acc (loop (- n 1) (+ acc 1))))
    (define (main)
      (if (= (loop 100000 0) 100000) 42 0)))")

;; mutual module-function recursion
(check-program
 "tail-mutual"
 "(module m scheme
    (define (even-loop n) (if (zero? n) #t (odd-loop (- n 1))))
    (define (odd-loop n) (if (zero? n) #f (even-loop (- n 1))))
    (define (main)
      (if (even-loop 100000) 42 0)))")

;; dynamic tailcall through a fixed-arity local closure (named let)
(check-program
 "tail-named-let"
 "(module m scheme
    (define (main)
      (let loop ((n 100000) (acc 0))
        (if (zero? n)
            (if (= acc 100000) 42 0)
            (loop (- n 1) (+ acc 1))))))")

;; dynamic tailcall closure with a captured environment slot (boxed loop var
;; plus captured outer parameter)
(check-program
 "tail-env-copy"
 "(module m scheme
    (define (run k)
      (let loop ((n 100000) (acc 0))
        (if (zero? n)
            (+ acc k)
            (loop (- n 1) (+ acc 1)))))
    (define (main)
      (if (= (run 42) 100042) 42 0)))")

;; dynamic tailcall to a rest-arity closure reuses the frame while allocating
;; a fresh rest list each iteration (exercises GC slow-path restart)
(check-program
 "tail-rest-arity"
 "(module m scheme
    (define (start n)
      (letrec ((loop (lambda args
                       (let ((n (car args)))
                         (if (zero? n)
                             42
                             (loop (- n 1)))))))
        (loop n)))
    (define (main)
      (if (= (start 100000) 42) 42 0)))")

;; `apply` in tail position emits tailcall-app-list (fixed and rest callees)
(check-program
 "tail-apply-fixed"
 "(module m scheme
    (define (loop n acc)
      (if (zero? n)
          acc
          (apply loop (list (- n 1) (+ acc 1)))))
    (define (main)
      (if (= (loop 100000 0) 100000) 42 0)))")

(check-program
 "tail-apply-rest"
 "(module m scheme
    (define (start n)
      (letrec ((loop (lambda args
                       (let ((n (car args)))
                         (if (zero? n)
                             42
                             (apply loop (list (- n 1))))))))
        (apply loop (list n))))
    (define (main)
      (if (= (start 100000) 42) 42 0)))")

;; static tailcall with overlapping source/destination slots still reuses frame
(check-program
 "tail-static-overlap"
 "(module m scheme
    (define (swap-loop n a b)
      (if (zero? n) a (swap-loop (- n 1) b a)))
    (define (main)
      (if (= (swap-loop 100000 42 0) 42) 42 0)))")

;; core inspection: tail calls are termini, not call+ret
(define tail-core-src
  "(module m scheme
     (define (dloop n) (if (zero? n) 42 (dloop (- n 1))))
     (define (aloop n) (apply dloop (list n)))
     (define (main)
       (if (= (dloop 10) 42)
           (if (= (aloop 10) 42)
               (let loop ((n 10)) (if (zero? n) 42 (loop (- n 1))))
               0)
           0)))")
(define tail-comp (compile-program tail-core-src))
(define tail-core (scheme-compilation-core-module tail-comp))
(define (find-fun label)
  (findf (lambda (f) (equal? (core-fun-label f) label))
         (core-module-funs tail-core)))
(check-true
 (ormap (lambda (f)
          (ormap (lambda (b)
                   (eq? (core-instr-op (core-block-term b)) 'tailcall))
                 (core-fun-blocks f)))
        (core-module-funs tail-core)))
(check-true
 (ormap (lambda (f)
          (ormap (lambda (b)
                   (eq? (core-instr-op (core-block-term b)) 'tailcall-app))
                 (core-fun-blocks f)))
        (core-module-funs tail-core)))
(check-true
 (ormap (lambda (f)
          (ormap (lambda (b)
                   (eq? (core-instr-op (core-block-term b))
                        'tailcall-app-list))
                 (core-fun-blocks f)))
        (core-module-funs tail-core)))

(printf "tests/scheme/tco-qemu: ok\n")
