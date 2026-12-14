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
         build-spill-plan
         verify-spill-plan)

(require racket/list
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

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (spill-plan? x) (tagged? x 'spill-plan))
(define (make-spill-plan segments stats)
  (list 'spill-plan
        (list 'segments segments)
        (list 'stats stats)))
(define (spill-plan-segments p) (field p 'segments))
(define (spill-plan-stats p) (field p 'stats))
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
    (define blk (list-ref (core-fun-blocks fun) b))
    (for ([instr (in-list (core-block-instrs+term blk))]
          [pos (in-naturals first)])
      (vector-set! vec pos instr)))
  (values vec npos))

(define (range-regions barrier-v first end)
  (define regions '())
  (let loop ([pos first] [start #f])
    (cond
      [(>= pos end)
       (when start
         (set! regions (cons (list start (sub1 pos)) regions)))
       (reverse regions)]
      [(vector-ref barrier-v pos)
       (when start
         (set! regions (cons (list start (sub1 pos)) regions)))
       (loop (add1 pos) #f)]
      [else
       (loop (add1 pos) (or start pos))])))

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
              [blk (list-ref (core-fun-blocks fun) b)]
              [term (core-block-term blk)])
         (and (eq? (core-instr-op term) 'jump)
              (equal? (list-ref (core-instr-args term) 0)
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
  ;; a/b = (v first last load? store? count ref-weight)
  (define av (list-ref a 0)) (define bv (list-ref b 0))
  (define af (list-ref a 1)) (define bf (list-ref b 1))
  (define al (list-ref a 2)) (define bl (list-ref b 2))
  (define ac (list-ref a 5)) (define bc (list-ref b 5))
  (define aw (list-ref a 6)) (define bw (list-ref b 6))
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

;; ---------------------------------------------------------------------------
;; construction

(define (build-spill-plan fun live allocation spill-map weights)
  (define n (core-fun-nvregs fun))
  (define cfg (live-info-cfg live))
  (define-values (instr-v npos) (position-instrs fun cfg))

  (define colors (make-lookup n (allocation-colors allocation) cadr))
  (define spilled-bits (ids->bits n (allocation-spilled allocation)))
  (define remat-bits (ids->bits n (spill-map-remat-vregs spill-map)))
  (define segmentable? (lambda (v)
                         (and (bits-member? spilled-bits v)
                              (not (bits-member? remat-bits v)))))

  ;; per-position live before/after bitsets
  (define before-v (make-vector npos #f))
  (define after-v (make-vector npos #f))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live
     fun live b (void)
     (lambda (pos instr before after acc)
       (vector-set! before-v pos before)
       (vector-set! after-v pos after)
       acc)))

  ;; barrier positions: call or asm
  (define barrier-v (make-vector npos #f))
  (for ([site (in-list (live-info-barrier-sites live))])
    (define pos (car site))
    (when (< pos npos)
      (vector-set! barrier-v pos #t)))

  ;; busy pregs at each position (coloured live vregs + instruction operands +
  ;; literal pregs).  Candidate pregs are disjoint from spill/emitter scratch,
  ;; so only allocation-register occupancies matter here.
  (define busy-v (make-vector npos '()))
  (for ([pos (in-range npos)])
    (define instr (vector-ref instr-v pos))
    (define before (vector-ref before-v pos))
    (define after (vector-ref after-v pos))
    (define reads (instr-reads-bits n instr))
    (define writes (instr-writes-bits n instr))
    (define busy
      (remove-duplicates
       (append
        (instr-literal-pregs instr)
        (bits->pregs n before colors)
        (bits->pregs n after colors)
        (bits->pregs n reads colors)
        (bits->pregs n writes colors))))
    (vector-set! busy-v pos busy))

  ;; collect candidate segments per linear chain of blocks, split at barriers
  (define candidates '())
  (for ([group (in-list (linear-block-groups fun cfg))])
    (define group-first (cfg-block-first cfg (car group)))
    (define group-last-block (car (reverse group)))
    (define group-end (cfg-block-end cfg group-last-block))
    (for ([region (in-list (range-regions barrier-v group-first group-end))])
      (define-values (rs re) (values (car region) (cadr region)))
      (define accesses (make-hash)) ; v -> list of positions (reverse order)
      (for ([pos (in-range rs (add1 re))])
        (define instr (vector-ref instr-v pos))
        (define touched
          (remove-duplicates
           (append (instr-reads instr) (instr-writes instr))))
        (for ([v (in-list touched)])
          (when (segmentable? v)
            (hash-set! accesses v (cons pos (hash-ref accesses v '())))))) 
      (for ([v (in-list (sort (hash-keys accesses) <))])
        (define ps (reverse (hash-ref accesses v)))
        (when (>= (length ps) 2)
          (define first (car ps))
          (define last (car (reverse ps)))
          (define first-instr (vector-ref instr-v first))
          (define load? (and (member v (instr-reads first-instr)) #t))
          (define has-def?
            (for/or ([pos (in-list ps)])
              (define instr (vector-ref instr-v pos))
              (and (member v (instr-writes instr)) #t)))
          (define live-after-last (vector-ref after-v last))
          (define store? (and has-def? (bits-member? live-after-last v)))
          (define refw (weights-ref-of weights v))
          (set! candidates
                (cons (list v first last (and load? #t) (and store? #t)
                            (length ps) refw)
                      candidates))))))

  ;; allocate segment registers greedily by priority, deterministic order
  (define reserved (make-vector npos '()))
  (define assigned (make-hash))
  (for ([entry (in-list (sort candidates segment-before?))])
    (match-define (list v first last load? store? count refw) entry)
    (define preg
      (find-free-preg allocation-registers busy-v reserved first last))
    (when preg
      (for ([pos (in-range first (add1 last))])
        (vector-set! reserved pos (cons preg (vector-ref reserved pos))))
      (hash-set! assigned v
                 (cons (list first last preg load? store?) 
                       (hash-ref assigned v '())))))

  (define segments
    (for/list ([v (in-list (sort (hash-keys assigned) <))])
      (list v (sort (hash-ref assigned v) < #:key car))))
  (define seg-count
    (for/sum ([row (in-list segments)]) (length (cadr row))))
  (make-spill-plan
   segments
   (list (list 'segments seg-count)
         (list 'cached-vregs (length segments)))))

;; ---------------------------------------------------------------------------
;; verification

(define (verify-spill-plan fun live allocation spill-map plan)
  (define ds '())
  (define n (core-fun-nvregs fun))
  (define cfg (live-info-cfg live))
  (define-values (instr-v npos) (position-instrs fun cfg))
  (define barrier-v (make-vector npos #f))
  (for ([site (in-list (live-info-barrier-sites live))])
    (when (< (car site) npos)
      (vector-set! barrier-v (car site) #t)))
  (define colors (make-lookup n (allocation-colors allocation) cadr))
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
      (set! ds (cons (make-diagnostic
                      'spill-plan
                      "segment vreg is not a spillable non-remat vreg"
                      (list 'vreg v))
                     ds)))
    (define prev-end -1)
    (for ([seg (in-list (cadr row))])
      (match-define (list first last preg load? store?) seg)
      (when (or (< first 0) (> first last) (>= last npos))
        (set! ds (cons (make-diagnostic
                        'spill-plan "segment range out of order"
                        (list 'vreg v 'segment seg))
                       ds)))
      (when (<= first prev-end)
        (set! ds (cons (make-diagnostic
                        'spill-plan "segments for a vreg overlap"
                        (list 'vreg v 'segment seg))
                       ds)))
      (set! prev-end last)
      (unless (candidate-registers? preg)
        (set! ds (cons (make-diagnostic
                        'spill-plan "segment preg is not a candidate register"
                        (list 'vreg v 'preg preg))
                       ds)))
      (for ([pos (in-range first (add1 last))])
        (when (and (> pos first)
                   (hash-has-key? boundary pos)
                   (not (hash-ref boundary pos)))
          (set! ds (cons (make-diagnostic
                          'spill-plan "segment crosses a non-linear block boundary"
                          (list 'vreg v 'pos pos))
                         ds)))
        (when (vector-ref barrier-v pos)
          (set! ds (cons (make-diagnostic
                          'spill-plan "segment crosses a barrier"
                          (list 'vreg v 'pos pos))
                         ds)))
        (when (memq preg (vector-ref seen-preg-pos pos))
          (set! ds (cons (make-diagnostic
                          'spill-plan "overlapping segments share a register"
                          (list 'vreg v 'pos pos 'preg preg))
                         ds)))
        (vector-set! seen-preg-pos pos
                     (cons preg (vector-ref seen-preg-pos pos)))
        (define instr (vector-ref instr-v pos))
        (define busy
          (remove-duplicates
           (append (instr-literal-pregs instr)
                   (bits->pregs n (live-before-at fun live pos) colors)
                   (bits->pregs n (live-after-at fun live pos) colors)
                   (bits->pregs n (instr-reads-bits n instr) colors)
                   (bits->pregs n (instr-writes-bits n instr) colors))))
        (when (memq preg busy)
          (set! ds (cons (make-diagnostic
                          'spill-plan "segment register is busy at position"
                          (list 'vreg v 'pos pos 'preg preg))
                         ds))))
      (when load?
        (unless (member v (instr-reads (vector-ref instr-v first)))
          (set! ds (cons (make-diagnostic
                          'spill-plan "load? segment does not start with a read"
                          (list 'vreg v 'seg seg))
                         ds))))
      (when store?
        (unless (bits-member? (live-after-at fun live last) v)
          (set! ds (cons (make-diagnostic
                          'spill-plan "store? segment is not live after its end"
                          (list 'vreg v 'seg seg))
                         ds))))))
  (reverse ds))
