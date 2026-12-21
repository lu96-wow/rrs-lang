#lang racket/base

;; Slot-level backward liveness, interference, and physical slot allocation
;; over the explicit rv64 MIR.
;;
;; All analyses iterate to a fixpoint over the instruction-level CFG, so loops
;; and forward/backward branches are handled uniformly.  Liveness keys are
;; virtual slot ids from mir-function; allocation maps every virtual slot to a
;; physical frame slot while honoring parameter slots 0 .. nparams-1, slot
;; classes, and non-overlapping slot reuse.

(provide (struct-out mir-safepoint)
         mir-analysis?
         analyze-mir-function
         mir-analysis-live-before
         mir-analysis-live-after
         mir-analysis-allocation
         mir-analysis-physical-slot
         mir-analysis-slot-classes
         mir-analysis-used-slots
         mir-analysis-frame-size
         mir-analysis-safepoint?
         mir-analysis-safepoint-live-slots
         mir-analysis-safepoint-live-vslots)

(require racket/list
         racket/match
         racket/set
         racket/vector
         "mir.rkt"
         "layout.rkt")

(struct mir-safepoint
  (inst-index live-vslots live-slots)
  #:transparent)

(struct mir-analysis
  (function
   live-before-vec
   live-after-vec
   successors
   label-index
   interference
   slot-allocation
   slot-classes
   used-slots
   frame-size
   safepoints)
  #:transparent)

(define (sorted-set-list s)
  (sort (set->list s) <))

;; ---------------------------------------------------------------------------
;; CFG + liveness

(define (instruction-successors body)
  (define n (vector-length body))
  (define label-index (make-hash))
  (for ([inst (in-vector body)] [i (in-naturals)])
    (when (mir-label? inst)
      (hash-set! label-index (mir-label-name inst) i)))
  (define (label-target name)
    (hash-ref label-index name
              (lambda ()
                (error 'analyze-mir-function "unknown MIR label ~a" name))))
  (define successors (make-vector n '()))
  (for ([inst (in-vector body)] [i (in-naturals)])
    (define next (and (< (add1 i) n) (add1 i)))
    (vector-set!
     successors i
     (match inst
       [(mir-jump target) (list (label-target target))]
       [(mir-branch _ _ _ target)
        (define taken (label-target target))
        (if next
            (if (= taken next) (list next) (list taken next))
            (list taken))]
       [(mir-return _) '()]
       [(mir-tailcall _ _) '()]
       [_ (if next (list next) '())])))
  (values successors label-index))

(define (compute-liveness body successors)
  (define n (vector-length body))
  (define before (make-vector n (set)))
  (define after (make-vector n (set)))
  (let loop ()
    (define changed? #f)
    (for ([i (in-range (sub1 n) -1 -1)])
      (define inst (vector-ref body i))
      (define out
        (for/fold ([s (set)]) ([succ (in-list (vector-ref successors i))])
          (set-union s (vector-ref before succ))))
      (define in
        (set-union (mir-inst-uses inst)
                   (set-subtract out (mir-inst-defs inst))))
      (unless (set=? out (vector-ref after i))
        (vector-set! after i out)
        (set! changed? #t))
      (unless (set=? in (vector-ref before i))
        (vector-set! before i in)
        (set! changed? #t)))
    (when changed? (loop)))
  (values before after))

;; ---------------------------------------------------------------------------
;; interference graph

(define (compute-interference body before after nslots)
  (define graph
    (for/vector ([_ (in-range nslots)]) (set)))
  (define (add-edge! a b)
    (unless (= a b)
      (vector-set! graph a (set-add (vector-ref graph a) b))
      (vector-set! graph b (set-add (vector-ref graph b) a))))
  ;; Conservative point set: live-before, live-after, and the instruction's
  ;; defs all interfere.  Including defs with live-out prevents a dead store
  ;; from clobbering a value that is live across the instruction.
  (for ([i (in-range (vector-length body))])
    (define inst (vector-ref body i))
    (define point
      (set-union (vector-ref before i)
                 (vector-ref after i)
                 (mir-inst-defs inst)))
    (define xs (set->list point))
    (for* ([a (in-list xs)]
           [b (in-list xs)]
           #:unless (= a b))
      (add-edge! a b)))
  graph)

;; ---------------------------------------------------------------------------
;; deterministic greedy slot allocation with classes

(define (allocate-slots fn interference)
  (define nparams (mir-function-nparams fn))
  (define classes (mir-function-vslot-classes fn))
  (define nslots (vector-length classes))
  (when (> nparams nslots)
    (error 'analyze-mir-function
           "function ~a has ~a params but only ~a virtual slots"
           (mir-function-name fn) nparams nslots))
  (define alloc (make-vector nslots #f))
  (define physical-class (make-hash))
  ;; Parameter virtual slots are pinned to their ABI parameter slots.
  (for ([i (in-range nparams)])
    (vector-set! alloc i i)
    (hash-set! physical-class i (vector-ref classes i)))
  (define used nparams)
  (define (degree v)
    (set-count (vector-ref interference v)))
  (define rest
    (sort (for/list ([v (in-range nparams nslots)]) v)
          (lambda (a b)
            (define da (degree a))
            (define db (degree b))
            (cond
              [(= da db) (< a b)]
              [else (> da db)]))))
  (for ([v (in-list rest)])
    (define vclass (vector-ref classes v))
    (define occupied
      (for/set ([nb (in-set (vector-ref interference v))]
                #:when (vector-ref alloc nb))
        (vector-ref alloc nb)))
    (define chosen
      (let loop ([c nparams])
        (cond
          [(set-member? occupied c) (loop (add1 c))]
          [(< c used)
           (if (eq? (hash-ref physical-class c) vclass)
               c
               (loop (add1 c)))]
          [else
           ;; c >= used: open a fresh physical slot of this class.
           (hash-set! physical-class c vclass)
           c])))
    (vector-set! alloc v chosen)
    (set! used (max used (add1 chosen))))
  (define physical-classes
    (for/vector ([i (in-range used)])
      (hash-ref physical-class i
                (lambda ()
                  (error 'analyze-mir-function
                         "missing class for physical slot ~a" i)))))
  (values alloc physical-classes used))

;; ---------------------------------------------------------------------------
;; safepoints and top-level analysis

(define (compute-safepoints body after alloc nslots)
  (define safepoints (make-vector (vector-length body) #f))
  (for ([inst (in-vector body)] [i (in-naturals)])
    (when (mir-inst-safepoint? inst)
      (define dst (mir-call-dst inst))
      ;; The call result is still in rv at the caller return PC and has not
      ;; been written into dst yet, so it must not appear in the live map.
      (define live-vslots (set-remove (vector-ref after i) dst))
      (for ([v (in-set live-vslots)])
        (unless (and (integer? v) (>= v 0) (< v nslots))
          (error 'analyze-mir-function "invalid live virtual slot ~s" v)))
      (define live-physical
        (sort
         (remove-duplicates
          (for/list ([v (in-set live-vslots)])
            (vector-ref alloc v)))
         <))
      (vector-set! safepoints i
                   (mir-safepoint i
                                  (sorted-set-list live-vslots)
                                  live-physical))))
  safepoints)

(define (analyze-mir-function fn)
  (define body (mir-function-body fn))
  (define classes (mir-function-vslot-classes fn))
  (define nslots (vector-length classes))
  (define-values (successors label-index)
    (instruction-successors body))
  (define-values (before after)
    (compute-liveness body successors))
  (define interference
    (compute-interference body before after nslots))
  (define-values (alloc physical-classes used)
    (allocate-slots fn interference))
  (define frame-size (frame-size-for-slots used))
  (define safepoints
    (compute-safepoints body after alloc nslots))
  (mir-analysis fn
                before
                after
                successors
                label-index
                interference
                alloc
                physical-classes
                used
                frame-size
                safepoints))

;; ---------------------------------------------------------------------------
;; accessors

(define (mir-analysis-live-before analysis inst-index)
  (sorted-set-list (vector-ref (mir-analysis-live-before-vec analysis) inst-index)))

(define (mir-analysis-live-after analysis inst-index)
  (sorted-set-list (vector-ref (mir-analysis-live-after-vec analysis) inst-index)))

(define (mir-analysis-allocation analysis)
  (mir-analysis-slot-allocation analysis))

(define (mir-analysis-physical-slot analysis vslot)
  (vector-ref (mir-analysis-slot-allocation analysis) vslot))

(define (mir-analysis-safepoint? analysis inst-index)
  (and (vector-ref (mir-analysis-safepoints analysis) inst-index) #t))

(define (mir-analysis-safepoint-live-slots analysis inst-index)
  (define sp (vector-ref (mir-analysis-safepoints analysis) inst-index))
  (and sp (mir-safepoint-live-slots sp)))

(define (mir-analysis-safepoint-live-vslots analysis inst-index)
  (define sp (vector-ref (mir-analysis-safepoints analysis) inst-index))
  (and sp (mir-safepoint-live-vslots sp)))
