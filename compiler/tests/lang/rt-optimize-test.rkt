#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/types.rkt")

(define (compile-opt src)
  (define-values (p d)
    (compile-rt-source/diags src '<opt-test> #:entry '(app)))
  (unless p (error 'compile-opt "frontend failed: ~a" (diagnostics->string d)))
  p)

(define (main-body p)
  (define m (vector-ref (rt-program-modules p) 0))
  (for/first ([f (in-vector (rt-module-functions m))]
              #:when (eq? (rt-function-source-name f) 'main))
    (rt-function-body f)))

(define (unwrap-single-block e)
  (let loop ([x e])
    (if (and (rt-block? x)
             (= (vector-length (rt-block-exprs x)) 1))
        (loop (vector-ref (rt-block-exprs x) 0))
        x)))

(define (last-expr e)
  (define x (unwrap-single-block e))
  (if (rt-block? x)
      (vector-ref (rt-block-exprs x)
                  (sub1 (vector-length (rt-block-exprs x))))
      x))

;; let constant propagation into body
(define p1
  (compile-opt
   "(module (app) rt
      (define (main) b64
        (let (((b64 x) 3)) (+ x 4)))
      (entry main))"))
(define b1 (main-body p1))
(check-true (rt-block? b1))
(define let1 (vector-ref (rt-block-exprs b1) 0))
(check-true (rt-let? let1))
(check-true (rt-int? (vector-ref (rt-block-exprs (rt-let-body let1)) 0)))
(check-equal? (rt-int-value (vector-ref (rt-block-exprs (rt-let-body let1)) 0)) 7)

;; written let binding is not propagated
(define p2
  (compile-opt
   "(module (app) rt
      (define (main) b64
        (let (((b64 x) 1))
          (begin (set! x 2) x)))
      (entry main))"))
(define b2 (main-body p2))
(define let2 (vector-ref (rt-block-exprs b2) 0))
(define body2 (rt-let-body let2))
;; last expression remains a var read (not constant 1)
(check-true (rt-var? (last-expr body2)))

;; constant function call folding (all args constant)
(define p3
  (compile-opt
   "(module (app) rt
      (define (k (b64 unused)) b64 42)
      (define (main) b64 (k (+ 1 2)))
      (entry main))"))
(define b3 (main-body p3))
(check-equal? (rt-int-value (vector-ref (rt-block-exprs b3) 0)) 42)

;; constant function written with explicit return also folds
(define p3b
  (compile-opt
   "(module (app) rt
      (define (k (b64 unused)) b64 (return 42))
      (define (main) b64 (k 7))
      (entry main))"))
(define b3b (main-body p3b))
(check-equal? (rt-int-value (vector-ref (rt-block-exprs b3b) 0)) 42)

;; non-constant arg prevents call folding
(define p4
  (compile-opt
   "(module (app) rt
      (define (k (b64 unused)) b64 42)
      (define (main) b64
        (let (((b64 y) 1))
          (begin (set! y 2) (k y))))
      (entry main))"))
(define b4 (main-body p4))
(define let4 (vector-ref (rt-block-exprs b4) 0))
(define body4 (rt-let-body let4))
(check-true (rt-call? (last-expr body4)))

;; division by zero is not folded
(define p5
  (compile-opt
   "(module (app) rt
      (define (main) b64 (/ 4 0))
      (entry main))"))
(define b5 (main-body p5))
(define prim5 (vector-ref (rt-block-exprs b5) 0))
(check-true (rt-prim? prim5))
(check-equal? (rt-prim-op prim5) '/)

;; shift count masks to target width: b8 shift 9 == shift 1 => 2
(define p6
  (compile-opt
   "(module (app) rt
      (define (main) b8
        (shl (truncate b8 1) (truncate b8 9)))
      (entry main))"))
(define b6 (main-body p6))
(define c6 (vector-ref (rt-block-exprs b6) 0))
(check-true (rt-int? c6))
(check-equal? (rt-int-value c6) 2)
(check-equal? (rt-int-type c6) 'b8)

(printf "tests/lang/rt-optimize: ok\n")
