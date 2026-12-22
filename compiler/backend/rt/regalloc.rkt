#lang racket/base

;; Register allocation for rt LIR.
;;
;; Vregs are colored by deterministic Chaitin simplify/select over the exact
;; liveness interference graph.  Values that actually run out of registers are
;; spilled to frame slots (slot reuse is done in assign.rkt).  Values live
;; across calls are not forced to permanent slot homes: assign.rkt splits them
;; with caller-save save/reload slots around each call.  Fixed asm vregs are
;; precolored and unspillable.

(provide (struct-out allocation)
         allocate-registers
         allocation-color
         allocation-spilled?
         allocation-slot-home?
         allocation-slot-vregs
         allocation-register-home?
         allocation-call-live
         liveness-call-live-bitset)

(require racket/list
         racket/set
         racket/vector
         "../../abi/api.rkt"
         "ir.rkt"
         "analyzer.rkt"
         "liveness.rkt"
         "../rv64/target.rkt")

(struct allocation
  (function
   liveness
   nvregs
   available-registers
   spilled             ; bitset (vregs with slot homes)
   colors              ; vector vreg -> preg name symbol or #f (slot home)
   fixed-map           ; hash vreg -> preg
   precolored          ; list of fixed preg names
   interference        ; vector vreg -> neighbor bitset
   )
  #:transparent)

(define (sorted-unique xs) (sort (remove-duplicates xs) <))

(define (add-edge! graph a b)
  (unless (= a b)
    (vector-set! graph a
                 (bitwise-ior (vector-ref graph a)
                              (arithmetic-shift 1 b)))
    (vector-set! graph b
                 (bitwise-ior (vector-ref graph b)
                              (arithmetic-shift 1 a)))))

(define (available-registers)
  (for/list ([r (in-list riscv64-scratch-registers)]
             #:unless (memq r rv64-emitter-scratch-registers))
    r))

;; Compute call-live bitset at an instruction/terminator item.
(define (liveness-call-live-bitset liveness block-idx item-idx)
  (define info (liveness-item-info liveness block-idx item-idx))
  (define live-out (liveness-item-live-out liveness block-idx item-idx))
  (define defs (bitset-from-ids (inst-info-defs info)))
  (bitset-diff live-out defs))

(define (collect-fixed-map fn)
  (define blocks (lir-function-blocks fn))
  (define fixed (make-hasheq))
  (define precolored '())
  (for ([b (in-vector blocks)])
    (for ([inst (in-vector (lir-block-instrs b))])
      (when (lir-asm? inst)
        (define info (analyze-instr inst))
        (for ([(v p) (in-hash (inst-info-fixed-map info))])
          (define old (hash-ref fixed v #f))
          (when (and old (not (eq? old p)))
            (error 'regalloc
                   "vreg ~a is fixed to conflicting registers ~a and ~a"
                   v old p))
          (hash-set! fixed v p))
        (for ([p (in-list (inst-info-precolored info))])
          (unless (member p precolored)
            (set! precolored (cons p precolored)))))))
  (values fixed (sorted-unique precolored)))

(define (build-interference fn liveness nvregs)
  (define graph (make-vector nvregs 0))
  (define blocks (lir-function-blocks fn))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (lir-block-instrs b))
    (define m (vector-length instrs))
    (for ([_item (in-range (add1 m))] [ii (in-naturals)])
      (define info (liveness-item-info liveness bi ii))
      (define live-out (liveness-item-live-out liveness bi ii))
      (define defs-bits (bitset-from-ids (inst-info-defs info)))
      ;; 1. ordinary def rule: defs x (live-out U defs)
      (for ([d (in-list (inst-info-defs info))])
        (define neighbors
          (bitset-diff (bitwise-ior live-out defs-bits)
                       (arithmetic-shift 1 d)))
        (for ([n (in-list (bitset-members neighbors))])
          (add-edge! graph d n)))
      ;; 2. asm clique: all explicitly involved vregs interfere pairwise
      (when (inst-info-clique? info)
        (define all (inst-info-all-vregs info))
        (for* ([i (in-list all)]
               [j (in-list all)]
               #:unless (= i j))
          (add-edge! graph i j)))
      ;; 3. fixed vregs interfere with same-instruction all-vregs and live-out
      (for ([f (in-hash-keys (inst-info-fixed-map info))])
        (define all-bits (bitset-from-ids (inst-info-all-vregs info)))
        (define neighbors
          (bitset-diff (bitwise-ior all-bits live-out)
                       (arithmetic-shift 1 f)))
        (for ([n (in-list (bitset-members neighbors))])
          (add-edge! graph f n)))))
  graph)

(define (compute-spill-costs liveness nvregs)
  (define costs (make-vector nvregs 0))
  (define nblocks (vector-length (liveness-result-block-live-in liveness)))
  (for ([bi (in-range nblocks)])
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (for ([v (in-list (inst-info-uses info))])
        (vector-set! costs v (+ (vector-ref costs v) 2)))
      (for ([v (in-list (inst-info-defs info))])
        (vector-set! costs v (+ (vector-ref costs v) 1)))))
  costs)

(define (collect-move-hints fn nvregs)
  (define hints (make-vector nvregs '()))
  (for ([b (in-vector (lir-function-blocks fn))])
    (for ([inst (in-vector (lir-block-instrs b))])
      (when (lir-mov? inst)
        (define d (lir-mov-dst inst))
        (define s (lir-mov-src inst))
        (when (and (vreg? d) (vreg? s) (not (= (vreg-id d) (vreg-id s))))
          (define di (vreg-id d))
          (define si (vreg-id s))
          (vector-set! hints di (cons si (vector-ref hints di)))
          (vector-set! hints si (cons di (vector-ref hints si)))))))
  hints)

(define (allocate-registers fn liveness)
  (unless (and (lir-function? fn) (liveness-result? liveness))
    (error 'regalloc "expected lir-function and liveness-result"))
  (define nvregs (lir-function-nvregs fn))
  (define avail (available-registers))
  (define k (length avail))
  (define-values (fixed-map precolored) (collect-fixed-map fn))
  (define graph (build-interference fn liveness nvregs))
  (define spill-costs (compute-spill-costs liveness nvregs))
  (define move-hints (collect-move-hints fn nvregs))

  (for ([v (in-hash-keys fixed-map)])
    (unless (and (exact-nonnegative-integer? v) (< v nvregs))
      (error 'regalloc "fixed vreg ~a out of range" v)))

  ;; Fixed precolors must not conflict on an interference edge.
  (define fixed-ids (sorted-unique (hash-keys fixed-map)))
  (for* ([a (in-list fixed-ids)]
         [b (in-list fixed-ids)]
         #:unless (>= a b))
    (define ca (hash-ref fixed-map a))
    (define cb (hash-ref fixed-map b))
    (when (and (eq? ca cb)
               (bitset-member? (vector-ref graph a) b))
      (error 'regalloc
             "interfering fixed vregs ~a and ~a both pin register ~a"
             a b ca)))

  (define fixed-mask (bitset-from-ids fixed-ids))
  (define all-mask (bitset-from-range nvregs))
  (define non-fixed-mask (bitset-diff all-mask fixed-mask))
  (define candidate-mask non-fixed-mask)

  (define (candidate-degree v remaining)
    ;; Fixed/precolored neighbours stay live in the graph and consume colors,
    ;; so they count towards simplify degree.
    (bitset-count
     (bitset-intersect (vector-ref graph v)
                       (bitwise-ior remaining fixed-mask))))

  ;; Deterministic simplify: repeatedly remove a low-degree node; if none,
  ;; pick the lowest spill-cost/degree candidate (tie: lowest vreg id).
  (define remaining candidate-mask)
  (define stack '())
  (let loop ()
    (unless (zero? remaining)
      (define rem-ids (bitset-members remaining))
      (define low
        (for/first ([v (in-list rem-ids)]
                    #:when (< (candidate-degree v remaining) k))
          v))
      (define chosen
        (or low
            (let ([first (car rem-ids)])
              (define first-deg (max 1 (candidate-degree first remaining)))
              (define first-ratio
                (/ (vector-ref spill-costs first) first-deg))
              (car
               (for/fold ([best (cons first first-ratio)])
                         ([v (in-list (cdr rem-ids))])
                 (define d (max 1 (candidate-degree v remaining)))
                 (define ratio (/ (vector-ref spill-costs v) d))
                 (define best-id (car best))
                 (define best-ratio (cdr best))
                 (if (or (< ratio best-ratio)
                         (and (= ratio best-ratio) (< v best-id)))
                     (cons v ratio)
                     best))))))
      (set! stack (cons chosen stack))
      (set! remaining
            (bitset-diff remaining (arithmetic-shift 1 chosen)))
      (loop)))

  ;; Select colors in reverse removal order (stack head is last removed).
  (define colors (make-vector nvregs #f))
  (for ([(v p) (in-hash fixed-map)])
    (vector-set! colors v p))
  (define spilled 0)
  (for ([v (in-list stack)])
    (define neighbors (bitset-members (vector-ref graph v)))
    (define occupied
      (for/set ([n (in-list neighbors)]
                #:when (vector-ref colors n))
        (vector-ref colors n)))
    (define hinted
      (for/first ([h (in-list (vector-ref move-hints v))]
                  #:when (let ([c (vector-ref colors h)])
                           (and c (memq c avail)
                                (not (set-member? occupied c)))))
        (vector-ref colors h)))
    (define chosen
      (or hinted
          (for/first ([r (in-list avail)]
                      #:unless (set-member? occupied r))
            r)))
    (if chosen
        (vector-set! colors v chosen)
        (set! spilled (bitwise-ior spilled (arithmetic-shift 1 v)))))

  ;; Spilled vregs have slot homes (colors[v] = #f).
  (for ([v (in-list (bitset-members spilled))])
    (vector-set! colors v #f))

  (allocation fn liveness nvregs avail spilled colors
              fixed-map precolored graph))

;; ---------------------------------------------------------------------------
;; accessors

(define (allocation-color alloc vreg-id)
  (vector-ref (allocation-colors alloc) vreg-id))

(define (allocation-spilled? alloc vreg-id)
  (bitset-member? (allocation-spilled alloc) vreg-id))

(define (allocation-slot-vregs alloc)
  (allocation-spilled alloc))

(define (allocation-slot-home? alloc vreg-id)
  (bitset-member? (allocation-slot-vregs alloc) vreg-id))

(define (allocation-register-home? alloc vreg-id)
  (and (allocation-color alloc vreg-id)
       (not (allocation-slot-home? alloc vreg-id))
       #t))

(define (allocation-call-live liveness block-idx item-idx)
  (liveness-call-live-bitset liveness block-idx item-idx))
