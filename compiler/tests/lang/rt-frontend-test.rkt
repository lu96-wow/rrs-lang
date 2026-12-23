#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/declarations.rkt")

(define (compile-ok src [entry '(app)])
  (define-values (p d)
    (compile-rt-source/diags src '<rt-test> #:entry entry))
  (unless p (eprintf "compile failed: ~a\nSRC:~a\n" (diagnostics->string d) src))
  (check-not-false p)
  p)

(define (compile-err src [entry '(app)])
  (define-values (p d)
    (compile-rt-source/diags src '<rt-test> #:entry entry))
  (check-false p)
  (check-true (pair? d))
  d)

(define (first-function-body p)
  (define m (vector-ref (rt-program-modules p) 0))
  (define f (vector-ref (rt-module-functions m) 0))
  (rt-function-body f))

;; ---------------------------------------------------------------------------
;; scalar/global/control flow/let/set!/while

(define p1
  (compile-ok
   "(module (app) rt
      (define (b64 g0) 0)
      (define (b64 g1) (+ 1 2))
      (define (main) b64
        (let (((b64 i) 0) ((b64 s) 0))
          (begin
            (while (< i 3)
              (begin (set! s (+ s i)) (set! i (+ i 1))))
            (if (= s 3) (+ s g1 g0) 0))))
      (entry main))"))
(check-true (rt-program? p1))
(define m1 (vector-ref (rt-program-modules p1) 0))
(check-equal? (vector-length (rt-module-globals m1)) 2)
(check-equal? (rt-global-init-kind (vector-ref (rt-module-globals m1) 0))
              'loader-zero)
(check-equal? (rt-global-init-kind (vector-ref (rt-module-globals m1) 1))
              'runtime-init)
;; constant folding: g1 initializer (+ 1 2) becomes 3
(check-true (rt-int? (rt-global-init (vector-ref (rt-module-globals m1) 1))))
(check-equal? (rt-int-value (rt-global-init (vector-ref (rt-module-globals m1) 1))) 3)
;; if test (= s 3) is not all-constant, remains rt-if
(define body1 (first-function-body p1))
(check-true (rt-block? body1))

;; ---------------------------------------------------------------------------
;; struct/layout/array/place/load/store/pointer

(define p2
  (compile-ok
   "(module (app) rt
      (struct Pair ((b64 a) (b8 b)))
      (layout-struct Box (size 24) (align 8) ((b8 flag 0) (b64 val 8)))
      (define (main) b64
        (let (((Pair p) (make Pair (a 7) (b 9)))
              (((array b64 3) arr) (array-of b64 1 2 3))
              (((ptr b64) pv) (addr-of (field-ref p a))))
          (begin
            (set! (deref pv) (index-ref arr 1))
            (store b64 pv 0 (+ (field-ref p a) (load b64 pv 0)))
            (let (((Box z) (make-zero Box)))
              (+ (field-ref p a)
                 (load b64 (ptr-add pv 0) 0)
                 (offsetof Box val))))))
      (entry main))"))
(define body2 (first-function-body p2))
(check-true (rt-block? body2))

;; same field name in two different structs resolves by base/owner type
(void
 (compile-ok
  "(module (app) rt
    (struct A ((b64 x)))
    (struct B ((b64 x) (b8 y)))
    (define (main) b64
      (let (((A a) (make A (x 1)))
            ((B b) (make B (x 2) (y 3))))
        (+ (field-ref a x) (field-ref b x))))
    (entry main))"))

;; ---------------------------------------------------------------------------
;; casts / queries

(define p3
  (compile-ok
   "(module (app) rt
      (struct S ((b64 a) (b8 b)))
      (define (main) b64
        (let (((b8 x) (truncate b8 255))
              ((b16 y) (zext b16 x))
              ((s32 z) (sext s32 (truncate s8 -1))))
          (+ (sext b64 z) (sizeof S) (alignof S) (offsetof S b)
             (array-bytes (array b64 3)))))
      (entry main))"))
;; queries are folded to b64 constants by optimize
(define body3 (first-function-body p3))
(check-true (rt-block? body3))

;; ---------------------------------------------------------------------------
;; lambda-ptr / cond => / default syntax

(define p4
  (compile-ok
   "(module (app) rt
      (define (recv (bool b)) b64 (if b 10 20))
      (lambda-ptr recvptr recv)
      (define (main) b64
        (cond
          [(= 1 2) 99]
          [#t => recvptr]
          [else 0]))
      (entry main))"))
(check-true (rt-program? p4))

;; ---------------------------------------------------------------------------
;; inline asm basic

(define p5
  (compile-ok
   "(module (app) rt
      (define (main) b64
        (let (((b64 x) 1))
          (asm
            (bind ((in x a) (out x o) (temp t (b64))))
            (effects)
            (fixed-reg t x5)
            (add t a 1)
            (add o t 0))))
      (entry main))"))
(check-true (rt-program? p5))

;; ---------------------------------------------------------------------------
;; modules require/provide/rename/prefix and replace

(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 base) 7)
     (provide S base))
   (module (app) rt
     (require (prefix-in l: (only-in (lib) base)))
     (define (main) b64 l:base)
     (entry main))"))

(void
 (compile-ok
  "(module (app) rt
     (define (b64 x) 1)
     (replace (define (b64 x) 2))
     (define (main) b64 x)
     (entry main))"))

;; ---------------------------------------------------------------------------
;; diagnostics / negative cases

(check-true
 (pair? (compile-err "(module (app) rt (+ 1 2) (define (main) void (begin)) (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (b64 x) 1)
            (define (b64 x) 2)
            (define (main) void (begin))
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (main) b64 (if 1 2 3))
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (main) bool (bitcast bool (truncate b8 2)))
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (struct S ((b64 a) (b64 b)))
            (define (main) S (make S (a 1)))
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (struct S ((b64 a)))
            (define (main) b64 (field-ref 1 no-such-field))
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (main) b64
              (let (((b64 x) 1))
                (asm (bind ((temp t (b64))))
                     (effects)
                     (fixed-reg x x5)
                     (add t t 1))))
            (entry main))")))


;; fixed-reg accepts ABI register aliases and normalizes them.
(void
 (compile-ok
  "(module (app) rt
     (define (main) s64
       (let (((s64 x) 1))
         (asm (bind ((inout x a) (temp t (s64))))
              (effects)
              (fixed-reg t t0)
              (addi t a 1)
              (addi a t 0))))
     (entry main))"))

;; storage-position types cannot be void/never.
(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (void x) (begin))
            (define (main) s64 1)
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (f (void x)) s64 1)
            (define (main) s64 1)
            (entry main))")))

(check-true
 (pair? (compile-err
         "(module (app) rt
            (define (main) s64
              (let (((void x) (begin))) 1))
            (entry main))")))

;; diagnostic rendering with synthetic origin must not fail/shadow origin-tag
(define origin-diag
  (make-diagnostic* 'rt 'test "origin diagnostic"
                    (origin 'rt 'test (srcloc '<t> 1 2)) #f #f))
(check-true (regexp-match? #rx"origin diagnostic" (diagnostic->string origin-diag)))

;; malformed nested require path is diagnosed, not a host contract exception
(check-true
 (pair? (compile-err
         "(module (app) rt
            (require (except-in (prefix-in x: (lib)) f))
            (define (main) void (begin))
            (entry main))")))

(printf "tests/lang/rt-frontend: ok\n")
