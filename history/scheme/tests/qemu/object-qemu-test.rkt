#lang racket/base

;; Scheme heap objects implemented by runtime/scheme/objects.rt:
;; pair/list, vector, string, bytevector, predicates/accessors, and GC
;; relocation through moving collections.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'm #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-object-qemu.bin"))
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

(define (check-program src value)
  (define output (run-qemu (compile-scheme-image src (scheme-tag-fixnum value))))
  (check-regexp-match #rx"AOK" output))

(define (check-trap src)
  (define output (run-qemu (compile-scheme-image src #f)))
  (check-regexp-match #rx"TRAP" output))

;; pairs and lists
(check-program
 "(module m scheme
    (define (main)
      (let ((p (cons 40 2)))
        (if (pair? p) (+ (car p) (cdr p)) 0))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((xs (list 10 11 12 9)))
        (if (list? xs)
            (if (= (length xs) 4)
                (if (= (list-ref xs 3) 9)
                    (+ (+ (+ (list-ref xs 0) (list-ref xs 1))
                          (list-ref xs 2))
                       (list-ref xs 3))
                    0)
                0)
            0))))"
 42)

;; vectors
(check-program
 "(module m scheme
    (define (main)
      (let ((v (make-vector 3 0)))
        (begin
          (vector-set! v 0 40)
          (vector-set! v 1 2)
          (vector-set! v 2 99)
          (if (vector? v)
              (if (= (vector-length v) 3)
                  (+ (vector-ref v 0) (vector-ref v 1))
                  0)
              0)))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((v (vector 40 2)))
        (+ (vector-ref v 0) (vector-ref v 1)))))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((v (list->vector (list 40 2))))
        (if (vector? v) (+ (vector-ref v 0) (vector-ref v 1)) 0))))"
 42)

;; strings (UTF-8)
(check-program
 "(module m scheme
    (define (main)
      (let ((s (make-string 3 #\\a)))
        (if (string? s)
            (if (= (string-length s) 3)
                (if (eq? (string-ref s 1) #\\a)
                    (if (string=? s
                                  (string-append (make-string 1 #\\a)
                                                 (make-string 2 #\\a)))
                        (if (string=? s (make-string 3 #\\b)) 0 42)
                        0)
                    0)
                0)
            0))))"
 42)

;; bytevectors
(check-program
 "(module m scheme
    (define (main)
      (let ((b (make-bytes 4 0)))
        (begin
          (bytes-set! b 0 10)
          (bytes-set! b 1 20)
          (bytes-set! b 2 12)
          (if (bytes? b)
              (if (= (bytes-length b) 4)
                  (+ (+ (bytes-ref b 0) (bytes-ref b 1))
                     (bytes-ref b 2))
                  0)
              0)))))"
 42)

;; object allocation/GC: live pair/vector/string/bytes survive moving GCs
(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n)
          0
          (begin
            (cons n (cons n n))
            (vector 1 2 3 4)
            (make-string 4 #\\a)
            (make-bytes 8 7)
            (churn (- n 1)))))
    (define (main)
      (let ((keep (cons (make-vector 2 0) (make-string 2 #\\z)))
            (b (make-bytes 2 5)))
        (begin
          (vector-set! (car keep) 0 40)
          (vector-set! (car keep) 1 2)
          (bytes-set! b 0 100)
          (churn 150)
          (if (pair? keep)
              (if (vector? (car keep))
                  (if (string? (cdr keep))
                      (if (bytes? b)
                          (if (= (bytes-ref b 0) 100)
                              (+ (vector-ref (car keep) 0)
                                 (vector-ref (car keep) 1))
                              0)
                          0)
                      0)
                  0)
              0)))))"
 42)

;; constructor arguments are roots across the object-alloc boundary GC
(check-program
 "(module m scheme
    (define (churn-with-keep keep n)
      (if (zero? n)
          0
          (begin
            (cons (car keep) (cdr keep))
            (make-vector 3 (car keep))
            (make-string 4 #\\a)
            (make-bytes 8 7)
            (churn-with-keep keep (- n 1)))))
    (define (main)
      (let ((x (cons (make-vector 1 40) (make-vector 1 2))))
        (begin
          (churn-with-keep x 200)
          (+ (vector-ref (car x) 0)
             (vector-ref (cdr x) 0))))))"
 42)

;; immediates are not heap objects; null?/box? and object predicates stay total
(check-program
 "(module m scheme
    (define (main)
      (if (null? '())
          (if (box? (box 1))
              (if (box? 42)
                  0
                  (if (pair? 42)
                      0
                      (if (vector? 42)
                          0
                          (if (string? 42)
                              0
                              (if (bytes? 42)
                                  0
                                  (if (symbol? 42) 0 42))))))
              0)
          0)))"
 42)

;; invalid car traps through the runtime object helper
(check-trap
 "(module m scheme
    (define (main) (car 42)))")

(printf "tests/scheme/object-qemu: ok\n")
