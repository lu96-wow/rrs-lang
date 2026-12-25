#lang racket/base

;; Register allocation for rt LIR.
;;
;; Design: bitset Chaitin-Briggs with optimistic simplification/select over the
;; exact interference graph supplied by analyzer + liveness.  There is no
;; iterative spill rewrite pass: values that cannot be colored receive slot
;; homes in assign.rkt, where spill slots are colored/reused and call-live
;; values get caller-save slots.
;;
;; Fixed inline-asm vregs are precolored and unspillable.  Available physical
;; registers come from compiler/abi/riscv64 minus emitter scratch registers.

(provide (struct-out allocation)
         allocate-registers
         allocation-color
         allocation-spilled?
         allocation-slot-vregs
         allocation-register-home?
         allocation-fixed?
         allocation-call-live

         available-registers
         compute-spill-weights)

(require racket/list
         racket/set
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "analyzer.rkt"
         "liveness.rkt"
         "../rv64/target.rkt")

(define current-regalloc-loc (make-parameter #f))

(define (regalloc-error fmt . args)
  (rt-error 'rt-regalloc (apply format fmt args)
            (or (current-regalloc-loc)
                (origin 'rt-regalloc 'unknown #f))))

(struct allocation
  (function
   liveness
   nvregs
   available-registers
   spilled                 ; bitset of vregs with slot homes
   colors                  ; vector vreg-id -> preg symbol or #f
   fixed-map               ; hash vreg-id -> canonical preg symbol
   precolored              ; sorted list of fixed physical register symbols
   interference            ; vector vreg-id -> neighbor bitset
   move-hints              ; vector vreg-id -> sorted list of (neighbor . weight)
   ref-weight              ; vector vreg-id -> loop-weighted use/def weight
   call-save-weight        ; vector vreg-id -> loop-weighted call-live weight
   spill-weight            ; vector vreg-id -> ref-weight - call-save-weight
   )
  #:transparent)

(define (sorted-unique xs) (sort (remove-duplicates xs) <))
(define (sorted-symbols xs) (sort (remove-duplicates xs) symbol<?))

(define (available-registers)
  ;; Both emitter template scratch and the relaxation layer's reserved scratch
  ;; are owned by the backend, so register allocation never assigns them.
  (for/list ([r (in-list riscv64-scratch-registers)]
             #:unless (memq r rv64-reserved-registers))
    r))

;; ---------------------------------------------------------------------------
;; fixed asm precolors

(define (collect-fixed-map fn)
  (define fixed (make-hash))
  (define precolored '())
  (for ([b (in-vector (lir-function-blocks fn))])
    (for ([inst (in-vector (lir-block-instrs b))])
      (when (lir-asm? inst)
        (define info (analyze-instr inst))
        (for ([(v p) (in-hash (inst-info-fixed-map info))])
          (define old (hash-ref fixed v #f))
          (when (and old (not (eq? old p)))
            (parameterize ([current-regalloc-loc
                            (or (lir-instruction-loc inst)
                                (lir-function-loc fn))])
              (regalloc-error
               "function ~a vreg ~a fixed to conflicting registers ~a and ~a"
               (lir-function-name fn) v old p)))
          (hash-set! fixed v p))
        (for ([p (in-list (inst-info-precolored info))])
          (unless (member p precolored)
            (set! precolored (cons p precolored)))))))
  (values fixed (sorted-symbols precolored)))

;; ---------------------------------------------------------------------------
;; move hints

(define (collect-move-hints fn nvregs)
  (define raw (make-vector nvregs '()))
  (define (add! a b w)
    (when (and (lir-vreg? a) (lir-vreg? b))
      (define ai (lir-vreg-id a))
      (define bi (lir-vreg-id b))
      (when (not (= ai bi))
        (vector-set! raw ai (cons (cons bi w) (vector-ref raw ai)))
        (vector-set! raw bi (cons (cons ai w) (vector-ref raw bi))))))
  (for ([b (in-vector (lir-function-blocks fn))])
    (for ([inst (in-vector (lir-block-instrs b))])
      (when (lir-mov? inst)
        (add! (lir-mov-dst inst) (lir-mov-src inst) 2))))
  (for/vector ([v (in-range nvregs)])
    (define h (make-hash))
    (for ([p (in-list (vector-ref raw v))])
      (hash-update! h (car p) (lambda (w) (+ w (cdr p))) 0))
    (sort (for/list ([(n w) (in-hash h)]) (cons n w))
          (lambda (a b)
            (if (= (cdr a) (cdr b))
                (< (car a) (car b))
                (> (cdr a) (cdr b)))))))

;; ---------------------------------------------------------------------------
;; spill / call-save weights

(define (compute-loop-depths liveness)
  (define n (vector-length (liveness-result-successors liveness)))
  (define rpo (liveness-rpo liveness))
  (define pos (make-vector n 0))
  (for ([bi (in-vector rpo)] [i (in-naturals)])
    (vector-set! pos bi i))
  (define depth (make-vector n 0))
  (for ([b (in-range n)])
    (define pb (vector-ref pos b))
    (for ([s (in-list (liveness-successors liveness b))])
      (define ps (vector-ref pos s))
      (when (<= ps pb)
        (for ([k (in-range ps (add1 pb))])
          (define bi (vector-ref rpo k))
          (vector-set! depth bi (add1 (vector-ref depth bi)))))))
  depth)

(define (block-loop-factor depth)
  (expt 4 (min depth 8)))

(define (compute-spill-weights fn liveness)
  (define nvregs (lir-function-nvregs fn))
  (define nblocks (vector-length (lir-function-blocks fn)))
  (define depths (compute-loop-depths liveness))
  (define ref-weight (make-vector nvregs 0))
  (define save-weight (make-vector nvregs 0))
  (for ([bi (in-range nblocks)])
    (define factor (block-loop-factor (vector-ref depths bi)))
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (for ([v (in-list (inst-info-uses info))])
        (vector-set! ref-weight v
                     (+ (vector-ref ref-weight v) (* 2 factor))))
      (for ([v (in-list (inst-info-defs info))])
        (vector-set! ref-weight v
                     (+ (vector-ref ref-weight v) factor)))
      (when (info-call? info)
        (define live (liveness-call-live-bitset liveness bi ii))
        (for ([v (in-list (bitset-members live))])
          (vector-set! save-weight v
                       (+ (vector-ref save-weight v) (* 2 factor)))))))
  (define spill-weight
    (for/vector ([v (in-range nvregs)])
      (- (vector-ref ref-weight v) (vector-ref save-weight v))))
  (values ref-weight save-weight spill-weight))

;; ---------------------------------------------------------------------------
;; interference graph

(define (build-interference fn liveness nvregs)
  (define graph (make-vector nvregs 0))
  (define (add-edge! a b)
    (unless (= a b)
      (vector-set! graph a
                   (bitwise-ior (vector-ref graph a)
                                (arithmetic-shift 1 b)))
      (vector-set! graph b
                   (bitwise-ior (vector-ref graph b)
                                (arithmetic-shift 1 a)))))
  (define nblocks (vector-length (lir-function-blocks fn)))
  (for ([bi (in-range nblocks)])
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (define live-out (liveness-item-live-out liveness bi ii))
      (define defs (inst-info-defs info))
      (define defs-bits (bitset-from-ids defs))
      (define live-or-defs (bitwise-ior live-out defs-bits))
      (for ([d (in-list defs)])
        (define neighbors
          (bitset-diff live-or-defs (arithmetic-shift 1 d)))
        (for ([n (in-list (bitset-members neighbors))])
          (add-edge! d n)))
      (when (inst-info-clique? info)
        (define all (inst-info-all-vregs info))
        (for* ([a (in-list all)]
               [b (in-list all)]
               #:unless (= a b))
          (add-edge! a b)))
      (for ([f (in-hash-keys (inst-info-fixed-map info))])
        (define all-bits (bitset-from-ids (inst-info-all-vregs info)))
        (define neighbors
          (bitset-diff (bitwise-ior all-bits live-out)
                       (arithmetic-shift 1 f)))
        (for ([n (in-list (bitset-members neighbors))])
          (add-edge! f n)))))
  graph)

;; ---------------------------------------------------------------------------
;; coloring

(define (check-fixed-conflicts! fixed-map graph nvregs who)
  (for ([(v p) (in-hash fixed-map)])
    (unless (and (exact-nonnegative-integer? v) (< v nvregs))
      (regalloc-error "~a: fixed vreg ~a out of range" who v)))
  (define ids (sorted-unique (hash-keys fixed-map)))
  (for* ([a (in-list ids)]
         [b (in-list ids)]
         #:unless (>= a b))
    (define pa (hash-ref fixed-map a))
    (define pb (hash-ref fixed-map b))
    (when (and (eq? pa pb)
               (bitset-member? (vector-ref graph a) b))
      (regalloc-error
             "~a: interfering fixed vregs ~a and ~a both pin register ~a"
             who a b pa))))

(define (allocate-registers fn liveness)
  (unless (and (lir-function? fn) (liveness-result? liveness))
    (regalloc-error "expected lir-function and liveness-result"))
  (parameterize ([current-regalloc-loc
                  (or (lir-function-loc fn)
                      (origin 'rt-regalloc 'function #f))])
    (allocate-registers/impl fn liveness)))

(define (allocate-registers/impl fn liveness)
  (define nvregs (lir-function-nvregs fn))
  (define avail (available-registers))
  (define k (length avail))
  (define-values (fixed-map precolored) (collect-fixed-map fn))
  (define graph (build-interference fn liveness nvregs))
  (check-fixed-conflicts! fixed-map graph nvregs (lir-function-name fn))
  (define move-hints (collect-move-hints fn nvregs))
  (define-values (ref-weight save-weight spill-weight)
    (compute-spill-weights fn liveness))

  (define fixed-ids (sorted-unique (hash-keys fixed-map)))
  (define fixed-mask (bitset-from-ids fixed-ids))
  (define all-mask (bitset-from-range nvregs))
  (define remaining (bitset-diff all-mask fixed-mask))

  (define (candidate-degree v remaining-mask)
    (bitset-count
     (bitset-intersect (vector-ref graph v)
                       (bitwise-ior remaining-mask fixed-mask))))

  ;; Deterministic optimistic simplify.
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
            (car
             (sort rem-ids
                   (lambda (a b)
                     (define da (max 1 (candidate-degree a remaining)))
                     (define db (max 1 (candidate-degree b remaining)))
                     (define ra (/ (vector-ref spill-weight a) da))
                     (define rb (/ (vector-ref spill-weight b) db))
                     (if (= ra rb) (< a b) (< ra rb)))))))
      (set! stack (cons chosen stack))
      (set! remaining
            (bitset-diff remaining (arithmetic-shift 1 chosen)))
      (loop)))

  ;; Select colors in reverse simplify order.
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
                  #:when (let ([c (vector-ref colors (car h))])
                           (and c
                                (memq c avail)
                                (not (set-member? occupied c)))))
        (vector-ref colors (car h))))
    (define chosen
      (or hinted
          (for/first ([r (in-list avail)]
                      #:unless (set-member? occupied r))
            r)))
    (if chosen
        (vector-set! colors v chosen)
        (set! spilled (bitwise-ior spilled (arithmetic-shift 1 v)))))

  ;; Spilled vregs have slot homes.
  (for ([v (in-list (bitset-members spilled))])
    (vector-set! colors v #f))

  (allocation fn liveness nvregs avail spilled colors
              fixed-map precolored graph move-hints
              ref-weight save-weight spill-weight))

;; ---------------------------------------------------------------------------
;; accessors

(define (allocation-color alloc vreg-id)
  (vector-ref (allocation-colors alloc) vreg-id))

(define (allocation-spilled? alloc vreg-id)
  (bitset-member? (allocation-spilled alloc) vreg-id))

(define (allocation-slot-vregs alloc)
  (allocation-spilled alloc))

(define (allocation-register-home? alloc vreg-id)
  (and (allocation-color alloc vreg-id)
       (not (allocation-spilled? alloc vreg-id))
       #t))

(define (allocation-fixed? alloc vreg-id)
  (hash-has-key? (allocation-fixed-map alloc) vreg-id))

(define (allocation-call-live liveness block-idx item-idx)
  (liveness-call-live-bitset liveness block-idx item-idx))
