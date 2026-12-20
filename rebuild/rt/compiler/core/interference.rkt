#lang racket/base

;; Interference graph construction: core IR + live-info + weights -> ra-problem.
;;
;; The graph is an explicit s-exp datum.  Edges are `defs × (live-after ∪ defs)`,
;; never `defs × live-before`: the destination may reuse the register of the
;; last source read by the same instruction.
;;
;; `interference` requires `weights` explicitly; `ra-problem.moves` is the only
;; move-hint representation and is always `((v1 v2 weight) ...)`.

(provide ra-problem?
         make-ra-problem
         ra-problem-nvregs
         ra-problem-k
         ra-problem-candidates
         ra-problem-adj
         ra-problem-fixed
         ra-problem-forbidden
         ra-problem-forced
         ra-problem-spillable
         ra-problem-unspillable
         ra-problem-cost
         ra-problem-moves
         build-interference-adj/profile
         interference/profile
         interference-cost/profile)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "cfg.rkt"
         "bitset.rkt"
         "schema.rkt"
         "liveness.rkt"
         "weights.rkt"
         "registers.rkt")


(define (ra-problem? x) (tagged-list? x 'ra-problem))
(define (make-ra-problem nvregs k candidates adj fixed forbidden
                         forced spillable unspillable cost moves)
  ;; moves : ((v1 v2 weight) ...), explicit weighted move hints only.
  (list 'ra-problem
        (list 'nvregs nvregs)
        (list 'k k)
        (list 'candidates candidates)
        (list 'adj adj)
        (list 'fixed fixed)
        (list 'forbidden forbidden)
        (list 'forced forced)
        (list 'spillable spillable)
        (list 'unspillable unspillable)
        (list 'cost cost)
        (list 'moves moves)))
(define (ra-problem-nvregs p) (tagged-field p 'nvregs))
(define (ra-problem-k p) (tagged-field p 'k))
(define (ra-problem-candidates p) (tagged-field p 'candidates))
(define (ra-problem-adj p) (tagged-field p 'adj))
(define (ra-problem-fixed p) (tagged-field p 'fixed))
(define (ra-problem-forbidden p) (tagged-field p 'forbidden))
(define (ra-problem-forced p) (tagged-field p 'forced))
(define (ra-problem-spillable p) (tagged-field p 'spillable))
(define (ra-problem-unspillable p) (tagged-field p 'unspillable))
(define (ra-problem-cost p) (tagged-field p 'cost))
(define (ra-problem-moves p) (tagged-field p 'moves))


;; ---------------------------------------------------------------------------
;; graph construction

;; Internally adjacency rows are bitsets; the printable `ra-problem.adj`
;; projection is produced once at the end as sorted id lists.
(define (add-edge! adj a b)
  (unless (= a b)
    (vector-set! adj a (bits-add (vector-ref adj a) b))
    (vector-set! adj b (bits-add (vector-ref adj b) a))))

(define (add-clique! adj ids)
  (for* ([a (in-list ids)] [b (in-list ids)])
    (add-edge! adj a b)))

(define (add-bipartite! adj as bs)
  (for* ([a (in-list as)] [b (in-list bs)])
    (add-edge! adj a b)))

(define (interference-cost/profile profile fun cfg live)
  (define n (live-info-nvregs live))
  (define cost (make-vector n 0))
  (for ([b (in-range (cfg-nblocks cfg))])
    (define w (block-weight (cfg-block-depth cfg b)))
    (define blk (core-fun-block fun b))
    (for ([instr (in-list (core-block-instrs+term blk))])
      (define ids
        (bits->ids
         (bits-union (instr-reads-bits profile n instr)
                     (instr-writes-bits profile n instr))))
      (for ([v (in-list ids)])
        (vector-set! cost v (+ (vector-ref cost v) w)))))
  (for/list ([c (in-vector cost)]) c))

;; all fixed-reg declarations in the function, deduplicated by vreg id
(define (function-fixed fun)
  (define entries
    (append*
     (for/list ([instr (in-list (core-fun-instrs fun))])
       (if (eq? (core-instr-op instr) 'asm)
           (core-asm-fixed instr)
           '()))))
  (reverse
   (for/fold ([acc '()]) ([f (in-list entries)])
     (if (assq (car f) acc) acc (cons f acc)))))

;; Build the interference adjacency list.  When `exclude-bits` is supplied
;; those vregs are left out of the graph (used by `interference` for forced
;; call-live nodes).  Spill-slot reuse calls this with no exclusions so that
;; forced nodes keep their real conflicts.
(define (build-interference-adj/profile profile fun cfg live [exclude-bits #f])
  (define n (live-info-nvregs live))
  (define adj (make-vector n (bits-empty n)))
  (define (included? v)
    (or (not exclude-bits) (not (bits-member? exclude-bits v))))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live/profile profile
     fun cfg live b (void)
     (lambda (pos instr before after acc)
       (define writes0 (instr-writes-bits profile n instr))
       (define writes (if exclude-bits (bits-diff writes0 exclude-bits) writes0))
       (define live-after (if exclude-bits (bits-diff after exclude-bits) after))
       (cond
         [(eq? (core-instr-op instr) 'asm)
          ;; fixed lives for the whole asm, and all asm vregs mutually
          ;; interfere.  The asm-local clique expresses both facts without
          ;; extending normal live ranges.
          (define this-fixed (map car (core-asm-fixed instr)))
          (define all
            (remove-duplicates
             (filter included?
                     (append (map cadr (core-asm-bind instr)) this-fixed))))
          (define live*
            (filter (lambda (v)
                      (and (included? v)
                           (not (member v all))))
                    (bits->ids live-after)))
          (add-clique! adj all)
          (add-bipartite! adj all live*)
          acc]
         [else
          (define ds (bits->ids writes))
          (add-clique! adj ds)
          (add-bipartite! adj ds (bits->ids live-after))
          acc]))))
  (for/list ([row (in-vector adj)]) (bits->ids row)))

(define (interference/profile profile fun cfg live weights)
  (define n (live-info-nvregs live))
  (define forced-list (live-info-call-live live))
  (define forced (ids->bits n forced-list))
  (define fixed (function-fixed fun))
  (define fixed-ids (map car fixed))
  (define fixed-bits (ids->bits n fixed-ids))
  (define adj-list (build-interference-adj/profile profile fun cfg live forced))
  (define spillable
    (for/list ([v (in-range n)]
               #:unless (or (bits-member? forced v)
                            (bits-member? fixed-bits v)))
      v))
  ;; Weighted move hints are explicit data from `weights`; no legacy pair
  ;; form and no implicit weight=1 fallback.
  (define moves
    (for/list ([m (in-list (weights-moves weights))]
               #:when (and (< (car m) n) (< (cadr m) n)))
      m))
  (make-ra-problem n
                   (length allocation-registers)
                   allocation-registers
                   adj-list
                   fixed
                   '()
                   forced-list
                   spillable
                   fixed-ids
                   (interference-cost/profile profile fun cfg live)
                   moves))
