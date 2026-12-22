#lang racket/base

;; Register allocation for rt LIR.
;;
;; The ABI has no callee-saved scratch registers.  Therefore every vreg in
;; call-live(i) = live-out(i) - defs(i) of a call (or an ALL-clobbering asm
;; barrier) is forced to a frame slot.  Remaining vregs are colored by
;; deterministic Chaitin simplify/select over the exact liveness interference
;; graph.  Fixed asm vregs are precolored and unspillable.

(provide (struct-out allocation)
         allocate-registers
         allocation-color
         allocation-forced?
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
   forced-slots        ; bitset
   spilled             ; bitset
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

(define (collect-forced-slots fn liveness)
  (define blocks (lir-function-blocks fn))
  (define forced 0)
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define m (vector-length (lir-block-instrs b)))
    ;; Instructions plus terminator; tailcall has empty live-out so it adds
    ;; nothing, but treating every ALL-clobber item uniformly is harmless.
    (for ([_item (in-range (add1 m))] [ii (in-naturals)])
      (define info (liveness-item-info liveness bi ii))
      (when (eq? (inst-info-clobbers info) 'all)
        (define call-live (liveness-call-live-bitset liveness bi ii))
        (set! forced (bitwise-ior forced call-live)))))
  forced)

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

(define (allocate-registers fn liveness)
  (unless (and (lir-function? fn) (liveness-result? liveness))
    (error 'regalloc "expected lir-function and liveness-result"))
  (define nvregs (lir-function-nvregs fn))
  (define avail (available-registers))
  (define k (length avail))
  (define forced (collect-forced-slots fn liveness))
  (define-values (fixed-map precolored) (collect-fixed-map fn))
  (define graph (build-interference fn liveness nvregs))

  ;; A fixed vreg cannot also be forced to a slot.
  (for ([v (in-hash-keys fixed-map)])
    (when (bitset-member? forced v)
      (error 'regalloc
             "vreg ~a is both forced-slot (live across call) and fixed to ~a"
             v (hash-ref fixed-map v)))
    (unless (< v nvregs)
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
  (define candidate-mask (bitset-diff non-fixed-mask forced))
  (define candidate-ids
    (for/list ([v (range 0 nvregs)]
               #:when (bitset-member? candidate-mask v))
      v))

  ;; Restricted candidate adjacency for simplify degree.
  (define cand-adj (make-vector nvregs 0))
  (for ([v (in-list candidate-ids)])
    (vector-set! cand-adj v
                 (bitset-diff (vector-ref graph v) fixed-mask)))

  (define (candidate-degree v remaining)
    (bitset-count (bitset-diff (vector-ref cand-adj v) remaining)))

  ;; Deterministic simplify: repeatedly remove a low-degree node; if none,
  ;; choose highest-degree node (tie: lowest vreg id) as a potential spill.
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
            (let ([best (car rem-ids)])
              (for/fold ([best best]
                         [best-deg (candidate-degree best remaining)])
                        ([v (in-list (cdr rem-ids))])
                (define d (candidate-degree v remaining))
                (if (> d best-deg)
                    (values v d)
                    (values best best-deg))))))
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
    (define chosen
      (for/first ([r (in-list avail)]
                  #:unless (set-member? occupied r))
        r))
    (if chosen
        (vector-set! colors v chosen)
        (set! spilled (bitwise-ior spilled (arithmetic-shift 1 v)))))

  ;; Forced and spilled vregs have slot homes (colors[v] = #f).
  (for ([v (in-list (bitset-members forced))])
    (vector-set! colors v #f))
  (for ([v (in-list (bitset-members spilled))])
    (vector-set! colors v #f))

  (allocation fn liveness nvregs avail forced spilled colors
              fixed-map precolored graph))

;; ---------------------------------------------------------------------------
;; accessors

(define (allocation-color alloc vreg-id)
  (vector-ref (allocation-colors alloc) vreg-id))

(define (allocation-forced? alloc vreg-id)
  (bitset-member? (allocation-forced-slots alloc) vreg-id))

(define (allocation-spilled? alloc vreg-id)
  (bitset-member? (allocation-spilled alloc) vreg-id))

(define (allocation-slot-vregs alloc)
  (bitwise-ior (allocation-forced-slots alloc)
               (allocation-spilled alloc)))

(define (allocation-slot-home? alloc vreg-id)
  (bitset-member? (allocation-slot-vregs alloc) vreg-id))

(define (allocation-register-home? alloc vreg-id)
  (and (allocation-color alloc vreg-id)
       (not (allocation-slot-home? alloc vreg-id))
       #t))

(define (allocation-call-live liveness block-idx item-idx)
  (liveness-call-live-bitset liveness block-idx item-idx))
