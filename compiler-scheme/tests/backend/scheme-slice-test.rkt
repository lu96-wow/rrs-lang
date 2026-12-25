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


;; S1: assigned+captured bindings are boxed (letrec / named let / shared mutation)
(define img8
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (letrec ((fact (lambda (n) (if (= n 0) 1 (* n (fact (- n 1)))))))
          (if (= (fact 5) 120) 42 0)))
      (provide main))"))
(exit-code img8 42 "boxed letrec recursion")

(define img9
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let loop ((n 5) (acc 0))
          (if (= n 0) (if (= acc 15) 42 0) (loop (- n 1) (+ acc n)))))
      (provide main))"))
(exit-code img9 42 "boxed named let")

(define img10
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (letrec ((ev? (lambda (n) (if (= n 0) #t (od? (- n 1)))))
                 (od? (lambda (n) (if (= n 0) #f (ev? (- n 1))))))
          (if (ev? 10) (if (od? 9) 42 0) 0)))
      (provide main))"))
(exit-code img10 42 "boxed mutual recursion")

(define img11
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let ((x 1))
          (let ((f (lambda () x)))
            (begin (set! x 42) (f)))))
      (provide main))"))
(exit-code img11 42 "parent set! visible in closure")

(define img12
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let ((x 0))
          (let ((f (lambda () (set! x 42))))
            (begin (f) x))))
      (provide main))"))
(exit-code img12 42 "closure set! visible in parent")

(define img13
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        (let ((x 1))
          (let ((inc (lambda () (set! x (+ x 1)))))
            (let ((get (lambda () x)))
              (begin (inc) (set! x (+ x 10)) (inc)
                     (if (= (get) 13) 42 0))))))
      (provide main))"))
(exit-code img13 42 "shared box parent/child mutation")

;; S1: tail calls reuse the frame (1,000,000 iterations fit in one segment)
(define img14
  (compile-scheme-source
   "(module (app) scheme
      (define (loop n acc)
        (if (= n 0)
            (if (= acc 1000042) 42 0)
            (loop (- n 1) (+ acc 1))))
      (define (main) (loop 1000000 42))
      (provide main))"))
(exit-code img14 42 "tail recursion 1e6 constant stack")

;; tail call with larger target frame, then smaller target frame
(define img15
  (compile-scheme-source
   "(module (app) scheme
      (define (g a b c d e h i j k l m) (+ a m))
      (define (f a) (g a 1 2 3 4 5 6 7 8 9 41))
      (define (main) (f 1))
      (provide main))"))
(exit-code img15 42 "tail call larger target frame")

(define img16
  (compile-scheme-source
   "(module (app) scheme
      (define (g a) (+ a 1))
      (define (f a b c d e h i j k l m) (g (+ a m)))
      (define (main) (f 1 1 1 1 1 1 1 1 1 1 40))
      (provide main))"))
(exit-code img16 42 "tail call smaller target frame")

;; overlapping source temporaries and target parameter slots
(define img17
  (compile-scheme-source
   "(module (app) scheme
      (define (loop n a b c d)
        (if (= n 0)
            (if (= a 10) (if (= b 20) (if (= c 30) (if (= d 40) 42 0) 0) 0) 0)
            (loop (- n 1) b c d a)))
      (define (main) (loop 400000 10 20 30 40))
      (provide main))"))
(exit-code img17 42 "tail call overlapping arg staging")

;; tail call segment overflow: deep non-tail frames (96B each) fill the first
;; segment so the bottom tail call to g (frame-size 224B, staging 168B) fails
;; the staging check and must allocate a new segment with correct underflow.
(define img18
  (compile-scheme-source
   "(module (app) scheme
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
      (provide main))"))
(exit-code img18 42 "tail call segment overflow/underflow")


;; S2: high register pressure spills + caller-save across a call
(define img19
  (compile-scheme-source
   "(module (app) scheme
      (define (callee x) (+ x 1))
      (define (pressure a b c d e f g h i j k l m n o p q r s t u v w x y)
        (let ((rr (callee a)))
          (+ rr (+ b (+ c (+ d (+ e (+ f (+ g (+ h (+ i (+ j (+ k (+ l (+ m (+ n (+ o (+ p (+ q (+ r (+ s (+ t (+ u (+ v (+ w (+ x y))))))))))))))))))))))))))
      (define (main)
        (if (= (pressure 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1) 26) 42 0))
      (provide main callee pressure))"))
(exit-code img19 42 "LIR spills/caller-save high pressure")


;; optimizer regression: repeated non-captured local set! in one block must not
;; alias-corrupt the destination vreg; direct tailcall-devirt with larger target
(define img20
  (compile-scheme-source
   "(module (app) scheme
      (define (f x)
        (begin (set! x 1)
               (set! x (+ x 41))
               (set! x (+ x 0))
               x))
      (define (main) (if (= (f 9) 42) 42 0))
      (provide main f))"))
(exit-code img20 42 "repeated local set! single block")

(define img21
  (compile-scheme-source
   "(module (app) scheme
      (define (main)
        ((lambda (a b c d e f g h i j k) (+ a k))
         1 2 3 4 5 6 7 8 9 10 41))
      (provide main))"))
(exit-code img21 42 "direct tailcall devirtualized larger target")


;; negative traps: mismatched arity must not be compile-error'd by devirt; mul
;; overflow must trap even when low 64 bits look in-range
(define img22
  (compile-scheme-source
   "(module (app) scheme
      (define (main) ((lambda (x) x) 1 2))
      (provide main))"))
(exit-code img22 13 "arity mismatch traps at runtime")

(define img23
  (compile-scheme-source
   "(module (app) scheme
      (define (main) (* 4294967296 4294967296))
      (provide main))"))
(exit-code img23 14 "multiplication overflow traps")

;; 11B: dead segments are reused through the arena free list.  Each deep call
;; crosses multiple stack segments and returns; repeating it would exhaust the
;; 64-segment arena without reuse.
(define img24
  (compile-scheme-source
   "(module (app) scheme
      (define (deep n)
        (if (= n 0) 42 (+ 0 (deep (- n 1)))))
      (define (repeat n)
        (if (= n 0)
            42
            (if (= (deep 5000) 42) (repeat (- n 1)) 0)))
      (define (main) (repeat 30))
      (provide main))"))
(exit-code img24 42 "dead segment free-list reuse")

;; module require/provide projection at runtime
(define img25
  (compile-scheme-source
   "(module (m) scheme
      (define a 10)
      (define b 32)
      (provide (rename-out (a x)) b))
    (module (app) scheme
      (require (scheme base)
               (only-in (m) x)
               (prefix-in n: (m)))
      (define (main) (if (= (+ x n:b) 42) 42 0))
      (provide main))"))
(exit-code img25 42 "module require/provide projection")

(printf "tests/backend/scheme-slice: ok\n")
