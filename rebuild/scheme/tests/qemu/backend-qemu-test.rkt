#lang racket/base

;; Scheme source -> core IR -> 2-word-frame backend -> image -> QEMU smoke.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/port
         racket/path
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
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-qemu.bin"))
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
  (define err-box (box ""))
  (define edone (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define c (read-char stderr))
                (unless (eof-object? c)
                  (set-box! err-box (string-append (unbox err-box) (string c)))
                  (loop))))
            (semaphore-post edone)))
  ;; Wait briefly for the expected UART output instead of always sleeping 2s.
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 40))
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

;; direct call + let-based lambda application + if/and/or/equality
(check-program
 "(module m scheme
    (define (add x y) (+ x y))
    (define (main)
      (let ((a (add 40 2)))
        (if (= a 42) (and (< 1 2) (or #f a)) 0))))"
 42)

;; cond / not / comparisons
(check-program
 "(module m scheme
    (define (main)
      (cond
        ((not #t) 0)
        ((>= 1 2) 1)
        (else 42))))"
 42)

;; module global read + set!
(check-program
 "(module m scheme
    (define g 1)
    (define (main)
      (begin (set! g (+ g 41)) g)))"
 42)

;; direct recursion
(check-program
 "(module m scheme
    (define (sum n)
      (if (zero? n) 0 (+ n (sum (- n 1)))))
    (define (main) (sum 6)))"
 21)

;; deep recursion crosses a segmented-stack overflow and returns via underflow
(check-program
 "(module m scheme
    (define (sum n)
      (if (zero? n) 0 (+ n (sum (- n 1)))))
    (define (main) (sum 200)))"
 20100)

;; closures: no free vars, captured immutable value, captured mutable box,
;; shared box between two closures, and box primitives
(check-program
 "(module m scheme
    (define (main)
      (let ((f (lambda (x) (+ x 1))))
        (f 41))))"
 42)

(check-program
 "(module m scheme
    (define (make-adder n) (lambda (x) (+ x n)))
    (define (main) ((make-adder 40) 2)))"
 42)

(check-program
 "(module m scheme
    (define (make-counter n)
      (lambda () (begin (set! n (+ n 1)) n)))
    (define (main) (let ((c (make-counter 40))) (c))))"
 41)

(check-program
 "(module m scheme
    (define (make-pair-counter n)
      (let ((inc (lambda () (set! n (+ n 1)) n))
            (get (lambda () n)))
        (begin (inc) (inc) (get))))
    (define (main) (make-pair-counter 40)))"
 42)

(check-program
 "(module m scheme
    (define (main)
      (let ((b (box 40)))
        (set-box! b (+ (unbox b) 2))
        (unbox b))))"
 42)

;; self-recursive closure through a box; n=200 also crosses segmented-stack
;; overflow through the dynamic closure call slow path and returns via underflow.
(check-program
 "(module m scheme
    (define (make-sum)
      (let ((f #f))
        (set! f (lambda (n) (if (zero? n) 0 (+ n (f (- n 1))))))
        f))
    (define (main) ((make-sum) 6)))"
 21)

(check-program
 "(module m scheme
    (define (make-sum)
      (let ((f #f))
        (set! f (lambda (n) (if (zero? n) 0 (+ n (f (- n 1))))))
        f))
    (define (main) ((make-sum) 200)))"
 20100)

;; GC: live closure/box survive at least one semispace flip during deep
;; recursion with garbage boxes; pointers in stack slots/closure/box update.
(check-program
 "(module m scheme
    (define (make-counter n)
      (lambda () (begin (set! n (+ n 1)) n)))
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (main)
      (let ((c (make-counter 41)))
        (begin (churn 300) (c)))))"
 42)

;; GC: module global cell is a precise root and is updated after moving.
(check-program
 "(module m scheme
    (define g #f)
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (main)
      (begin
        (set! g (box 41))
        (churn 300)
        (+ (unbox g) 1))))"
 42)

;; GC across dynamic closure recursion and segmented-stack underflow:
;; the self-recursive closure and its captured box move during collection.
(check-program
 "(module m scheme
    (define (make-sum)
      (let ((f #f))
        (begin
          (set! f (lambda (n)
                    (if (zero? n)
                        0
                        (begin
                          (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
                          (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
                          (+ n (f (- n 1)))))))
          f)))
    (define (main) ((make-sum) 200)))"
 20100)

;; Control objects v1: prompt/winder/mark objects are precise GC roots/fields.
;; Prompt chain survives moving GC; nested prompt pops restore the outer chain.
(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (main)
      (let ((outer (make-continuation-prompt-tag))
            (inner (make-continuation-prompt-tag)))
        (if (eq? outer inner)
            0
            (call-with-continuation-prompt
             (lambda ()
               (let ((a (call-with-continuation-prompt
                         (lambda ()
                           (churn 300)
                           (if (continuation-prompt-available? inner) 40 0))
                         inner
                         (lambda (x) 0))))
                 (if (continuation-prompt-available?
                      (default-continuation-prompt-tag))
                     0
                     (+ a (if (continuation-prompt-available? outer) 2 0)))))
             outer
             (lambda (x) 0))))))"
 42)

;; Continuation marks survive moving GC: key/value boxes and the mark chain
;; are updated; head-first lookup returns the matching value.
(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (main)
      (let ((k (box 7)))
        (with-continuation-mark k (box 1)
          (with-continuation-mark k (box 35)
            (begin
              (churn 300)
              (let ((v (continuation-mark-set-first k (box 0))))
                (+ (unbox v) 7))))))))"
 42)

;; dynamic-wind normal path runs pre/thunk/post in order; winder object and
;; captured pre/post closures are precise GC fields.
(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n) 0
          (begin
            (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
            (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
            (churn (- n 1)))))
    (define (main)
      (let ((log (box 0)))
        (let ((v (dynamic-wind
                   (lambda () (set-box! log (+ (unbox log) 1)))
                   (lambda () (begin (churn 300) 40))
                   (lambda () (set-box! log (+ (unbox log) 2))))))
          (+ v (unbox log))))))"
 43)

;; dynamic call checks: non-procedure rator and arity mismatch both trap
(check-trap
 "(module m scheme
    (define (main) (let ((x 42)) (x))))")

(check-trap
 "(module m scheme
    (define (main) (let ((f (lambda (x) x))) (f 1 2))))")

;; case-lambda: arity dispatch across clauses, duplicate arity first-match,
;; closure capture/shared box, nested case-lambda, and GC relocation.
(check-program
 "(module m scheme
    (define f (case-lambda
                [() 0]
                [(x) x]
                [(x y) (+ x y)]))
    (define (main) (+ (f) (f 1) (f 40 2))))"
 43)

(check-program
 "(module m scheme
    (define f (case-lambda
                [(x) 999]
                [(x) x]
                [(x y) (+ x y)]))
    (define (main) (f 42)))"
 999)

(check-program
 "(module m scheme
    (define (main)
      (let ((make (lambda (n)
                    (case-lambda
                      [() n]
                      [(x) (+ n x)]
                      [(x y) (+ n x y)]))))
        (let ((g (make 1)))
          (+ (g) (g 1) (g 40 1))))))"
 45)

;; A set!-mutated captured variable is one shared box across all clauses.
(check-program
 "(module m scheme
    (define (main)
      (let ((counter 0))
        (let ((f (case-lambda
                   [() counter]
                   [(x) (begin (set! counter (+ counter x)) counter)])))
          (begin
            (f 40)
            (f 2)
            (f))))))"
 42)

;; Case closure free values are relocated by moving GC.
(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n) 0
          (begin
            (cons n n)
            (make-vector 2 n)
            (make-bytes 8 1)
            (churn (- n 1)))))
    (define (main)
      (let ((v (make-vector 1 40)))
        (let ((g (case-lambda
                   [() (vector-ref v 0)]
                   [(x) (+ (vector-ref v 0) x)])))
          (begin
            (churn 400)
            (g 2))))))"
 42)

;; no matching clause and an empty case-lambda both trap.
(check-trap
 "(module m scheme
    (define f (case-lambda [() 1] [(x) x]))
    (define (main) (f 1 2)))")

(check-trap
 "(module m scheme
    (define f (case-lambda))
    (define (main) (f)))")

;; case-lambda dotted/rest clauses: dotted list, exact required (empty rest),
;; bare rest matching zero/many args, source-order interaction, and rest list
;; relocation across a later GC.
(check-program
 "(module m scheme
    (define f (case-lambda
                [(x . rest) (length (cons x rest))]
                [args 0]))
    (define (main) (f 1 2 3 4)))"
 4)

(check-program
 "(module m scheme
    (define f (case-lambda
                [(x y . rest) (length rest)]))
    (define (main) (f 10 20)))"
 0)

(check-program
 "(module m scheme
    (define f (case-lambda
                [() 99]
                [args (length args)]))
    (define (main) (f 1 2 3 4 5)))"
 5)

(check-program
 "(module m scheme
    (define f (case-lambda
                [(x) 1]
                [(x y) 2]
                [(x . rest) (+ 10 (length rest))]
                [args (+ 20 (length args))]))
    (define (main)
      (+ (f 1) (+ (f 1 2) (+ (f 1 2 3) (f 1 2 3 4))))))"
 28)

(check-program
 "(module m scheme
    (define f (case-lambda
                [(x y . rest)
                 (+ (+ x y)
                    (if (pair? rest)
                        (+ (car rest)
                           (if (pair? (cdr rest)) (car (cdr rest)) 0))
                        0))]))
    (define (main) (f 1 2 39 0)))"
 42)

(check-program
 "(module m scheme
    (define (churn n)
      (if (zero? n) 0
          (begin
            (cons n n)
            (make-vector 2 n)
            (churn (- n 1)))))
    (define f (case-lambda
                [(x . rest)
                 (begin
                   (churn 200)
                   (+ x (length rest)))]))
    (define (main) (f 40 1 2)))"
 42)

;; Force the rest-list allocation itself through the GC slow path: 450 dead
;; pairs fill the semispace, then 298 extra pointer args need a 7.1KB pair
;; block.  GC relocates v and the caller's argument slots; the retried app
;; builds the rest list from the relocated slots.
(define case-rest-gc-src
  (string-append
   "(module m scheme\n"
   "  (define (churn n)\n"
   "    (if (zero? n) 0 (begin (cons n n) (churn (- n 1)))))\n"
   "  (define f (case-lambda\n"
   "              [(a . rest)\n"
   "               (+ (vector-ref a 0)\n"
   "                  (vector-ref (car rest) 1)\n"
   "                  (length rest))]))\n"
   "  (define (main)\n"
   "    (let ((v (vector 40 2)))\n"
   "      (begin\n"
   "        (churn 450)\n"
   "        (f v"
   (apply string-append (make-list 298 " v"))
   ")))))"))
(check-program case-rest-gc-src 340)

;; Ordinary variadic lambda / module define and apply.
(check-program
 "(module m scheme
    (define (main)
      (let ((f (lambda (a . rest) (+ a (length rest)))))
        (f 1 2 3))))"
 3)

(check-program
 "(module m scheme
    (define (main) ((lambda args (length args)) 1 2 3)))"
 3)

(check-program
 "(module m scheme
    (define (f a . rest) (+ a (length rest)))
    (define (main) (f 1 2 3)))"
 3)

(check-program
 "(module m scheme
    (define (sum-list xs)
      (if (null? xs) 0 (+ (car xs) (sum-list (cdr xs)))))
    (define (sum . xs) (sum-list xs))
    (define (main) (sum 1 2 3 4)))"
 10)

(check-program
 "(module m scheme
    (define (main) (apply (lambda (a b) (+ a b)) '(40 2))))"
 42)

(check-program
 "(module m scheme
    (define (main) (apply (lambda (a b) (+ a b)) 40 '(2))))"
 42)

(check-program
 "(module m scheme
    (define (main) (apply (lambda args (length args)) '(1 2 3 4))))"
 4)

(check-program
 "(module m scheme
    (define f (case-lambda [(x) x] [(x . r) (+ x (length r))]))
    (define (main) (apply f 1 '(2 3))))"
 3)

(check-trap
 "(module m scheme
    (define (main) (apply (lambda (x) x) 1)))")

(printf "tests/scheme/backend-qemu: ok\n")
