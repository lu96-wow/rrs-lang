#lang racket/base

;; Scheme bounded continuation / prompt / abort / callcc / composable QEMU.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         racket/port
         racket/string
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'm #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-continuation.bin"))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f
                  qemu-exe
                  "-machine" "virt"
                  "-nographic"
                  "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)
  (define out-box (box ""))
  (define done (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define ch (read-char stdout))
                (unless (eof-object? ch)
                  (set-box! out-box (string-append (unbox out-box) (string ch)))
                  (loop))))
            (semaphore-post done)))
  (define err-box (box ""))
  (define edone (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define ch (read-char stderr))
                (unless (eof-object? ch)
                  (set-box! err-box (string-append (unbox err-box) (string ch)))
                  (loop))))
            (semaphore-post edone)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 60))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (sync/timeout 5 (semaphore-peek-evt edone))
  (string-append (unbox out-box) (unbox err-box)))

(define (check-program src value)
  (define output (run-qemu (compile-scheme-image src (scheme-tag-fixnum value))))
  (check-regexp-match #rx"AOK" output))

(define (check-trap src)
  (define output (run-qemu (compile-scheme-image src #f)))
  (check-regexp-match #rx"TRAP" output))

;; prompt normal return, optional tag/handler defaults
(check-program
 "(module m scheme
    (define (main)
      (let ((tag (make-continuation-prompt-tag)))
        (call-with-continuation-prompt (lambda () 42) tag))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (call-with-continuation-prompt (lambda () 42))))"
 42)

;; call/cc escape
(check-program
 "(module m scheme
    (define (main)
      (call-with-current-continuation
        (lambda (k) (+ 1 (k 42))))))"
 42)

;; call/cc multi-shot / re-entrant capture and restore
(check-program
 "(module m scheme
    (define saved #f)
    (define count 0)
    (define (test)
      (call-with-current-continuation
        (lambda (c) (set! saved c) 1)))
    (define (main)
      (let ((v (test)))
        (if (= v 1)
            (if (= count 0)
                (begin (set! count 1) (saved 2))
                3)
            (+ v 40)))))"
 42)

;; composable continuation: boundary return resumes caller C
(check-program
 "(module m scheme
    (define saved #f)
    (define (main)
      (let ((a (call-with-continuation-prompt
                (lambda ()
                  (+ 10 (call-with-composable-continuation
                         (lambda (k) (set! saved k) 12))))
                (default-continuation-prompt-tag)
                (lambda (v) v))))
        (let ((b (saved -12)))
          (if (= a 22) (if (= b -2) 42 1) 2)))))"
 42)

;; composable capture bounded by an outer prompt across an inner prompt
(check-program
 "(module m scheme
    (define saved #f)
    (define (main)
      (let ((t1 (make-continuation-prompt-tag))
            (t2 (make-continuation-prompt-tag)))
        (let ((a (call-with-continuation-prompt
                  (lambda ()
                    (+ 10 (call-with-composable-continuation
                           (lambda (k) (set! saved k) 12) t1)))
                  t1
                  (lambda (v) v))))
          (let ((b (saved -12)))
            (if (= a 22) (if (= b -2) 42 1) 2))))))"
 42)

;; abort to prompt handler; nested abort skips inner prompt and handler
(check-program
 "(module m scheme
    (define (main)
      (let ((tag (make-continuation-prompt-tag)))
        (call-with-continuation-prompt
          (lambda () (abort-current-continuation tag 41))
          tag
          (lambda (v) (+ v 1))))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((t (make-continuation-prompt-tag)))
        (call-with-continuation-prompt
          (lambda ()
            (call-with-continuation-prompt
              (lambda () (abort-current-continuation t 41))
              (make-continuation-prompt-tag)
              (lambda (v) 0)))
          t
          (lambda (v) (+ v 1))))))"
 42)

;; escape continuation and nested call/cc across prompts
(check-program
 "(module m scheme
    (define (main)
      (call-with-escape-continuation (lambda (k) (+ 1 (k 42))))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((tag1 (make-continuation-prompt-tag))
            (tag2 (make-continuation-prompt-tag)))
        (call-with-continuation-prompt
          (lambda ()
            (call-with-current-continuation
              (lambda (k)
                (call-with-continuation-prompt
                  (lambda () (k 42))
                  tag2
                  (lambda (v) 0)))
              tag1))
          tag1
          (lambda (v) 0)))))"
 42)

;; dynamic-wind escape runs post before delivering the escape value
(check-program
 "(module m scheme
    (define log (quote ()))
    (define (main)
      (let ((v (call-with-current-continuation
                (lambda (esc)
                  (dynamic-wind
                    (lambda () (set! log (cons 1 log)))
                    (lambda () (esc 40))
                    (lambda () (set! log (cons 2 log))))))))
        (if (= v 40)
            (if (= (length log) 2)
                (if (= (car log) 2) 42 0)
                0)
            0))))"
 42)

;; dynamic-wind transition order with composable continuation apply
(check-program
 "(module m scheme
    (define saved #f)
    (define syms (quote ()))
    (define (main)
      (let ((tag (make-continuation-prompt-tag)))
        (let ((a (call-with-continuation-prompt
                  (lambda ()
                    (dynamic-wind
                      (lambda () (set! syms (cons 1 syms)))
                      (lambda ()
                        (+ 10 (call-with-composable-continuation
                               (lambda (k) (set! saved k) 12) tag)))
                      (lambda () (set! syms (cons 2 syms)))))
                  tag
                  (lambda (v) v))))
          (let ((b (saved -10)))
            (if (= a 22)
                (if (= b 0)
                    (if (equal? syms (quote (2 1 2 1))) 42 1)
                    2)
                3))))))"
 42)

;; GC: continuation snapshot frames and owner survive moving collection
(check-program
 "(module m scheme
    (define saved #f)
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (f b)
      (let ((v (call-with-current-continuation
                (lambda (k) (set! saved k) 1))))
        (if (= v 1)
            (begin (churn 300) (saved 40))
            (+ v (+ (unbox b) 1)))))
    (define (main)
      (let ((b (box 1)))
        (f b))))"
 42)

;; call/ec returns proc's normal value when the escape continuation is unused
(check-program
 "(module m scheme
    (define (main)
      (call/ec (lambda (k) 42))))"
 42)

;; call/ec escape travels winders (post runs before delivering the value)
(check-program
 "(module m scheme
    (define log (quote ()))
    (define (main)
      (let ((v (call/ec
                (lambda (esc)
                  (dynamic-wind
                    (lambda () (set! log (cons 1 log)))
                    (lambda () (esc 40))
                    (lambda () (set! log (cons 2 log))))))))
        (if (= v 40)
            (if (= (length log) 2)
                (if (= (car log) 2) 42 0)
                0)
            0))))"
 42)

;; nested call/ec escapes to the outer fresh prompt
(check-program
 "(module m scheme
    (define (main)
      (call/ec (lambda (k1)
        (call/ec (lambda (k2) (k1 40)))))))"
 40)

;; applying an escape continuation after call/ec returned traps
(check-trap
 "(module m scheme
    (define saved #f)
    (define (main)
      (let ((v (call/ec (lambda (k) (set! saved k) 1))))
        (saved 2))))")

;; applying a non-composable continuation after its prompt exited traps
(check-trap
 "(module m scheme
    (define saved #f)
    (define (main)
      (let ((tag (make-continuation-prompt-tag)))
        (let ((v (call-with-continuation-prompt
                   (lambda ()
                     (call/cc (lambda (k) (set! saved k) 1) tag))
                   tag
                   (lambda (v) v))))
          (saved 2)))))")

;; GC reclaims unreachable continuation snapshots (bounded arena reused
;; across many captures + moving collections).
(check-program
 "(module m scheme
    (define saved #f)
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (loop n)
      (if (zero? n) 42
          (begin
            (call/cc (lambda (k) (set! saved k) 0))
            (churn 24)
            (loop (- n 1)))))
    (define (main) (loop 400)))"
 42)

;; A live saved continuation's snapshot survives other captures + GC sweeps
;; (free-list reuse must not overwrite or reclaim a marked snapshot).
(check-program
 "(module m scheme
    (define saved #f)
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (discard n)
      (if (zero? n) 0
          (begin
            (call/cc (lambda (k) k 0))
            (churn 8)
            (discard (- n 1)))))
    (define (f)
      (let ((v (call/cc (lambda (k) (set! saved k) 1))))
        (if (= v 1)
            (begin (discard 200) (churn 200) (saved 41))
            (+ v 1))))
    (define (main) (f)))"
 42)

;; v1 single-value continuation called with too many arguments traps
(check-trap
 "(module m scheme
    (define (main)
      (call-with-current-continuation
        (lambda (k) (k 1 2)))))")

(printf "tests/scheme/continuation-qemu: ok\n")
