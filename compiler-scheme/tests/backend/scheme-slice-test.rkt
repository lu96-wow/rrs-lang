#lang racket/base

;; Scheme vertical slice: source -> Core IR -> LIR -> RV64 image -> QEMU checks.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../qemu-support.rkt")

(require-qemu! "tests/backend/scheme-slice")

(define slice-det-src "(module (app) scheme
      (define (main)
        (let ((a 10) (b 32))
          (if (= (+ a b) 42) 42 0)))
      (provide main))")

(define slice-det-img (compile-scheme-source slice-det-src))

(check-true (> (bytes-length slice-det-img) 0))

(check-scheme-exit "arithmetic/if/let" slice-det-src 42)

(check-equal? slice-det-img (compile-scheme-source slice-det-src))

(check-scheme-exit "closures/free-vars" "(module (app) scheme
      (define (make x)
        (lambda (y) (lambda (z) (+ (+ x y) z))))
      (define (main)
        (let ((a (make 10)))
          (let ((b (a 20)))
            (b 12))))
      (provide main make))" 42)

(check-scheme-exit "multi-module globals/init" "(module (base) scheme
      (define base 10)
      (define (add x) (+ x base))
      (provide base add))
    (module (app) scheme
      (require (base))
      (define (main) (add 32))
      (provide main))" 42)

(check-scheme-exit "pairs/car/cdr/pair?/null?" "(module (app) scheme
      (define (main)
        (let ((p (cons 40 2)))
          (if (pair? p)
              (if (null? (quote ())) (+ (car p) (cdr p)) 0)
              0)))
      (provide main))" 42)

(check-scheme-exit "set!/not/eq?" "(module (app) scheme
      (define g 10)
      (define (f x) (begin (set! x (+ x 1)) x))
      (define (main)
        (if (not (eq? (f 41) 42)) 0
            (begin (set! g (+ g 32)) g)))
      (provide main))" 42)

(check-scheme-exit "segmented stack recursion" "(module (app) scheme
      (define (loop n)
        (if (= n 0) 42 (+ 0 (loop (- n 1)))))
      (define (main) (loop 10000))
      (provide main loop))" 42)

(check-scheme-exit "segmented stack multi-arg recursion" "(module (app) scheme
      (define (loop n a b)
        (if (= n 0)
            (if (= a 2010) (if (= b 2032) 42 0) 0)
            (loop (- n 1) (+ a 1) (+ b 1))))
      (define (main) (loop 2000 10 32))
      (provide main loop))" 42)

(check-scheme-exit "boxed letrec recursion" "(module (app) scheme
      (define (main)
        (letrec ((fact (lambda (n) (if (= n 0) 1 (* n (fact (- n 1)))))))
          (if (= (fact 5) 120) 42 0)))
      (provide main))" 42)

(check-scheme-exit "boxed named let" "(module (app) scheme
      (define (main)
        (let loop ((n 5) (acc 0))
          (if (= n 0) (if (= acc 15) 42 0) (loop (- n 1) (+ acc n)))))
      (provide main))" 42)

(check-scheme-exit "boxed mutual recursion" "(module (app) scheme
      (define (main)
        (letrec ((ev? (lambda (n) (if (= n 0) #t (od? (- n 1)))))
                 (od? (lambda (n) (if (= n 0) #f (ev? (- n 1))))))
          (if (ev? 10) (if (od? 9) 42 0) 0)))
      (provide main))" 42)

(check-scheme-exit "parent set! visible in closure" "(module (app) scheme
      (define (main)
        (let ((x 1))
          (let ((f (lambda () x)))
            (begin (set! x 42) (f)))))
      (provide main))" 42)

(check-scheme-exit "closure set! visible in parent" "(module (app) scheme
      (define (main)
        (let ((x 0))
          (let ((f (lambda () (set! x 42))))
            (begin (f) x))))
      (provide main))" 42)

(check-scheme-exit "shared box parent/child mutation" "(module (app) scheme
      (define (main)
        (let ((x 1))
          (let ((inc (lambda () (set! x (+ x 1)))))
            (let ((get (lambda () x)))
              (begin (inc) (set! x (+ x 10)) (inc)
                     (if (= (get) 13) 42 0))))))
      (provide main))" 42)

(check-scheme-exit "tail recursion 1e6 constant stack" "(module (app) scheme
      (define (loop n acc)
        (if (= n 0)
            (if (= acc 1000042) 42 0)
            (loop (- n 1) (+ acc 1))))
      (define (main) (loop 1000000 42))
      (provide main))" 42)

(check-scheme-exit "tail call larger target frame" "(module (app) scheme
      (define (g a b c d e h i j k l m) (+ a m))
      (define (f a) (g a 1 2 3 4 5 6 7 8 9 41))
      (define (main) (f 1))
      (provide main))" 42)

(check-scheme-exit "tail call smaller target frame" "(module (app) scheme
      (define (g a) (+ a 1))
      (define (f a b c d e h i j k l m) (g (+ a m)))
      (define (main) (f 1 1 1 1 1 1 1 1 1 1 40))
      (provide main))" 42)

(check-scheme-exit "tail call overlapping arg staging" "(module (app) scheme
      (define (loop n a b c d)
        (if (= n 0)
            (if (= a 10) (if (= b 20) (if (= c 30) (if (= d 40) 42 0) 0) 0) 0)
            (loop (- n 1) b c d a)))
      (define (main) (loop 400000 10 20 30 40))
      (provide main))" 42)

(check-scheme-exit "tail call segment overflow/underflow" "(module (app) scheme
      (define (inc z) (+ z 1))
      (define (g a b c d e h i j k l m n o p q r s t u v) (inc (+ a v)))
      (define (tail-from-bottom n)
        (if (= n 0)
            (g 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 40)
            (tail-from-bottom (- n 1))))
      (define (deep n)
        (if (= n 0)
            (+ 0 (tail-from-bottom 100))
            (+ 0 (deep (- n 1)))))
      (define (main) (deep 677))
      (provide main))" 42)

(check-scheme-exit "LIR spills/caller-save high pressure" "(module (app) scheme
      (define (callee x) (+ x 1))
      (define (pressure a b c d e f g h i j k l m n o p q r s t u v w x y)
        (let ((rr (callee a)))
          (+ rr (+ b (+ c (+ d (+ e (+ f (+ g (+ h (+ i (+ j (+ k (+ l (+ m (+ n (+ o (+ p (+ q (+ r (+ s (+ t (+ u (+ v (+ w (+ x y))))))))))))))))))))))))))
      (define (main)
        (if (= (pressure 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1) 26) 42 0))
      (provide main callee pressure))" 42)

(check-scheme-exit "repeated local set! single block" "(module (app) scheme
      (define (f x)
        (begin (set! x 1)
               (set! x (+ x 41))
               (set! x (+ x 0))
               x))
      (define (main) (if (= (f 9) 42) 42 0))
      (provide main f))" 42)

(check-scheme-exit "direct tailcall devirtualized larger target" "(module (app) scheme
      (define (main)
        ((lambda (a b c d e f g h i j k) (+ a k))
         1 2 3 4 5 6 7 8 9 10 41))
      (provide main))" 42)

(check-scheme-exit "arity mismatch traps at runtime" "(module (app) scheme
      (define (main) ((lambda (x) x) 1 2))
      (provide main))" 13)

(check-scheme-exit "multiplication overflow traps" "(module (app) scheme
      (define (main) (* 4294967296 4294967296))
      (provide main))" 14)

(check-scheme-exit "dead segment free-list reuse" "(module (app) scheme
      (define (deep n)
        (if (= n 0) 42 (+ 0 (deep (- n 1)))))
      (define (repeat n)
        (if (= n 0)
            42
            (if (= (deep 5000) 42) (repeat (- n 1)) 0)))
      (define (main) (repeat 30))
      (provide main))" 42)

(check-scheme-exit "module require/provide projection" "(module (m) scheme
      (define a 10)
      (define b 32)
      (provide (rename-out (a x)) b))
    (module (app) scheme
      (require (scheme base)
               (only-in (m) x)
               (prefix-in n: (m)))
      (define (main) (if (= (+ x n:b) 42) 42 0))
      (provide main))" 42)

(run-scheme-batch! "tests/backend/scheme-slice")

(printf "tests/backend/scheme-slice: ok\n")
