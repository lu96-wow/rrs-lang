#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../lang/rt/ast.rkt"
         "../../backend/rv64/mir.rkt"
         "../../backend/rv64/liveness.rkt"
         "../../backend/rv64/layout.rkt"
         "../../backend/rv64/frame.rkt"
         "../../backend/rv64/codegen.rkt"
         "../../backend/rv64/asm.rkt")

(define (find-inst-index f pred)
  (define body (mir-function-body f))
  (for/first ([inst (in-vector body)]
              [i (in-naturals)]
              #:when (pred inst))
    i))

;; ---------------------------------------------------------------------------
;; rt lowering -> MIR: liveness keeps live variables at a call safepoint

(define px (rt-param 's64 0 'x))
(define py (rt-param 's64 1 'y))
(define let-z (rt-let-binding 2 'z 's64 (rt-int 1 's64)))
(define call-node
  (rt-call 'helper (vector (rt-var 0 'x 's64)) 's64))
(define ret-node
  (rt-return (rt-prim '+ 's64 (vector (rt-var 0 'x 's64)
                                 (rt-var 2 'z 's64)))))
(define worker-fn
  (rt-function 'worker (vector px py) 's64
               (vector (rt-let (vector let-z)
                               (vector call-node ret-node)))))
(define helper-fn
  (rt-function 'helper (vector px) 's64
               (vector (rt-return (rt-var 0 'x 's64)))))
(define main-fn
  (rt-function 'main #() 's64
               (vector
                (rt-return
                 (rt-int 0 's64)))))
(define prog
  (rt-program 'main (vector main-fn worker-fn helper-fn) #() #()))
(define mir-prog (lower-rt-program prog))
(define mir-worker
  (for/first ([f (in-vector (mir-program-functions mir-prog))]
              #:when (eq? (mir-function-name f) 'worker))
    f))
(define worker-analysis (analyze-mir-function mir-worker))
(define call-idx
  (find-inst-index mir-worker
                   (lambda (inst)
                     (and (mir-call? inst)
                          (eq? (mir-call-callee inst) 'helper)))))
(check-not-false call-idx)
(check-true (mir-analysis-safepoint? worker-analysis call-idx))
;; x is param slot 0, let-bound z is virtual slot 2 -> physical slots 0 and 2.
(define live-slots (mir-analysis-safepoint-live-slots worker-analysis call-idx))
(check-not-false (member 0 live-slots))
(check-not-false (member 2 live-slots))
(check-equal? live-slots '(0 2))

;; codegen records the live mask from MIR liveness in rodata.
(define asm (compile-rt-program/asm prog))
(define rich (asm-program-rich-data asm))
(check-not-false (member '(label code_map worker) rich))
;; bits 0 and 2 => 1 | 4 = 5
(check-not-false (member '(b64 5) rich))

;; ---------------------------------------------------------------------------
;; compiler temporaries participate in liveness and live-maps
;;
;; (+ (helper 10) (helper 20)): the first call result is stored in a fresh
;; MIR temporary slot that must stay live across the second call.

(define first-result-call
  (rt-call 'helper (vector (rt-int 10 's64)) 's64))
(define second-result-call
  (rt-call 'helper (vector (rt-int 20 's64)) 's64))
(define temp-main
  (rt-function 'main #() 's64
               (vector
                (rt-return (rt-prim '+ 's64 (vector first-result-call
                                               second-result-call))))))
(define temp-prog
  (rt-program 'main (vector temp-main helper-fn) #() #()))
(define temp-mir-prog (lower-rt-program temp-prog))
(define temp-mir-main (vector-ref (mir-program-functions temp-mir-prog) 0))
(define temp-analysis (analyze-mir-function temp-mir-main))
;; Find both calls in order; inspect the second one.
(define call-indexes
  (for/list ([inst (in-vector (mir-function-body temp-mir-main))]
             [i (in-naturals)]
             #:when (mir-call? inst))
    i))
(check-equal? (length call-indexes) 2)
(define second-idx (cadr call-indexes))
(define temp-live-vslots
  (mir-analysis-safepoint-live-vslots temp-analysis second-idx))
(define temp-live-slots
  (mir-analysis-safepoint-live-slots temp-analysis second-idx))
;; the first call's result is a MIR temporary, live across the second call
(define first-dst (mir-call-dst (vector-ref (mir-function-body temp-mir-main)
                                           (car call-indexes))))
(check-not-false (member first-dst temp-live-vslots))
(define first-phys (mir-analysis-physical-slot temp-analysis first-dst))
(check-not-false (member first-phys temp-live-slots))
;; and the emitted live mask contains that temporary's physical slot
(define temp-asm (compile-rt-program/asm temp-prog))
(define temp-rich (asm-program-rich-data temp-asm))
(define expected-mask
  (for/fold ([m 0]) ([s (in-list temp-live-slots)])
    (bitwise-ior m (arithmetic-shift 1 s))))
(check-not-false (member (list 'b64 expected-mask) temp-rich))

;; ---------------------------------------------------------------------------
;; slot reuse: non-overlapping temporaries share a physical slot

(define reuse-body
  (vector
   (mir-const 1 10)             ; const s1 = 10
   (mir-binop '+ 's64 2 0 1)         ; s2 = s0 + s1 (s1 dies)
   (mir-const 3 20)             ; s3 = 20
   (mir-binop '* 's64 4 2 3)         ; s4 = s2 * s3
   (mir-return 4)))
(define reuse-fn
  (mir-function 'reuse 1 's64 #(raw raw raw raw raw) reuse-body))
(define reuse-analysis (analyze-mir-function reuse-fn))
(define alloc (mir-analysis-allocation reuse-analysis))
;; s1 and s3 have disjoint live ranges and the same class -> same physical slot
(check-equal? (vector-ref alloc 1) (vector-ref alloc 3))
(check-true (< (mir-analysis-used-slots reuse-analysis) 5))
(check-equal? (mir-analysis-slot-classes reuse-analysis)
              #(raw raw raw raw))

;; ---------------------------------------------------------------------------
;; slot classes: same-class reuse only, and frame-desc mirrors MIR classes

(define class-body
  (vector
   (mir-const 1 1)              ; s1 (value) = 1
   (mir-binop '+ 's64 2 0 1)         ; s2 (raw)   = s0 + s1, s1 dies
   (mir-binop '+ 's64 3 2 0)         ; s3 (ptr)   = s2 + s0
   (mir-return 3)))
(define class-fn
  (mir-function 'classy 1 's64 #(raw value raw ptr) class-body))
(define class-analysis (analyze-mir-function class-fn))
(define class-alloc (mir-analysis-allocation class-analysis))
;; s1 (value) and s3 (ptr) do not overlap but differ in class: no reuse.
(check-not-equal? (vector-ref class-alloc 1) (vector-ref class-alloc 3))
(check-equal? (mir-analysis-slot-classes class-analysis)
              #(raw raw ptr value))
(define class-fd
  (frame-desc-from-slot-classes
   (mir-analysis-frame-size class-analysis)
   1
   (mir-analysis-slot-classes class-analysis)))
(check-equal? (frame-desc-used-slots class-fd) 4)
(check-equal? (frame-desc-capacity class-fd) 4)
(check-equal? (vector->list (frame-desc-slot-classes class-fd))
              '(raw raw ptr value))
(check-equal? (frame-desc-size class-fd)
              (frame-size-for-slots 4))

;; ---------------------------------------------------------------------------
;; liveness reaches a fixpoint across a backward CFG edge (loop)

(define loop-body
  (vector
   (mir-label 'loop)
   (mir-const 1 1)              ; s1 = 1
   (mir-binop '- 's64 2 0 1)         ; s2 = x - 1
   (mir-branch 'beq 2 'zero 'exit)
   (mir-copy 0 2)               ; x = x - 1
   (mir-jump 'loop)
   (mir-label 'exit)
   (mir-return 0)))             ; return x
(define loop-fn
  (mir-function 'loopfn 1 's64 #(raw raw raw) loop-body))
(define loop-analysis (analyze-mir-function loop-fn))
;; x (slot 0) must be live at the loop header through the backward edge
(check-not-false (member 0 (mir-analysis-live-before loop-analysis 0)))
;; s1 and s2 are redefined each iteration and are not live across the header
(check-false (member 1 (mir-analysis-live-before loop-analysis 0)))
(check-false (member 2 (mir-analysis-live-before loop-analysis 0)))
(check-equal? (mir-analysis-live-before loop-analysis 0) '(0))

;; ---------------------------------------------------------------------------
;; codegen frame size comes from the actual MIR slot count

(define simple-main
  (rt-function 'main #() 's64
               (vector
                (rt-return (rt-prim '+ 's64 (vector (rt-int 1 's64) (rt-int 2 's64)))))))
(define simple-prog (rt-program 'main (vector simple-main) #() #()))
(define simple-mir-prog (lower-rt-program simple-prog))
(define simple-mir-main (vector-ref (mir-program-functions simple-mir-prog) 0))
(define simple-analysis (analyze-mir-function simple-mir-main))
(define simple-used (mir-analysis-used-slots simple-analysis))
(check-equal? simple-used 3)
(define simple-asm (compile-rt-program/asm simple-prog))
(define simple-rich (asm-program-rich-data simple-asm))
(check-not-false (member (list 'b64 (frame-size-for-slots simple-used))
                         simple-rich))

(printf "tests/backend/liveness: ok\n")
