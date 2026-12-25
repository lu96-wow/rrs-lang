#lang racket/base

;; Register allocation for scheme LIR (S2).
;;
;; Vregs are colored by deterministic Chaitin simplify/select over the exact
;; liveness interference graph.  Values that actually run out of registers are
;; spilled to frame slots (slot reuse is done in assign.rkt).  Values live
;; across calls are not forced to permanent slot homes: assign.rkt splits them
;; with caller-save save/reload slots around each call.  All vregs are scheme
;; values; there are no fixed precolored registers yet.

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
         "lir.rkt"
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
  ;; Both emitter template scratch and the relaxation layer's reserved scratch
  ;; are owned by the backend, so register allocation never assigns them.
  (for/list ([r (in-list riscv64-scratch-registers)]
             #:unless (memq r rv64-reserved-registers))
    r))

;; Compute call-live bitset at an instruction/terminator item.
(define (liveness-call-live-bitset liveness block-idx item-idx)
  (define info (liveness-item-info liveness block-idx item-idx))
  (define live-out (liveness-item-live-out liveness block-idx item-idx))
  (define defs (bitset-from-ids (sl-info-defs info)))
  (bitset-diff live-out defs))

(define (build-interference fn liveness nvregs)
  (define graph (make-vector nvregs 0))
  (define blocks (sl-function-blocks fn))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (sl-block-instrs b))
    (define m (vector-length instrs))
    (for ([_item (in-range (add1 m))] [ii (in-naturals)])
      (define info (liveness-item-info liveness bi ii))
      (define live-out (liveness-item-live-out liveness bi ii))
      (define defs-bits (bitset-from-ids (sl-info-defs info)))
      ;; defs x (live-out U defs)
      (for ([d (in-list (sl-info-defs info))])
        (define neighbors
          (bitset-diff (bitwise-ior live-out defs-bits)
                       (arithmetic-shift 1 d)))
        (for ([n (in-list (bitset-members neighbors))])
          (add-edge! graph d n)))))
  graph)

(define (compute-spill-costs liveness nvregs)
  (define costs (make-vector nvregs 0))
  (define nblocks (vector-length (liveness-result-block-live-in liveness)))
  (for ([bi (in-range nblocks)])
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (for ([v (in-list (sl-info-uses info))])
        (vector-set! costs v (+ (vector-ref costs v) 2)))
      (for ([v (in-list (sl-info-defs info))])
        (vector-set! costs v (+ (vector-ref costs v) 1)))))
  costs)

(define (collect-move-hints fn nvregs)
  (define hints (make-vector nvregs '()))
  (for ([b (in-vector (sl-function-blocks fn))])
    (for ([inst (in-vector (sl-block-instrs b))])
      (when (sl-mov? inst)
        (define d (sl-mov-dst inst))
        (define s (sl-mov-src inst))
        (when (and (sl-vreg? d) (sl-vreg? s) (not (= (sl-vreg-id d) (sl-vreg-id s))))
          (define di (sl-vreg-id d))
          (define si (sl-vreg-id s))
          (vector-set! hints di (cons si (vector-ref hints di)))
          (vector-set! hints si (cons di (vector-ref hints si)))))))
  hints)

(define (allocate-registers fn liveness)
  (unless (and (sl-function? fn) (liveness-result? liveness))
    (error 'scheme-regalloc "expected sl-function and liveness-result"))
  (define nvregs (sl-function-nvregs fn))
  (define avail (available-registers))
  (define k (length avail))
  (define graph (build-interference fn liveness nvregs))
  (define spill-costs (compute-spill-costs liveness nvregs))
  (define move-hints (collect-move-hints fn nvregs))

  (define candidate-mask (bitset-from-range nvregs))

  (define (candidate-degree v remaining)
    (bitset-count
     (bitset-intersect (vector-ref graph v) remaining)))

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

  (allocation fn liveness nvregs avail spilled colors graph))

;; ---------------------------------------------------------------------------
;; accessors

(define (allocation-color alloc id)
  (vector-ref (allocation-colors alloc) id))

(define (allocation-spilled? alloc id)
  (bitset-member? (allocation-spilled alloc) id))

(define (allocation-slot-vregs alloc)
  (allocation-spilled alloc))

(define (allocation-slot-home? alloc id)
  (bitset-member? (allocation-slot-vregs alloc) id))

(define (allocation-register-home? alloc id)
  (and (allocation-color alloc id)
       (not (allocation-slot-home? alloc id))
       #t))

(define (allocation-call-live liveness block-idx item-idx)
  (liveness-call-live-bitset liveness block-idx item-idx))
