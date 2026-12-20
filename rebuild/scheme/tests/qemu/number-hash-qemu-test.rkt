#lang racket/base

;; Scheme exact integers (fixnum/bignum) and hash tables:
;;   - bignum literals through reader/parse/lower and runtime allocation
;;   - normalized fixnum results, arbitrary precision + - * quotient remainder
;;     modulo, signed quotient/remainder/modulo, predicates/comparisons/min/max
;;   - safe racket/fixnum-style operations (fx*) and overflow/contract traps
;;   - mutable/immutable hash tables, equal?/eqv?/eq? modes, assoc-list
;;     population, growth while preserving identity, remove/clear/tombstones
;;   - GC relocation of bignum and hash handle/storage objects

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

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "rt-compiler-scheme-number-hash-~a.bin" tag)))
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
                (>= n 60))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (check-program src value tag)
  (define output (run-qemu (compile-scheme-image src (scheme-tag-fixnum value))
                           tag))
  (check-regexp-match #rx"AOK" output))

(define (check-trap src tag)
  (define output (run-qemu (compile-scheme-image src #f) tag))
  (check-regexp-match #rx"TRAP" output))

;; ---------------------------------------------------------------------------
;; exact integer tower: literals, arithmetic, comparison, safe fixnum ops, GC

(define (all-conditions->if conditions)
  (foldr (lambda (c acc) (format "(if ~a ~a 0)" c acc))
         "42"
         conditions))

(define arithmetic-conditions
  '("(number? 1152921504606846976)"
    "(integer? 1152921504606846976)"
    "(exact-integer? 1152921504606846976)"
    "(bignum? 1152921504606846976)"
    "(not (fixnum? 1152921504606846976))"
    "(fixnum? most-positive-fixnum)"
    "(bignum? (+ 1152921504606846976 1))"
    "(= (- 1152921504606846976 1) 1152921504606846975)"
    "(fixnum? (- 1152921504606846976 1))"
    "(= (+ 1152921504606846976 1152921504606846976) 2305843009213693952)"
    "(= (* 1152921504606846976 1152921504606846976) 1329227995784915872903807060280344576)"
    "(= (quotient 1329227995784915872903807060280344576 1152921504606846976) 1152921504606846976)"
    "(= (remainder (+ 1329227995784915872903807060280344576 3) 1152921504606846976) 3)"
    "(= (quotient (- 0 1152921504606846976) 3) (- 0 384307168202282325))"
    "(= (remainder (- 0 1152921504606846976) 3) (- 0 1))"
    "(= (modulo (- 0 100000000000000000001) 1000000000000000000) 999999999999999999)"
    "(= (modulo 100 (- 0 3)) (- 0 2))"
    "(= (abs (- 0 1329227995784915872903807060280344576)) 1329227995784915872903807060280344576)"
    "(= (min 1152921504606846976 1329227995784915872903807060280344576) 1152921504606846976)"
    "(= (max 1152921504606846976 1329227995784915872903807060280344576) 1329227995784915872903807060280344576)"
    "(even? 1152921504606846976)"
    "(odd? 1152921504606846977)"
    "(= (add1 1152921504606846976) 1152921504606846977)"
    "(= (sub1 1152921504606846976) 1152921504606846975)"
    "(< (- 0 1329227995784915872903807060280344576) 1152921504606846976 1329227995784915872903807060280344576)"
    "(= (fx+ 40 2) 42)"
    "(= (fx- 44 2) 42)"
    "(= (fx* 6 7) 42)"
    "(= (fxquotient 85 2) 42)"
    "(= (fxremainder 85 2) 1)"
    "(= (fxmodulo (- 0 85) 3) 2)"
    "(= (fxabs (- 0 42)) 42)"
    "(= (fx- (- 0 42)) 42)"
    "(fx< 1 2 3 4)"
    "(= (fxmin 3 1 2) 1)"
    "(= (fxmax 3 1 2) 3)"
    "(= (fxxor 63 21) 42)"
    "(= (fxnot (- 0 43)) 42)"
    "(= (fxlshift 21 1) 42)"
    "(= (fxrshift 84 1) 42)"
    "(= (fixnum-width) 61)"
    "(eqv? 1152921504606846976 1152921504606846976)"
    "(equal? (make-string 3 #\\a) (make-string 3 #\\a))"
    "(equal? (make-bytes 2 5) (make-bytes 2 5))"
    "(equal? (list 1 2) (list 1 2))"
    "(equal? (vector 1 2) (vector 1 2))"
    "(= (quotient most-negative-fixnum (- 0 1)) 1152921504606846976)"
    "(= (modulo (- 0 1152921504606846977) 1152921504606846976) 1152921504606846975)"
    "(= (modulo 1152921504606846977 (- 0 1152921504606846976)) (- 0 1152921504606846975))"))

(check-program
 (format "(module m scheme
            (define (main) ~a))"
         (all-conditions->if arithmetic-conditions))
 42 "arith")

;; GC relocation of bignum results and hash handles/storage across growth.
(check-program
 "(module m scheme
    (define (churn n)
      (if (= n 0)
          0
          (begin
            (cons n (cons n n))
            (vector 1 2 3 4)
            (make-string 4 #\\a)
            (make-bytes 8 7)
            (churn (- n 1)))))
    (define (fill h n)
      (if (= n 0)
          #t
          (begin
            (hash-set! h n (+ 1000 n))
            (fill h (- n 1)))))
    (define (main)
      (let ((x 1152921504606846976)
            (big 1329227995784915872903807060280344576)
            (h (make-hash)))
        (begin
          (fill h 30)
          (hash-set! h big 17)
          (hash-set! h (vector x 2) 25)
          (churn 160)
          (if (= (quotient (- (* x x) 1) x) 1152921504606846975)
              (if (= (hash-ref h big 0) 17)
                  (if (= (hash-ref h (vector x 2) 0) 25)
                      (if (= (hash-length h) 32)
                          (if (= (hash-ref h 17 0) 1017)
                              42
                              0)
                          0)
                      0)
                  0)
              0)))))"
 42 "gc")

;; ---------------------------------------------------------------------------
;; hash tables: mutable/immutable, modes, assoc population, remove/clear

(define hash-conditions
  '("(hash? (make-hash))"
    "(hash-equal? (make-hash))"
    "(mutable-hash? (make-hash))"
    "(immutable-hash? (hash 1 40 2 2))"
    "(hash-eq? (hasheq 1 40 2 2))"
    "(hash-eqv? (hasheqv 1 40 2 2))"
    "(= (+ (hash-ref (hash 1 40 2 2) 1) (hash-ref (hasheq 1 40 2 2) 2)) 42)"
    "(= (hash-ref (make-hash) 9 42) 42)"
    "(= (hash-ref (make-hash (list (cons 1 40) (cons 2 2))) 1) 40)"
    "(= (hash-ref (make-hash (list (list 1 40) (list 2 2))) 2) 2)"
    "(= (hash-ref (make-hash (list (cons 1 1) (cons 1 40) (cons 2 2))) 1) 40)"
    "(= (hash-length (make-hash (list (cons 1 1) (cons 1 40) (cons 2 2)))) 2)"
    "(= (hash-ref (make-hash (list (cons 1 42))) 1 0) 42)"
    "(let ((h (make-hash))) (begin (hash-set! h 1 40) (hash-set! h 2 2) (if (hash-has-key? h 1) (if (hash-has-key? h 3) #f (= (+ (hash-ref h 1) (hash-ref h 2)) 42)) #f)))"
    "(let ((h (make-hash))) (begin (hash-set! h 1 1) (hash-remove! h 1) (if (hash-has-key? h 1) #f (if (= (hash-length h) 0) (begin (hash-set! h 1 42) (if (= (hash-length h) 1) (= (hash-ref h 1 0) 42) #f)) #f))))"
    "(let ((h (make-hash))) (begin (hash-set! h 1 2) (hash-clear! h) (if (hash-empty? h) (= (hash-length h) 0) #f)))"
    "(let ((h (make-hash))) (begin (hash-set! h (list 1 2) 42) (= (hash-ref h (list 1 2) 0) 42)))"
    "(let ((h (make-hasheq))) (begin (hash-set! h (list 1 2) 42) (= (hash-ref h (list 1 2) 0) 0)))"
    "(let ((h (make-hash))) (begin (hash-set! h (make-string 3 #\\a) 42) (= (hash-ref h (make-string 3 #\\a) 0) 42)))"
    "(let ((h (hash 1 40))) (let ((h2 (hash-set h 2 2))) (if (hash? h2) (if (immutable-hash? h2) (if (= (hash-length h2) 2) (if (= (hash-ref h2 1 0) 40) (if (= (hash-ref h2 2 0) 2) (if (hash-has-key? h 2) #f #t) #f) #f) #f) #f) #f)))"))

(check-program
 (format "(module m scheme
            (define (fill h n)
              (if (= n 0)
                  #t
                  (begin
                    (hash-set! h n (+ 1000 n))
                    (fill h (- n 1)))))
            (define (main)
              (if (if (fill (make-hash) 30) #t #f)
                  ~a
                  0)))"
         (all-conditions->if
          (append hash-conditions
                  '("(let ((h (make-hash))) (if (fill h 30) (if (= (hash-length h) 30) (if (= (hash-ref h 17 0) 1017) (if (= (hash-ref h 30 0) 1030) #t #f) #f) #f) #f))"
                    "(let ((h (make-hash))) (if (fill h 20) (begin (hash-remove! h 5) (hash-remove! h 19) (hash-set! h 5 40) (if (= (hash-length h) 19) (if (= (hash-ref h 5 0) 40) (= (hash-ref h 19 0) 0) #f) #f)) #f))"))))
 42 "hash")

;; ---------------------------------------------------------------------------
;; traps: division by zero, safe fixnum overflow/non-fixnum, hash contract

(check-trap "(module m scheme (define (main) (quotient 1 0)))" "divzero")
(check-trap "(module m scheme (define (main) (fx+ most-positive-fixnum 1)))" "fxoverflow")
(check-trap "(module m scheme (define (main) (fx+ 1 1152921504606846976)))" "fxnonfix")
(check-trap "(module m scheme (define (main) (hash-ref (make-hash) 1)))" "hashmissing")
(check-trap "(module m scheme (define (main) (hash-set! (hash 1 2) 3 4)))" "hashimmutable")
(check-trap "(module m scheme (define (main) (make-hash (list 1))))" "badassoc")

(printf "tests/scheme/number-hash-qemu: ok\n")
