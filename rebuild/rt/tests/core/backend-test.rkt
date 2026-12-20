#lang racket/base

;; Backend vertical slice tests: bitset -> cfg -> liveness -> interference ->
;; allocation -> spill -> materialize.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt")

(define b32 '(bnum 32 #t))
(define bool 'bool)

(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (c l) (core-c l))
(define (g l) (core-g l))
(define (ins op src . args) (apply core-instr op src args))

(define (make-test-fun vreg-types blocks [entry 'entry] [slots '()] [params '()])
  (define vregs
    (for/list ([t (in-list vreg-types)] [i (in-naturals)])
      (make-core-vreg i t 'local (string->symbol (format "v~a" i)) #f)))
  (make-core-fun 'f 'f params (if (null? vreg-types) 'void (car vreg-types))
                 vregs slots entry blocks #f))

(define (blk label instrs term)
  (make-core-block label instrs term #f))

;; ---------------------------------------------------------------------------
;; bitset

(check-equal? (bits->ids (ids->bits 70 (list 0 3 31 32 69))) '(0 3 31 32 69))
(check-true (bits-member? (ids->bits 4 (list 2)) 2))
(check-false (bits-member? (ids->bits 4 (list 2)) 1))
(check-equal? (bits->ids (bits-diff (ids->bits 5 (list 0 1 2))
                                    (ids->bits 5 (list 1))))
              '(0 2))
(check-true (bits-empty? (bits-empty 17)))
(check-equal? (bits-count (bits-full 70)) 70)

;; ---------------------------------------------------------------------------
;; loop function: cfg / liveness / interference

(define loop-fun
  (make-test-fun
   (list b32 bool)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 0)))
         (ins 'jump #f 'head))
    (blk 'head
         (list (ins 'cmp #f 'lt (v 1) (v 0) (im 10)))
         (ins 'brz #f (v 1) 'body 'exit))
    (blk 'body
         (list (ins 'binop #f 'add (v 0) (v 0) (im 1)))
         (ins 'jump #f 'head))
    (blk 'exit
         '()
         (ins 'ret #f (v 0))))))

(check-equal? (verify-core (make-core-module 'm '() (list loop-fun))) '())

;; Unknown ops are diagnostics, not exceptions.
(define bad-fun
  (make-test-fun
   (list b32)
   (list (blk 'entry
              (list (ins 'bogus #f (v 0)))
              (ins 'ret #f (v 0))))))
(check-true (pair? (verify-core (make-core-module 'm '() (list bad-fun)))))

(define loop-cfg (build-cfg loop-fun))
(check-equal? (cfg-label->id loop-cfg 'entry) 0)
(check-equal? (cfg-label->id loop-cfg 'head) 1)
(check-equal? (cfg-block-depth loop-cfg 0) 0)
(check-equal? (cfg-block-depth loop-cfg 1) 1)
(check-equal? (cfg-block-depth loop-cfg 2) 1)
(check-equal? (cfg-block-depth loop-cfg 3) 0)
(check-equal? (cfg-block-first loop-cfg 0) 0)
(check-equal? (cfg-block-end loop-cfg 0) 2)
(check-equal? (cfg-block-first loop-cfg 1) 2)
(check-equal? (cfg-block-end loop-cfg 1) 4)
(check-true (pair? (cfg-rpo loop-cfg)))

(define loop-live (liveness loop-fun loop-cfg))
(check-equal? (verify-live-info loop-fun loop-cfg loop-live) '())
(check-equal? (bits->ids (live-in-bits loop-live 0)) '())
(check-equal? (bits->ids (live-out-bits loop-live 0)) '(0))
(check-equal? (bits->ids (live-in-bits loop-live 1)) '(0))
(check-equal? (bits->ids (live-out-bits loop-live 1)) '(0))
(check-equal? (bits->ids (live-in-bits loop-live 2)) '(0))
(check-equal? (bits->ids (live-out-bits loop-live 2)) '(0))
(check-equal? (bits->ids (live-in-bits loop-live 3)) '(0))
(check-equal? (bits->ids (live-out-bits loop-live 3)) '())
(check-equal? (live-info-call-live loop-live) '())

;; At the compare, v1 is defined while v0 is live.
(define loop-problem (interference loop-fun loop-cfg loop-live (compute-weights loop-fun loop-cfg loop-live)))
(check-equal? (ra-problem-forced loop-problem) '())
(check-equal? (ra-problem-adj loop-problem)
              '((1) (0)))
(check-true (> (list-ref (ra-problem-cost loop-problem) 0) 0))

;; Multi-block materialization preserves block order and keeps terminators last.
(define-values (loop-alloc loop-diags) (allocate loop-problem))
(check-equal? loop-diags '())
(define loop-spill-map (spill-slots loop-fun loop-cfg loop-alloc loop-live '()))
(define loop-final (materialize-fallback-fun loop-fun loop-cfg loop-live loop-alloc loop-spill-map))
(check-true (final-fun-no-vregs? loop-final))
(check-equal? (verify-final loop-final) '())
(check-equal? (map core-block-label (core-fun-blocks loop-final))
              '(entry head body exit))

;; `mov` can share its source colour: const v0; mov v1,v0; ret v1.
(define mov-fun
  (make-test-fun
   (list b32 b32)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 1))
               (ins 'mov #f (v 1) (v 0)))
         (ins 'ret #f (v 1))))))
(check-equal? (verify-core (make-core-module 'm '() (list mov-fun))) '())
(define mov-live (liveness mov-fun (build-cfg mov-fun)))
(define mov-problem (interference mov-fun (build-cfg mov-fun) mov-live (compute-weights mov-fun (build-cfg mov-fun) mov-live)))
(check-equal? (ra-problem-adj mov-problem) '(() ()))
(check-equal? (ra-problem-moves mov-problem) '((0 1 2)))

;; ---------------------------------------------------------------------------
;; call-live -> forced spill

(define call-fun
  (make-test-fun
   (list b32 b32 b32)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 1))
               (ins 'const #f (v 1) (im 2))
               (ins 'call #f (v 2) (c 'callee) (v 0) 'ret0)
               (ins 'binop #f 'add (v 1) (v 1) (v 2)))
         (ins 'ret #f (v 1))))))
(check-equal? (verify-core (make-core-module 'm '() (list call-fun))) '())

(define call-live (liveness call-fun (build-cfg call-fun)))
(check-equal? (live-info-call-live call-live) '(1))

(define call-problem (interference call-fun (build-cfg call-fun) call-live (compute-weights call-fun (build-cfg call-fun) call-live)))
(check-equal? (ra-problem-forced call-problem) '(1))
(check-equal? (list-ref (ra-problem-adj call-problem) 1) '())
(check-equal? (ra-problem-spillable call-problem) '(0 2))

(define-values (call-alloc call-diags) (allocate call-problem))
(check-equal? call-diags '())
(check-equal? (allocation-spilled call-alloc) '(1))
(check-equal? (map car (allocation-colors call-alloc)) '(0 2))

;; ---------------------------------------------------------------------------
;; allocation: triangle with k=2 spills exactly one node

(define triangle
  (make-ra-problem 3 2 '(x8 x9)
                   '((1 2) (0 2) (0 1))
                   '() '() '() '(0 1 2) '() '(0 0 0) '()))
(define-values (triangle-alloc triangle-diags) (allocate triangle))
(check-equal? triangle-diags '())
(check-equal? (allocation-spilled triangle-alloc) '(0))
(check-equal? (length (allocation-colors triangle-alloc)) 2)
(check-equal? (length (remove-duplicates
                       (map cadr (allocation-colors triangle-alloc))))
              2)

;; optimistic select colours an even cycle with k=2 instead of spilling during
;; simplify (all nodes start with degree 2 == k).
(define cycle-problem
  (make-ra-problem 4 2 '(x8 x9)
                   '((1 3) (0 2) (1 3) (0 2))
                   '() '() '() '(0 1 2 3) '() '(0 0 0 0) '()))
(define-values (cycle-alloc cycle-diags) (allocate cycle-problem))
(check-equal? cycle-diags '())
(check-equal? (allocation-spilled cycle-alloc) '())
(check-equal? (length (allocation-colors cycle-alloc)) 4)

;; forced nodes are already out of the graph.
(define forced-problem
  (make-ra-problem 2 2 '(x8 x9) '(() ()) '() '() '(0) '(1) '() '(0 0) '()))
(define-values (forced-alloc forced-diags) (allocate forced-problem))
(check-equal? forced-diags '())
(check-equal? (allocation-spilled forced-alloc) '(0))
(check-equal? (allocation-colors forced-alloc) '((1 x8)))

;; no spillable victim and no colour -> diagnostic, not an exception.
(define stuck-problem
  (make-ra-problem 2 1 '(x8) '((1) (0)) '() '() '() '() '(0 1) '(0 0) '()))
(define-values (_stuck-alloc stuck-diags) (allocate stuck-problem))
(check-true (pair? stuck-diags))

;; ---------------------------------------------------------------------------
;; spill map + materialize: const vregs rematerialize, v3 gets a slot

(define spill-fun
  (make-test-fun
   (list b32 b32 b32 b32)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 1))
               (ins 'const #f (v 1) (im 2))
               (ins 'const #f (v 2) (im 3))
               (ins 'binop #f 'add (v 3) (v 1) (v 2)))
         (ins 'ret #f (v 3))))))
(check-equal? (verify-core (make-core-module 'm '() (list spill-fun))) '())

(define spill-live (liveness spill-fun (build-cfg spill-fun)))
(define spill-alloc
  (make-allocation '((0 x8)) '(1 2 3) '()
                   '((k 16) (nodes 4) (colored 1) (spilled 3))))
(define spill-map (spill-slots spill-fun (build-cfg spill-fun) spill-alloc spill-live '()))
(check-equal? (map core-slot-id (spill-map-slots spill-map)) '(0))
(check-equal? (spill-map-homes spill-map) '((3 0)))
(check-equal? (spill-map-remat spill-map) '((1 (i 2)) (2 (i 3))))
(check-false (spill-map-slot-of spill-map 1))
(check-false (spill-map-slot-of spill-map 2))

(define spill-final (materialize-fallback-fun spill-fun (build-cfg spill-fun) spill-live spill-alloc spill-map))
(check-true (final-fun-no-vregs? spill-final))
(check-equal? (verify-final spill-final) '())
(check-equal? (core-fun-vregs spill-final) '())
(check-not-false (member (ins 'const #f (core-p 'x8) (im 1))
                    (core-fun-instrs spill-final)))
(check-false (member (ins 'const #f (s 0) (im 2))
               (core-fun-instrs spill-final)))
(check-not-false (member (ins 'const #f (core-p 'x6) (im 2))
                    (core-fun-instrs spill-final)))
(check-not-false (member (ins 'const #f (core-p 'x7) (im 3))
                    (core-fun-instrs spill-final)))
(check-not-false (member (ins 'binop #f 'add (core-p 'x5) (core-p 'x6) (core-p 'x7))
                    (core-fun-instrs spill-final)))
(check-not-false (member (ins 'store #f b32 (s 0) (im 0) (core-p 'x5))
                    (core-fun-instrs spill-final)))
(check-not-false (member (ins 'ret #f (s 0))
                    (core-fun-instrs spill-final)))

;; ---------------------------------------------------------------------------
;; spill-slot reuse: non-interfering same-type spilled vregs share a slot

(define reuse-fun
  (make-test-fun
   (list b32 b32)
   (list
    (blk 'entry
         (list (ins 'load #f b32 (v 0) (s 0) (im 0))
               (ins 'binop #f 'add (v 1) (v 0) (v 0)))
         (ins 'ret #f (v 1))))
   'entry
   (list (make-core-slot 0 b32 'local "x"))))
(check-equal? (verify-core (make-core-module 'm '() (list reuse-fun))) '())
(define reuse-live (liveness reuse-fun (build-cfg reuse-fun)))
(define reuse-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define reuse-map (spill-slots reuse-fun (build-cfg reuse-fun) reuse-alloc reuse-live '()))
(check-equal? (map core-slot-id (spill-map-slots reuse-map)) '(1))
(check-equal? (spill-map-homes reuse-map) '((0 1) (1 1)))
(check-equal? (map core-slot-id (spill-map-new-slots reuse-map)) '(1))
(check-equal? (spill-map-remat reuse-map) '())
(define reuse-final (materialize-fallback-fun reuse-fun (build-cfg reuse-fun) reuse-live reuse-alloc reuse-map))
(check-equal? (verify-final reuse-final) '())
(check-equal? (map core-slot-id (core-fun-slots reuse-final)) '(0 1))

;; different types never share a spill slot even if the lifetimes are disjoint
(define typed-spill-fun
  (make-test-fun
   (list b32 '(ptr b32))
   (list
    (blk 'entry
         (list (ins 'load #f b32 (v 0) (s 0) (im 0))
               (ins 'lea #f (v 1) (s 0) (im 0)))
         (ins 'ret #f (v 1))))
   'entry
   (list (make-core-slot 0 b32 'local "x"))))
(define typed-spill-live (liveness typed-spill-fun (build-cfg typed-spill-fun)))
(define typed-spill-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define typed-spill-map
  (spill-slots typed-spill-fun (build-cfg typed-spill-fun) typed-spill-alloc typed-spill-live '()))
(check-equal? (map core-slot-id (spill-map-slots typed-spill-map))
              '(1 2))
(check-equal? (spill-map-homes typed-spill-map) '((0 1) (1 2)))

;; ---------------------------------------------------------------------------
;; move hints: prefer the source's colour when it is legal

(define hint-problem
  (make-ra-problem 3 2 '(x8 x9)
                   '(() (2) (1))
                   '() '() '() '(0 1 2) '() '(0 0 0)
                   '((0 1 1))))
(define-values (hint-alloc hint-diags) (allocate hint-problem))
(check-equal? hint-diags '())
(check-equal? (allocation-colors hint-alloc)
              '((0 x9) (1 x9) (2 x8)))
(define no-hint-problem
  (make-ra-problem 3 2 '(x8 x9)
                   '(() (2) (1))
                   '() '() '() '(0 1 2) '() '(0 0 0) '()))
(define-values (no-hint-alloc no-hint-diags) (allocate no-hint-problem))
(check-equal? no-hint-diags '())
(check-equal? (allocation-colors no-hint-alloc)
              '((0 x8) (1 x9) (2 x8)))

;; call operands use direct slots, not scratch.
(define call-spill-alloc
  (make-allocation '() '(0 1 2) '()
                   '((k 16) (nodes 3) (colored 0) (spilled 3))))
(define call-map (spill-slots call-fun (build-cfg call-fun) call-spill-alloc (liveness call-fun (build-cfg call-fun)) '()))
(define call-live-info (liveness call-fun (build-cfg call-fun)))
(define call-final (materialize-fallback-fun call-fun (build-cfg call-fun) call-live-info call-spill-alloc call-map))
(check-true (final-fun-no-vregs? call-final))
(check-equal? (verify-final call-final) '())
(check-equal? (spill-map-remat call-map) '((0 (i 1))))
(check-not-false (member (ins 'call #f (s 1) (c 'callee) (im 1) 'ret0)
                    (core-fun-instrs call-final)))

;; Full pure pipeline keeps every intermediate stage in one printable datum.
(define backend (run-backend loop-fun))
(define backend-final (cadr (assq 'final (cdr backend))))
(check-true (final-fun-no-vregs? backend-final))
(check-equal? (cadr (assq 'diagnostics (cdr backend))) '())

(define bad-backend (run-backend bad-fun))
(check-false (cadr (assq 'final (cdr bad-backend))))
(check-true (pair? (cadr (assq 'diagnostics (cdr bad-backend)))))

;; Multiple back edges to the same header count as one loop nesting level.
(define multi-back-fun
  (make-test-fun
   (list b32)
   (list
    (blk 'entry (list (ins 'const #f (v 0) (im 0)))
         (ins 'jump #f 'head))
    (blk 'head '() (ins 'brz #f (v 0) 'b1 'b2))
    (blk 'b1 '() (ins 'jump #f 'head))
    (blk 'b2 '() (ins 'brz #f (v 0) 'head 'exit))
    (blk 'exit '() (ins 'ret #f (v 0))))))
(check-equal? (verify-core (make-core-module 'm '() (list multi-back-fun))) '())
(define multi-back-cfg (build-cfg multi-back-fun))
(check-equal? (map (lambda (i) (cfg-block-depth multi-back-cfg i))
                   (list (cfg-label->id multi-back-cfg 'entry)
                         (cfg-label->id multi-back-cfg 'head)
                         (cfg-label->id multi-back-cfg 'b1)
                         (cfg-label->id multi-back-cfg 'b2)
                         (cfg-label->id multi-back-cfg 'exit)))
              '(0 1 1 1 0))

(printf "tests/core/backend: ok\n")
