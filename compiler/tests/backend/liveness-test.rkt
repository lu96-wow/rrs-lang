#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../lang/rt/ast.rkt"
         "../../backend/rv64/liveness.rkt"
         "../../backend/rv64/codegen.rkt"
         "../../backend/rv64/asm.rkt")

;; liveness: call live-out keeps variables used after the call
(define px (rt-param 's64 'x))
(define py (rt-param 's64 'y))
(define let-z (rt-let-binding 'z 's64 (rt-int 1)))
(define call-node
  (rt-call 'helper (vector (rt-var 'x 's64)) 's64))
(define ret-node
  (rt-return (rt-prim '+ (vector (rt-var 'x 's64)
                                 (rt-var 'z 's64)))))
(define let-node
  (rt-let (vector let-z)
          (vector call-node ret-node)))
(define fn
  (rt-function 'main (vector px py) 's64 (vector let-node)))
(define lr (analyze-rt-function-liveness fn))
(define live-after-call (liveness-live-after lr call-node))
(check-true (and (memq px live-after-call) #t))
(check-true (and (memq let-z live-after-call) #t))
(check-false (memq py live-after-call))

;; set! kills the old binding value before rhs; later uses make it live after
(define set-node
  (rt-set! 'x (rt-int 2) 's64))
(define after-set-return
  (rt-return (rt-var 'x 's64)))
(define fn2
  (rt-function 'kill (vector px) 's64
               (vector (rt-begin (vector set-node after-set-return)))))
(define lr2 (analyze-rt-function-liveness fn2))
(check-true (and (memq px (liveness-live-after lr2 set-node)) #t))
(check-false (memq px (liveness-live-before lr2 set-node)))

;; if: variables needed in either branch are live before the test
(define if-node
  (rt-if (rt-bool #t)
         (rt-return (rt-var 'x 's64))
         (rt-return (rt-var 'y 's64))))
(define fn3
  (rt-function 'branch (vector px py) 's64 (vector if-node)))
(define lr3 (analyze-rt-function-liveness fn3))
(define live-before-if (liveness-live-before lr3 if-node))
(check-true (and (memq px live-before-if) #t))
(check-true (and (memq py live-before-if) #t))

;; codegen records a code-map entry with live slot mask at non-tail call
(define helper-fn
  (rt-function 'helper (vector px) 's64
               (vector (rt-return (rt-var 'x 's64)))))
(define worker-fn
  (rt-function 'worker (vector px py) 's64 (vector let-node)))
(define main-fn
  (rt-function 'main #() 's64
               (vector
                (rt-begin
                 (vector
                  (rt-call 'worker
                           (vector (rt-int 1) (rt-int 2))
                           's64)
                  (rt-return (rt-int 0)))))))
(define prog (rt-program 'main (vector main-fn worker-fn helper-fn)))
(define asm (compile-rt-program/asm prog))
(define rich (asm-program-rich-data asm))
(check-not-false (member '(label code_map main) rich))
;; x is slot 0, z is slot 2 => live mask 1 | 4 = 5
(check-not-false (member '(b64 5) rich))

(printf "tests/backend/liveness: ok\n")
