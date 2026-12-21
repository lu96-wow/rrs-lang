#lang racket/base

;; Spill plan: post-allocation register caching for spilled vregs.
;;
;; The plan is pure printable data:
;;
;;   (spill-plan
;;     (segments
;;       ((vreg ((start-pos end-pos preg load? store?) ...)) ...))
;;     (stats ((segments n) (cached-vregs m))))
;;
;; A segment means: for positions [start-pos .. end-pos] (inclusive), the
;; spilled vreg lives in physical register `preg` instead of being loaded and
;; stored around every individual use/def.
;;
;; Invariants:
;; - segments never span a `call`, `tailcall`, or `asm` barrier;
;; - `preg` is in allocation-registers and is not busy at any position of the
;;   segment (neither a live coloured vreg nor a literal/fixed preg);
;; - two segments that overlap in position have different pregs;
;; - if `load?` is true, the first access is a read and the value is loaded
;;   from its home slot before that instruction;
;; - if `store?` is true, the segment defines the vreg and it is live after
;;   the last access, so the home slot is written at the segment end;
;; - rematerialized vregs never receive segments (their const is re-emitted at
;;   each use).
;;
;; Segments may continue across a layout-linear jump edge only when the
;; predecessor ends in `jump` to the layout-next block and that block has a
;; single predecessor; all other block boundaries remain segment barriers.

(provide spill-plan?
         make-spill-plan
         spill-plan-segments
         spill-plan-segment-of
         spill-plan-stats
         build-spill-plan/profile
         verify-spill-plan/profile)

(require racket/list
         "../common/sexp.rkt"
         racket/vector
         racket/match
         "../common/diagnostic.rkt"
         "ir.rkt"
         "cfg.rkt"
         "bitset.rkt"
         "schema.rkt"
         "liveness.rkt"
         "types.rkt"
         "registers.rkt"
         "allocate.rkt"
         "spill.rkt"
         "weights.rkt")


(define (spill-plan? x) (tagged-list? x 'spill-plan))
(define (make-spill-plan segments stats)
  (list 'spill-plan
        (list 'segments segments)
        (list 'stats stats)))
(define (spill-plan-segments p) (tagged-field p 'segments))
(define (spill-plan-stats p) (tagged-field p 'stats))
(define (spill-plan-segment-of p v)
  (define row (assv v (spill-plan-segments p)))
  (if row (cadr row) '()))

;; ---------------------------------------------------------------------------
;; helpers

(define (make-lookup n alist value-key)
  (define v (make-vector n #f))
  (for ([entry (in-list alist)])
    (define i (car entry))
    (when (< i n)
      (vector-set! v i (value-key entry))))
  v)

(define (bits->pregs n bits colors)
  (for/list ([v (in-list (bits->ids bits))]
             #:when (vector-ref colors v))
    (vector-ref colors v)))

(define (position-instrs fun cfg)
  (define npos
    (for/fold ([m 0]) ([b (in-range (cfg-nblocks cfg))])
      (max m (cfg-block-end cfg b))))
  (define vec (make-vector npos #f))
  (for ([b (in-range (cfg-nblocks cfg))])
    (define first (cfg-block-first cfg b))
    (define blk (core-fun-block fun b))
    (for ([instr (in-list (core-block-instrs+term blk))]
          [pos (in-naturals first)])
      (vector-set! vec pos instr)))
  (values vec npos))

(define (range-regions barrier-v first end)
  (let loop ([pos first] [start #f] [regions '()])
    (cond
      [(>= pos end)
       (reverse (if start
                    (cons (list start (sub1 pos)) regions)
                    regions))]
      [(vector-ref barrier-v pos)
       (loop (add1 pos) #f
             (if start
                 (cons (list start (sub1 pos)) regions)
                 regions))]
      [else
       (loop (add1 pos) (or start pos) regions)])))

;; A segment may continue from block b to layout-next block b+1 only when the
;; CFG guarantees that this is the unique execution continuation:
;;   - b ends with `jump` to b+1's label;
;;   - b+1 has exactly one predecessor, b.
;; then there is no other path that could enter b+1 without the cached
;; register being defined.
(define (eligible-block-boundary? fun cfg b)
  (define n (cfg-nblocks cfg))
  (and (< b (sub1 n))
       (let* ([next (add1 b)]
              [blk (core-fun-block fun b)]
              [term (core-block-term blk)])
         (and (eq? (core-instr-op term) 'jump)
              (equal? (instr-arg term 0)
                      (cfg-block-label cfg next))
              (equal? (cfg-block-preds cfg next) (list b))))))

(define (linear-block-groups fun cfg)
  (define n (cfg-nblocks cfg))
  (let loop ([b 0] [cur '()] [groups '()])
    (cond
      [(>= b n)
       (reverse (if (null? cur) groups (cons (reverse cur) groups)))]
      [(null? cur) (loop (add1 b) (list b) groups)]
      [(eligible-block-boundary? fun cfg (car cur))
       (loop (add1 b) (cons b cur) groups)]
      [else
       (loop (add1 b) (list b) (cons (reverse cur) groups))])))

(define (segment-before? a b)
  ;; a/b = (vreg first last load? store? access-count ref-weight)
  (match-define (list av af al _a-load? _a-store? ac aw) a)
  (match-define (list bv bf bl _b-load? _b-store? bc bw) b)
  (cond
    [(> aw bw) #t]
    [(< aw bw) #f]
    [(> ac bc) #t]
    [(< ac bc) #f]
    [(< (- al af) (- bl bf)) #t]
    [(> (- al af) (- bl bf)) #f]
    [(< av bv) #t]
    [(> av bv) #f]
    [(< af bf) #t]
    [else #f]))

(define (find-free-preg candidates busy-v reserved first last)
  (findf
   (lambda (p)
     (for/and ([pos (in-range first (add1 last))])
       (and (not (memq p (vector-ref busy-v pos)))
            (not (memq p (vector-ref reserved pos))))))
   candidates))

(define (busy-pregs-at profile n colors instr before after)
  (remove-duplicates
   (append
    (instr-literal-pregs instr)
    (bits->pregs n before colors)
    (bits->pregs n after colors)
    (bits->pregs n (instr-reads-bits profile n instr) colors)
    (bits->pregs n (instr-writes-bits profile n instr) colors))))

;; ---------------------------------------------------------------------------
;; construction

(define (barrier-vector live npos)
  (define v (make-vector npos #f))
  (for ([site (in-list (live-info-barrier-sites live))])
    (define pos (car site))
    (when (< pos npos)
      (vector-set! v pos #t)))
  v)

(define (busy-vector profile n npos instr-v before-v after-v colors)
  (for/vector ([pos (in-range npos)])
    (busy-pregs-at profile n colors (vector-ref instr-v pos)
                   (vector-ref before-v pos)
                   (vector-ref after-v pos))))

(define (collect-segment-candidates profile fun cfg instr-v after-v
                                    barrier-v segmentable? weights)
  (define candidates-rev '())
  (for ([group (in-list (linear-block-groups fun cfg))])
    (define group-first (cfg-block-first cfg (car group)))
    (define group-last-block (car (reverse group)))
    (define group-end (cfg-block-end cfg group-last-block))
    (for ([region (in-list (range-regions barrier-v group-first group-end))])
      (define-values (rs re) (values (car region) (cadr region)))
      (define accesses (make-hash))       ; v -> positions, reverse order
      (for ([pos (in-range rs (add1 re))])
        (define instr (vector-ref instr-v pos))
        (define touched
          (remove-duplicates
           (append (instr-reads profile instr) (instr-writes profile instr))))
        (for ([v (in-list touched)])
          (when (segmentable? v)
            (hash-set! accesses v (cons pos (hash-ref accesses v '()))))))
      (for ([v (in-list (sort (hash-keys accesses) <))])
        (define ps (reverse (hash-ref accesses v)))
        (when (>= (length ps) 2)
          (define first (car ps))
          (define last (car (reverse ps)))
          (define first-instr (vector-ref instr-v first))
          (define load? (and (member v (instr-reads profile first-instr)) #t))
          (define has-def?
            (for/or ([pos (in-list ps)])
              (define instr (vector-ref instr-v pos))
              (and (member v (instr-writes profile instr)) #t)))
          (define live-after-last (vector-ref after-v last))
          (define store? (and has-def? (bits-member? live-after-last v)))
          (set! candidates-rev
                (cons (list v first last (and load? #t) (and store? #t)
                            (length ps) (weights-ref-of weights v))
                      candidates-rev))))))
  (reverse candidates-rev))

(define (segment-allowed-pregs busy-v first last)
  (for/list ([p (in-list allocation-registers)]
             #:unless
             (for/or ([pos (in-range first (add1 last))])
               (memq p (vector-ref busy-v pos))))
    p))

;; Assign in most-constrained-first order (fewest register choices across the
;; segment), then by the existing priority heuristic.  This avoids a long or
;; flexible segment taking the only register available to a constrained one.
(define (assign-segments candidates busy-v npos)
  (define reserved (make-vector npos '()))
  (define assigned (make-hash))
  (define ordered
    (sort candidates
          (lambda (a b)
            (define ca (length (segment-allowed-pregs
                                busy-v (list-ref a 1) (list-ref a 2))))
            (define cb (length (segment-allowed-pregs
                                busy-v (list-ref b 1) (list-ref b 2))))
            (cond
              [(< ca cb) #t]
              [(> ca cb) #f]
              [else (segment-before? a b)]))))
  (for ([entry (in-list ordered)])
    (match-define (list v first last load? store? count refw) entry)
    (define preg
      (find-free-preg allocation-registers busy-v reserved first last))
    (when preg
      (for ([pos (in-range first (add1 last))])
        (vector-set! reserved pos (cons preg (vector-ref reserved pos))))
      (hash-set! assigned v
                 (cons (list first last preg load? store?)
                       (hash-ref assigned v '())))))
  (for/list ([v (in-list (sort (hash-keys assigned) <))])
    (list v (sort (hash-ref assigned v) < #:key car))))

(define (build-spill-plan/profile profile fun cfg live allocation spill-map weights)
  (define n (core-fun-nvregs fun))
  (define-values (instr-v npos) (position-instrs fun cfg))

  (define colors (make-lookup n (allocation-colors allocation) cadr))
  (define spilled-bits (ids->bits n (allocation-spilled allocation)))
  (define remat-bits (ids->bits n (spill-map-remat-vregs spill-map)))
  (define (segmentable? v)
    (and (bits-member? spilled-bits v)
         (not (bits-member? remat-bits v))))

  (define-values (before-v after-v _npos)
    (live-before-after-vectors/profile profile fun cfg live))
  (define barrier-v (barrier-vector live npos))

  ;; Busy pregs at each position: coloured live vregs, instruction operands and
  ;; literal pregs.  Candidate pregs are disjoint from spill/emitter scratch.
  (define busy-v
    (busy-vector profile n npos instr-v before-v after-v colors))

  (define candidates
    (collect-segment-candidates profile fun cfg instr-v after-v
                                barrier-v segmentable? weights))
  (define segments
    (assign-segments candidates busy-v npos))
  (define seg-count
    (for/sum ([row (in-list segments)]) (length (cadr row))))
  (make-spill-plan
   segments
   (list (list 'segments seg-count)
         (list 'cached-vregs (length segments)))))

;; ---------------------------------------------------------------------------
;; verification

(define (verify-spill-plan/profile profile fun cfg live allocation spill-map plan)
  (define ds '())
  (define (add! msg form)
    (set! ds (cons (make-diagnostic 'spill-plan msg form) ds)))

  (define n (core-fun-nvregs fun))
  (define-values (instr-v npos) (position-instrs fun cfg))
  (define-values (before-v after-v _npos)
    (live-before-after-vectors/profile profile fun cfg live))
  (define barrier-v (barrier-vector live npos))
  (define colors (make-lookup n (allocation-colors allocation) cadr))
  (define busy-v (busy-vector profile n npos instr-v before-v after-v colors))
  (define spilled (ids->bits n (allocation-spilled allocation)))
  (define remat (ids->bits n (spill-map-remat-vregs spill-map)))
  (define seen-preg-pos (make-vector npos '()))
  (define boundary (make-hash))
  (for ([b (in-range (cfg-nblocks cfg))])
    (define at (cfg-block-end cfg b))
    (when (< at npos)
      (hash-set! boundary at (eligible-block-boundary? fun cfg b))))

  (for ([row (in-list (spill-plan-segments plan))])
    (define v (car row))
    (unless (and (exact-nonnegative-integer? v) (< v n)
                 (bits-member? spilled v)
                 (not (bits-member? remat v)))
      (add! "segment vreg is not a spillable non-remat vreg" (list 'vreg v)))
    (define prev-end -1)
    (for ([seg (in-list (cadr row))])
      (match-define (list first last preg load? store?) seg)
      (when (or (< first 0) (> first last) (>= last npos))
        (add! "segment range out of order" (list 'vreg v 'segment seg)))
      (when (<= first prev-end)
        (add! "segments for a vreg overlap" (list 'vreg v 'segment seg)))
      (set! prev-end last)
      (unless (candidate-registers? preg)
        (add! "segment preg is not a candidate register"
              (list 'vreg v 'preg preg)))
      (for ([pos (in-range first (add1 last))])
        (when (and (> pos first)
                   (hash-has-key? boundary pos)
                   (not (hash-ref boundary pos)))
          (add! "segment crosses a non-linear block boundary"
                (list 'vreg v 'pos pos)))
        (when (vector-ref barrier-v pos)
          (add! "segment crosses a barrier" (list 'vreg v 'pos pos)))
        (when (memq preg (vector-ref seen-preg-pos pos))
          (add! "overlapping segments share a register"
                (list 'vreg v 'pos pos 'preg preg)))
        (vector-set! seen-preg-pos pos
                     (cons preg (vector-ref seen-preg-pos pos)))
        (when (memq preg (vector-ref busy-v pos))
          (add! "segment register is busy at position"
                (list 'vreg v 'pos pos 'preg preg))))
      (when load?
        (unless (member v (instr-reads profile (vector-ref instr-v first)))
          (add! "load? segment does not start with a read"
                (list 'vreg v 'seg seg))))
      (when store?
        (unless (bits-member? (vector-ref after-v last) v)
          (add! "store? segment is not live after its end"
                (list 'vreg v 'seg seg))))))
  (reverse ds))
