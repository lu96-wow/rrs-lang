#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         racket/vector
         "../../lang/rt/ast.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/analyzer.rkt"
         "../../backend/rt/lower.rkt"
         "../../backend/rt/optimize.rkt"
         "../../backend/rt/liveness.rkt"
         "../../backend/rt/regalloc.rkt"
         "../../backend/rt/assign.rkt"
         "../../backend/rt/emit.rkt"
         "../../backend/rt/compile.rkt"
         "../../backend/rv64/metadata.rkt"
         "../../backend/rv64/asm.rkt"
         "../../backend/rv64/layout.rkt")

(define (find-instr-index block pred)
  (for/first ([inst (in-vector (lir-block-instrs block))]
              [i (in-naturals)] #:when (pred inst))
    i))

(define (find-block-index fn label)
  (for/first ([b (in-vector (lir-function-blocks fn))]
              [i (in-naturals)] #:when (eq? (lir-block-label b) label))
    i))

;; ---------------------------------------------------------------------------
;; analyzer: the single use/def/effect source

(define param-info (analyze-instr (lir-param (vreg 0) 0)))
(check-equal? (inst-info-uses param-info) '())
(check-equal? (inst-info-defs param-info) '(0))
(define add-info (analyze-instr (lir-binop '+ 's64 (vreg 1) (vreg 0) (vreg 2))))
(check-equal? (inst-info-uses add-info) '(0 2))
(check-equal? (inst-info-defs add-info) '(1))
(define branch-info (analyze-term (lir-branch 'bne (vreg 0) (vreg 1) 't 'f)))
(check-equal? (inst-info-uses branch-info) '(0 1))
(check-equal? (inst-info-defs branch-info) '())
(check-true (info-pure? add-info))
(define call-info (analyze-instr (lir-call (vreg 3) 'callee (vector (vreg 0) (vreg 2)))))
(check-equal? (inst-info-uses call-info) '(0 2))
(check-equal? (inst-info-defs call-info) '(3))
(check-true (info-clobbers-all? call-info))
(check-true (info-call? call-info))
(check-false (info-pure? call-info))
(define addr-of-info
  (analyze-instr (lir-addr-of (vreg 1) (vreg 0))))
(check-equal? (inst-info-uses addr-of-info) '(0))
(check-equal? (inst-info-defs addr-of-info) '(1))

;; ---------------------------------------------------------------------------
;; lowering emits explicit params and entry live-in is empty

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
               (vector (rt-return (rt-int 0 's64)))))
(define prog
  (rt-program 'main (vector main-fn worker-fn helper-fn) #() #()))
(define lir-prog (lower-rt-program prog))
(define worker
  (for/first ([f (in-vector (lir-program-functions lir-prog))]
              #:when (eq? (lir-function-name f) 'worker))
    f))
(define first-block (vector-ref (lir-function-blocks worker) 0))
(check-true (lir-param? (vector-ref (lir-block-instrs first-block) 0)))
(check-true (lir-param? (vector-ref (lir-block-instrs first-block) 1)))
(define worker-liveness (analyze-liveness worker))
(check-true (bitset-empty? (liveness-entry-live-in worker-liveness)))

;; call-live = live-out - defs identifies x (param) and let-bound z across the
;; call; they stay register-resident and are saved around the call in assign.
(define call-idx
  (find-instr-index first-block
                    (lambda (inst)
                      (and (lir-call? inst)
                           (eq? (lir-call-callee inst) 'helper)))))
(check-not-false call-idx)
(define call-live (liveness-call-live-bitset worker-liveness 0 call-idx))
(define call-live-ids (bitset-members call-live))
(check-true (bitset-member? call-live 0))
(check-equal? (length call-live-ids) 2)
(define z-id (if (= (car call-live-ids) 0) (cadr call-live-ids) (car call-live-ids)))
(define call-dst
  (lir-call-dst (vector-ref (lir-block-instrs first-block) call-idx)))
(check-false (bitset-member? call-live (vreg-id call-dst)))

(define worker-alloc (allocate-registers worker worker-liveness))
(check-false (allocation-spilled? worker-alloc 0))
(check-false (allocation-spilled? worker-alloc z-id))
(check-not-false (allocation-color worker-alloc 0))
(check-not-false (allocation-color worker-alloc z-id))
(check-not-equal? (allocation-color worker-alloc 0)
                  (allocation-color worker-alloc z-id))

;; assigned located function has no vreg operands, reserves param slots, and
;; allocates caller-save slots for register-resident call-live values.
(define worker-located (assign-function worker worker-liveness worker-alloc))
(check-equal? (located-function-nparams worker-located) 2)
(check-true (>= (located-function-slot-count worker-located) 2))
(define worker-call-save
  (hash-ref (located-function-call-save-map worker-located) (cons 0 call-idx)))
(check-equal? (length worker-call-save) 2)
(define worker-call-live
  (hash-ref (located-function-call-live-map worker-located) (cons 0 call-idx)))
(check-equal? (length worker-call-live) 2)
(check-true (andmap (lambda (c) (eq? c 'raw))
                    (vector->list (located-function-slot-classes worker-located))))
(check-equal? (located-function-frame-size worker-located)
              (frame-size-for-slots (located-function-slot-count worker-located)))

(define (operand-has-vreg? o) (vreg? o))
(define (args-have-vreg? args)
  (for/or ([a (in-vector args)]) (operand-has-vreg? a)))
(define (instr-has-vreg? inst)
  (cond
    [(lir-param? inst) (operand-has-vreg? (lir-param-dst inst))]
    [(lir-const? inst) (operand-has-vreg? (lir-const-dst inst))]
    [(lir-mov? inst)
     (or (operand-has-vreg? (lir-mov-dst inst))
         (operand-has-vreg? (lir-mov-src inst)))]
    [(lir-unop? inst)
     (or (operand-has-vreg? (lir-unop-dst inst))
         (operand-has-vreg? (lir-unop-src inst)))]
    [(lir-binop? inst)
     (or (operand-has-vreg? (lir-binop-dst inst))
         (operand-has-vreg? (lir-binop-a inst))
         (operand-has-vreg? (lir-binop-b inst)))]
    [(lir-load? inst)
     (or (operand-has-vreg? (lir-load-dst inst))
         (operand-has-vreg? (lir-load-addr inst)))]
    [(lir-store? inst)
     (or (operand-has-vreg? (lir-store-value inst))
         (operand-has-vreg? (lir-store-addr inst)))]
    [(lir-addr-of? inst)
     (or (operand-has-vreg? (lir-addr-of-dst inst))
         (and (operand? (lir-addr-of-target inst))
              (operand-has-vreg? (lir-addr-of-target inst))))]
    [(lir-global-load? inst) (operand-has-vreg? (lir-global-load-dst inst))]
    [(lir-global-store? inst) (operand-has-vreg? (lir-global-store-src inst))]
    [(lir-call? inst)
     (or (and (lir-call-dst inst) (operand-has-vreg? (lir-call-dst inst)))
         (args-have-vreg? (lir-call-args inst)))]
    [(lir-asm? inst) #f]
    [else #f]))
(define (term-has-vreg? term)
  (cond
    [(lir-jump? term) #f]
    [(lir-branch? term)
     (or (operand-has-vreg? (lir-branch-a term))
         (operand-has-vreg? (lir-branch-b term)))]
    [(lir-ret? term)
     (and (lir-ret-value term) (operand-has-vreg? (lir-ret-value term)))]
    [(lir-tailcall? term) (args-have-vreg? (lir-tailcall-args term))]
    [else #f]))
(for ([b (in-vector (lir-function-blocks (located-function-function worker-located)))])
  (check-false (ormap instr-has-vreg? (vector->list (lir-block-instrs b))))
  (check-false (term-has-vreg? (lir-block-term b))))

;; code-map records the physical slots holding call-live values at the call.
(define all-liveness
  (for/hash ([f (in-vector (lir-program-functions lir-prog))])
    (values (lir-function-name f) (analyze-liveness f))))
(define all-allocations
  (for/hash ([f (in-vector (lir-program-functions lir-prog))])
    (define n (lir-function-name f))
    (values n (allocate-registers f (hash-ref all-liveness n)))))
(define located-prog (assign-program lir-prog all-liveness all-allocations))
(define located-worker
  (for/first ([lf (in-vector (located-program-functions located-prog))]
              #:when (eq? (lir-function-name (located-function-function lf)) 'worker))
    lf))
(define located-call-live
  (hash-ref (located-function-call-live-map located-worker) (cons 0 call-idx)))
(define worker-asm (emit-located-program located-prog))
(define rich (asm-program-rich-data worker-asm))
(define expected-mask
  (for/fold ([m 0]) ([s (in-list located-call-live)])
    (bitwise-ior m (arithmetic-shift 1 s))))
(check-not-false (member (list 'b64 expected-mask) rich))

;; ---------------------------------------------------------------------------
;; compiler temporaries live across calls stay in registers and are saved in
;; reusable call-save slots which appear in the call-live code-map mask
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
(define temp-lir (lower-rt-program temp-prog))
(define temp-main-fn
  (for/first ([f (in-vector (lir-program-functions temp-lir))]
              #:when (eq? (lir-function-name f) 'main))
    f))
(define temp-main-block (vector-ref (lir-function-blocks temp-main-fn) 0))
(define call-indexes
  (for/list ([inst (in-vector (lir-block-instrs temp-main-block))]
             [i (in-naturals)]
             #:when (lir-call? inst))
    i))
(check-equal? (length call-indexes) 2)
(define first-dst (lir-call-dst
                   (vector-ref (lir-block-instrs temp-main-block)
                               (car call-indexes))))
(define temp-liveness (analyze-liveness temp-main-fn))
(define second-call-live
  (liveness-call-live-bitset temp-liveness 0 (cadr call-indexes)))
(check-true (bitset-member? second-call-live (vreg-id first-dst)))
(define temp-alloc (allocate-registers temp-main-fn temp-liveness))
(check-false (allocation-spilled? temp-alloc (vreg-id first-dst)))
(check-not-false (allocation-color temp-alloc (vreg-id first-dst)))
(define temp-located (assign-function temp-main-fn temp-liveness temp-alloc))
(define first-home (vector-ref (located-function-home temp-located) (vreg-id first-dst)))
(check-true (preg? first-home))
(define second-call-key (cons 0 (cadr call-indexes)))
(define temp-call-save
  (hash-ref (located-function-call-save-map temp-located) second-call-key))
(define saved-pair
  (for/first ([p (in-list temp-call-save)]
              #:when (eq? (preg-name (car p)) (preg-name first-home)))
    p))
(check-not-false saved-pair)
(define temp-call-live
  (hash-ref (located-function-call-live-map temp-located) second-call-key))
(check-not-false (member (cdr saved-pair) temp-call-live))

;; ---------------------------------------------------------------------------
;; interference: defs x (live-out U defs), not use-use
(define ifn
  (lir-function
   'interf 1 's64 4
   (vector
    (lir-block
     'entry
     (vector
      (lir-param (vreg 0) 0)
      (lir-binop '+ 's64 (vreg 1) (vreg 0) (imm 1))
      (lir-binop '+ 's64 (vreg 2) (vreg 1) (imm 2))
      (lir-binop '+ 's64 (vreg 3) (vreg 1) (vreg 2)))
     (lir-ret (vreg 3))))))
(define ilv (analyze-liveness ifn))
(define ial (allocate-registers ifn ilv))
(define igraph (allocation-interference ial))
(check-true (bitset-member? (vector-ref igraph 2) 1))
(check-true (bitset-member? (vector-ref igraph 1) 2))
;; vreg 0 dies at the first binop, so its def's result vreg can reuse it.
(check-false (bitset-member? (vector-ref igraph 1) 0))

;; ---------------------------------------------------------------------------
;; loop fixpoint: x is live through the back edge, temporaries are not
(define loop-fn
  (lir-function
   'loopfn 1 's64 2
   (vector
    (lir-block 'entry
               (vector (lir-param (vreg 0) 0))
               (lir-jump 'head))
    (lir-block 'head
               (vector (lir-binop '- 's64 (vreg 1) (vreg 0) (imm 1)))
               (lir-branch 'beq (vreg 1) (imm 0) 'exit 'body))
    (lir-block 'body
               (vector (lir-mov (vreg 0) (vreg 1)))
               (lir-jump 'head))
    (lir-block 'exit
               (vector)
               (lir-ret (vreg 0))))))
(define llv (analyze-liveness loop-fn))
(define head-idx (find-block-index loop-fn 'head))
(define body-idx (find-block-index loop-fn 'body))
(check-equal? (bitset-members (liveness-block-live-in llv head-idx)) '(0))
(check-equal? (bitset-members (liveness-block-live-in llv body-idx)) '(1))
(check-equal? (bitset-members (liveness-item-live-out llv head-idx 0)) '(0 1))
(check-equal? (bitset-members (liveness-entry-live-in llv)) '())
(check-equal? (vector-ref (liveness-rpo llv) 0) 0)

;; ---------------------------------------------------------------------------
;; spill slot reuse: two blocks with disjoint high-pressure live sets should
;; share physical spill slots instead of allocating one slot per spilled vreg
(define pressure-count 24)
(define pressure-block-vregs (+ pressure-count (sub1 pressure-count)))

(define (make-pressure-block label base term)
  (define consts
    (for/vector ([i (in-range pressure-count)])
      (lir-const (vreg (+ base i)) (+ 1 i))))
  (define sums
    (for/vector ([i (in-range 1 pressure-count)])
      (define dst (+ base pressure-count (sub1 i)))
      (define a (if (= i 1) (+ base 0) (+ base pressure-count (- i 2))))
      (define b (+ base i))
      (lir-binop '+ 's64 (vreg dst) (vreg a) (vreg b))))
  (lir-block label (vector-append consts sums) term))

(define slot-probe-nvregs (* 2 pressure-block-vregs))
(define slot-probe-fn
  (lir-function
   'slot-probe 0 's64 slot-probe-nvregs
   (vector
    (make-pressure-block 'a 0 (lir-jump 'b))
    (make-pressure-block
     'b pressure-block-vregs
     (lir-ret (vreg (+ pressure-block-vregs pressure-block-vregs -1)))))))
(define slot-probe-lv (analyze-liveness slot-probe-fn))
(define slot-probe-alloc (allocate-registers slot-probe-fn slot-probe-lv))
(define slot-probe-located
  (assign-function slot-probe-fn slot-probe-lv slot-probe-alloc))
(define slot-probe-spilled-count
  (bitset-count (allocation-spilled slot-probe-alloc)))
(check-true (> slot-probe-spilled-count 0))
(define spilled-home-slots
  (for/set ([v (in-range (lir-function-nvregs slot-probe-fn))]
            #:when (bitset-member? (allocation-spilled slot-probe-alloc) v))
    (define h (vector-ref (located-function-home slot-probe-located) v))
    (unless (slot? h)
      (error 'test "spilled vreg ~a has non-slot home ~s" v h))
    (slot-index h)))
(check-true (< (set-count spilled-home-slots) slot-probe-spilled-count))
(check-true (< (located-function-slot-count slot-probe-located)
               (+ 0 slot-probe-spilled-count)))

;; ---------------------------------------------------------------------------
;; narrow type wrapping and frame size sanity via compile facade
(define simple-main
  (rt-function 'main #() 's64
               (vector
                (rt-return (rt-prim '+ 's64 (vector (rt-int 1 's64)
                                                     (rt-int 2 's64)))))))
(define simple-asm
  (compile-rt-program/asm
   (rt-program 'main (vector simple-main) #() #())))
(define simple-located
  (compile-rt-program/located
   (rt-program 'main (vector simple-main) #() #())))
(define simple-main-located
  (for/first ([lf (in-vector (located-program-functions simple-located))]
              #:when (eq? (lir-function-name (located-function-function lf)) 'main))
    lf))
(define simple-frame-size (located-function-frame-size simple-main-located))
(define simple-rich (asm-program-rich-data simple-asm))
(check-not-false (member (list 'b64 simple-frame-size) simple-rich))

(printf "tests/backend/liveness: ok\n")
