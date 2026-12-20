#lang racket/base

;; Barrier liveness + spill-plan tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt")

(define b32 '(bnum 32 #t))
(define s32 '(bnum 32 #f))
(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))

(define (make-fun types blocks slots)
  (make-core-fun 'f 'f '() b32
                 (for/list ([t (in-list types)] [i (in-naturals)])
                   (make-core-vreg i t 'local (string->symbol (format "v~a" i)) #f))
                 slots 'entry blocks #f))

(define (find-insns fun op)
  (filter (lambda (i) (eq? (core-instr-op i) op))
          (core-fun-instrs fun)))

;; ---------------------------------------------------------------------------
;; barrier sites record per-call live sets

(define call-fun
  (make-fun
   (list b32 b32 b32)
   (list
    (blk 'entry
         (list (ins 'load #f b32 (v 0) (s 0) (im 0))
               (ins 'call #f (v 1) (core-c 'callee) 'ret0)
               (ins 'binop #f 'add (v 2) (v 0) (v 0))
               (ins 'binop #f 'add (v 2) (v 2) (v 0)))
         (ins 'ret #f (v 2))))
   (list (make-core-slot 0 b32 'param "x"))))
(define call-cfg (build-cfg call-fun))
(define call-live (liveness call-fun call-cfg))
(check-equal? (verify-live-info call-fun call-cfg call-live) '())
(define call-weights (compute-weights call-fun call-cfg call-live))
(check-equal? (weights-ref-of call-weights 0) 3)
(check-equal? (weights-save-of call-weights 0) 2)
(check-equal? (live-info-call-live call-live) '(0))
(check-equal? (live-info-barrier-sites call-live) '((1 call (0))))
(define call-problem (interference call-fun call-cfg call-live call-weights))
(check-equal? (ra-problem-forced call-problem) '(0))
(define-values (call-alloc call-diags) (allocate call-problem))
(check-equal? call-diags '())
(define call-spill (spill-slots call-fun call-cfg call-alloc call-live (ra-problem-moves call-problem)))
(define call-plan (build-spill-plan call-fun call-cfg call-live call-alloc call-spill call-weights))
(check-equal? (verify-spill-plan call-fun call-cfg call-live call-alloc call-spill call-plan) '())
;; v0 is live across the call and used twice after it: one load, then cached.
(define v0-slot (spill-map-slot-id-of call-spill 0))
(define v0-segs (spill-plan-segment-of call-plan 0))
(check-equal? (length v0-segs) 1)
(define v0-preg (list-ref (car v0-segs) 2))
(check-true (candidate-registers? v0-preg))
(check-true (list-ref (car v0-segs) 3))   ; load?
(check-false (list-ref (car v0-segs) 4))  ; no def in this segment -> no store
(define call-final
  (materialize-fun call-fun call-cfg call-live call-alloc call-spill call-plan))
(check-equal? (verify-final call-final) '())
(define v0-loads
  (filter (lambda (i)
            (and (eq? (core-instr-op i) 'load)
                 (equal? (core-instr-args i)
                         (list b32 (core-p v0-preg) (s v0-slot) (im 0)))))
          (core-fun-instrs call-final)))
(check-equal? (length v0-loads) 1)

;; ---------------------------------------------------------------------------
;; a def+use segment neither loads nor stores when the value dies in-block

(define local-fun
  (make-fun
   (list b32 b32)
   (list
    (blk 'entry
         (list (ins 'binop #f 'add (v 0) (im 1) (im 2))
               (ins 'binop #f 'add (v 1) (v 0) (v 0)))
         (ins 'ret #f (v 1))))
   '()))
(define local-live (liveness local-fun (build-cfg local-fun)))
(define local-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define local-spill (spill-slots local-fun (build-cfg local-fun) local-alloc local-live '()))
(define local-plan (build-spill-plan local-fun (build-cfg local-fun) local-live local-alloc local-spill (compute-weights local-fun (build-cfg local-fun) local-live)))
(check-equal? (verify-spill-plan local-fun (build-cfg local-fun) local-live local-alloc local-spill local-plan) '())
(define local-seg (car (spill-plan-segment-of local-plan 0)))
(check-equal? (list-ref local-seg 3) #f)
(check-equal? (list-ref local-seg 4) #f)
(define local-final
  (materialize-fun local-fun (build-cfg local-fun) local-live local-alloc local-spill local-plan))
(check-equal? (verify-final local-final) '())
(define local-v0-slot (spill-map-slot-id-of local-spill 0))
(check-false
 (ormap (lambda (i)
          (and (memq (core-instr-op i) '(load store))
               (ormap (lambda (a) (and (core-operand-slot? a)
                                       (= (core-operand-slot-id a) local-v0-slot)))
                      (core-instr-args i))))
        (core-fun-instrs local-final)))

;; ---------------------------------------------------------------------------
;; same size/align spill slots may be shared even when signedness differs

(define reuse-signed-fun
  (make-fun
   (list b32 s32)
   (list
    (blk 'entry
         (list (ins 'load #f b32 (v 0) (s 0) (im 0))
               (ins 'load #f s32 (v 1) (s 0) (im 0)))
         (ins 'ret #f (v 1))))
   (list (make-core-slot 0 b32 'local "x"))))
(define reuse-signed-live
  (liveness reuse-signed-fun (build-cfg reuse-signed-fun)))
(define reuse-signed-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define reuse-signed-map
  (spill-slots reuse-signed-fun (build-cfg reuse-signed-fun) reuse-signed-alloc reuse-signed-live '()))
(check-equal? (map core-slot-id (spill-map-slots reuse-signed-map)) '(1))
(check-equal? (spill-map-homes reuse-signed-map) '((0 1) (1 1)))

;; ---------------------------------------------------------------------------
;; pipeline carries the spill-plan field

(define backend (run-backend call-fun))
(check-equal? (cadr (assq 'diagnostics (cdr backend))) '())
(check-true (spill-plan? (cadr (assq 'spill-plan (cdr backend)))))
(check-true (weights? (cadr (assq 'weights (cdr backend)))))
(check-true
 (final-fun-no-vregs? (cadr (assq 'final (cdr backend)))))


;; ---------------------------------------------------------------------------
;; cross-block segment: unique jump edge with single predecessor

(define cross-fun
  (make-fun
   (list b32 b32)
   (list
    (blk 'entry
         (list (ins 'binop #f 'add (v 0) (im 1) (im 2)))
         (ins 'jump #f 'next))
    (blk 'next
         (list (ins 'binop #f 'add (v 1) (v 0) (v 0))
               (ins 'binop #f 'add (v 1) (v 1) (v 0)))
         (ins 'ret #f (v 1))))
   '()))
(define cross-live (liveness cross-fun (build-cfg cross-fun)))
(define cross-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define cross-spill (spill-slots cross-fun (build-cfg cross-fun) cross-alloc cross-live '()))
(define cross-plan (build-spill-plan cross-fun (build-cfg cross-fun) cross-live cross-alloc cross-spill (compute-weights cross-fun (build-cfg cross-fun) cross-live)))
(check-equal? (verify-spill-plan cross-fun (build-cfg cross-fun) cross-live cross-alloc cross-spill cross-plan) '())
(define cross-v0-seg (car (spill-plan-segment-of cross-plan 0)))
(check-true (< (list-ref cross-v0-seg 0) (list-ref cross-v0-seg 1)))
;; def in entry, uses in next block, dies there -> no slot traffic at all
(check-equal? (list-ref cross-v0-seg 3) #f)
(check-equal? (list-ref cross-v0-seg 4) #f)
(define cross-final
  (materialize-fun cross-fun (build-cfg cross-fun) cross-live cross-alloc cross-spill cross-plan))
(check-equal? (verify-final cross-final) '())

;; branch edges are not linear and must not be crossed
(define branch-fun
  (make-fun
   (list b32 b32)
   (list
    (blk 'entry
         (list (ins 'binop #f 'add (v 0) (im 1) (im 2)))
         (ins 'brz #f (v 0) 'left 'right))
    (blk 'left
         (list (ins 'binop #f 'add (v 1) (v 0) (v 0))
               (ins 'binop #f 'add (v 1) (v 1) (v 0)))
         (ins 'ret #f (v 1)))
    (blk 'right
         '()
         (ins 'ret #f (v 0))))
   '()))
(define branch-live (liveness branch-fun (build-cfg branch-fun)))
(define branch-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define branch-spill (spill-slots branch-fun (build-cfg branch-fun) branch-alloc branch-live '()))
(define branch-plan (build-spill-plan branch-fun (build-cfg branch-fun) branch-live branch-alloc branch-spill (compute-weights branch-fun (build-cfg branch-fun) branch-live)))
(check-equal? (verify-spill-plan branch-fun (build-cfg branch-fun) branch-live branch-alloc branch-spill branch-plan) '())
(for ([seg (in-list (spill-plan-segment-of branch-plan 0))])
  (check-true (not (and (< (car seg) 1) (>= (cadr seg) 2)))))

;; ---------------------------------------------------------------------------
;; scalar parameter slot reused as spill home

(define param-fun
  (make-core-fun 'f 'f
                 (list (make-core-param 0))
                 b32
                 (list (make-core-vreg 0 b32 'param "x" #f)
                       (make-core-vreg 1 b32 'temp "t" #f))
                 (list (make-core-slot 0 b32 'param "x"))
                 'entry
                 (list
                  (blk 'entry
                       (list (ins 'load #f b32 (v 0) (s 0) (im 0))
                             (ins 'binop #f 'add (v 1) (v 0) (v 0)))
                       (ins 'ret #f (v 1))))
                 #f))
(check-equal? (verify-core (make-core-module 'm '() (list param-fun))) '())
(define param-live (liveness param-fun (build-cfg param-fun)))
(define param-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define param-spill (spill-slots param-fun (build-cfg param-fun) param-alloc param-live '()))
(check-equal? (spill-map-slot-id-of param-spill 0) 0)
(check-equal? (spill-map-slot-id-of param-spill 1) 1)
(define param-final
  (materialize-fallback-fun param-fun (build-cfg param-fun) param-live param-alloc param-spill))
(check-equal? (verify-final param-final) '())
(check-equal? (length (core-fun-slots param-final)) 2)

;; ---------------------------------------------------------------------------
;; weighted move hint: highest-weight move wins

(define weighted-hint
  (make-ra-problem 3 2 '(x8 x9)
                   '(() (2) (1))
                   '() '() '() '(0 1 2) '() '(0 0 0)
                   '((0 1 1) (0 2 10))))
(define-values (weighted-alloc weighted-diags) (allocate weighted-hint))
(check-equal? weighted-diags '())
(check-equal? (allocation-colors weighted-alloc)
              '((0 x8) (1 x9) (2 x8)))

(printf "tests/core/spill-plan: ok\n")
