#lang racket/base

;; Scheme compound constants and literal data: quoted lists/pairs/vectors/
;; strings/bytes/chars, literal expressions, canonical nested symbols, and GC
;; survival through moving collections.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'constant #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "rt-compiler-scheme-const-qemu-~a.bin" tag)))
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
                (define c (read-char stdout))
                (unless (eof-object? c)
                  (set-box! out-box (string-append (unbox out-box) (string c)))
                  (loop))))
            (semaphore-post done)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 80))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (check-program tag src)
  (define output
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (error 'check-program "~a compile failed: ~a" tag
                              (exn-message e)))])
      (run-qemu (compile-scheme-image src (scheme-tag-fixnum 42)) tag)))
  (unless (regexp-match? #rx"AOK" output)
    (error 'check-program "~a failed: ~s" tag output)))

(define (check-trap tag src)
  (define output (run-qemu (compile-scheme-image src #f) tag))
  (check-regexp-match #rx"TRAP" output))

;; quoted list / improper pair / nested symbols
(check-program "quote-list"
 "(module m scheme
    (define (main)
      (let ((xs '(40 2 foo))
            (p '(40 . 2)))
        (if (pair? xs)
            (if (list? xs)
                (if (= (length xs) 3)
                    (if (eq? (list-ref xs 2) 'foo)
                        (if (= (car p) 40)
                            (if (= (cdr p) 2)
                                (+ (+ (list-ref xs 0) (list-ref xs 1)) 0)
                                0)
                            0)
                        0)
                    0)
                0)
            0))))")

;; vector literal (both bare and quoted) and per-occurrence object identity
(check-program "vector-literal"
 "(module m scheme
    (define (main)
      (let ((v #(40 2))
            (q '#(1 2)))
        (if (vector? v)
            (if (= (vector-length v) 2)
                (if (= (vector-ref v 0) 40)
                    (if (= (vector-ref v 1) 2)
                        (begin
                          (vector-set! q 0 99)
                          (if (= (vector-ref q 0) 99)
                              (if (= (vector-ref '#(1 2) 0) 1) 42 0)
                              0))
                        0)
                    0)
                0)
            0))))")

;; string and bytes literals
(check-program "string-bytes"
 "(module m scheme
    (define (main)
      (let ((s \"foo\")
            (b #u8(10 20 255)))
        (if (string? s)
            (if (= (string-length s) 3)
                (if (eq? (string-ref s 0) #\\f)
                    (if (string=? s
                                  (string-append
                                   (make-string 1 #\\f)
                                   (string-append
                                    (make-string 1 #\\o)
                                    (make-string 1 #\\o))))
                        (if (bytes? b)
                            (if (= (bytes-length b) 3)
                                (if (= (bytes-ref b 0) 10)
                                    (+ (bytes-ref b 1)
                                       (+ (bytes-ref b 2) -233))
                                    0)
                                0)
                            0)
                        0)
                    0)
                0)
            0))))")

;; nested literal data: strings/vectors/chars inside quoted lists
(check-program "nested"
 "(module m scheme
    (define (main)
      (let ((x '(\"ab\" #(3 #\\c) (foo . bar))))
        (if (pair? x)
            (if (string? (car x))
                (if (= (string-length (car x)) 2)
                    (let ((v (car (cdr x))))
                      (if (vector? v)
                          (if (= (vector-ref v 0) 3)
                              (if (eq? (vector-ref v 1) #\\c)
                                  (if (eq? (car (car (cdr (cdr x)))) 'foo)
                                      42
                                      0)
                                  0)
                              0)
                          0))
                    0)
                0)
            0))))")

;; constants survive moving GC; nested children stay valid and symbol
;; identity inside compound constants stays canonical
(check-program "gc"
 "(module m scheme
    (define (churn n)
      (if (zero? n)
          0
          (begin
            (cons n n)
            (vector 1 2 3 4)
            (make-string 2 #\\x)
            (make-bytes 6 3)
            (churn (- n 1)))))
    (define kept '(foo \"abc\" #u8(1 2) #(10 20)))
    (define (main)
      (begin
        (churn 120)
        (let ((tail (cdr kept)))
          (if (eq? (car kept) 'foo)
              (if (string=? (car tail) \"abc\")
                  (if (= (bytes-ref (car (cdr tail)) 1) 2)
                      (if (= (vector-ref (car (cdr (cdr tail))) 0) 10)
                          42
                          0)
                      0)
                  0)
              0)))))")

;; quote of a bignum nested in a list
(check-program "nested-bignum"
 "(module m scheme
    (define (main)
      (let ((xs '(170141183460469231731687303715884105727)))
        (if (= (car xs) 170141183460469231731687303715884105727)
            42
            0))))")


;; case dispatches quoted datum lists with Racket-style equal? comparison
(check-program "case"
 "(module m scheme
    (define (main)
      (if (= (case 'foo
              [(bar) 0]
              [(foo) 42]
              [else 0])
             42)
          (if (= (case \"abc\"
                  [(\"def\") 0]
                  [(\"abc\") 42]
                  [else 0])
                 42)
              (if (= (case '(a b)
                      [((a c)) 0]
                      [((a b)) 42]
                      [else 0])
                     42)
                  42
                  0)
              0)
          0)))")


;; quasiquote template + unquote + splicing + vector/dotted templates
(check-program "quasiquote"
 "(module m scheme
    (define (main)
      (let ((x 40)
            (ys (list 1 2)))
        (let ((z `(a ,x ,@ys))
              (v `#(10 ,x))
              (d `(a . ,x)))
          (if (eq? (car z) 'a)
              (if (= (length z) 4)
                  (if (= (car (cdr z)) 40)
                      (if (= (car (cdr (cdr z))) 1)
                          (if (= (car (cdr (cdr (cdr z)))) 2)
                              (if (= (vector-ref v 1) 40)
                                  (if (= (cdr d) 40)
                                      (if (= (car `(,(let ((y 20)) (+ y 22)))) 42)
                                          42
                                          0)
                                      0)
                                  0)
                              0)
                          0)
                      0)
                  0)
              0)))))")

(printf "tests/scheme/constant-qemu: ok\n")
