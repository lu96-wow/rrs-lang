#lang racket/base

;; Interference graph construction: core IR + live-info -> ra-problem.
;;
;; The graph is an explicit s-exp datum.  Edges are `defs × (live-after ∪ defs)`,
;; never `defs × live-before`: the destination may reuse the register of the
;; last source read by the same instruction.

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
         build-interference-adj
         interference
         interference-cost)

(require racket/list
         "ir.rkt"
         "cfg.rkt"
         "bitset.rkt"
         "schema.rkt"
         "liveness.rkt"
         "registers.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (ra-problem? x) (tagged? x 'ra-problem))
(define (make-ra-problem nvregs k candidates adj fixed forbidden
                         forced spillable unspillable cost [moves '()])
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
(define (ra-problem-nvregs p) (field p 'nvregs))
(define (ra-problem-k p) (field p 'k))
(define (ra-problem-candidates p) (field p 'candidates))
(define (ra-problem-adj p) (field p 'adj))
(define (ra-problem-fixed p) (field p 'fixed))
(define (ra-problem-forbidden p) (field p 'forbidden))
(define (ra-problem-forced p) (field p 'forced))
(define (ra-problem-spillable p) (field p 'spillable))
(define (ra-problem-unspillable p) (field p 'unspillable))
(define (ra-problem-cost p) (field p 'cost))
(define (ra-problem-moves p)
  (define row (assq 'moves (cdr p)))
  (if row (cadr row) '()))

;; ---------------------------------------------------------------------------
;; graph construction

(define (insert-sorted x xs)
  (cond
    [(null? xs) (list x)]
    [(= x (car xs)) xs]
    [(< x (car xs)) (cons x xs)]
    [else (cons (car xs) (insert-sorted x (cdr xs)))]))

(define (add-edge! adj a b)
  (unless (= a b)
    (vector-set! adj a (insert-sorted b (vector-ref adj a)))
    (vector-set! adj b (insert-sorted a (vector-ref adj b)))))

(define (add-clique! adj ids)
  (for* ([a (in-list ids)] [b (in-list ids)])
    (add-edge! adj a b)))

(define (add-bipartite! adj as bs)
  (for* ([a (in-list as)] [b (in-list bs)])
    (add-edge! adj a b)))

(define (interference-cost fun live)
  (define cfg (live-info-cfg live))
  (define n (live-info-nvregs live))
  (define cost (make-vector n 0))
  (for ([b (in-range (cfg-nblocks cfg))])
    (define w (expt 4 (min (cfg-block-depth cfg b) 5)))
    (define blk (list-ref (core-fun-blocks fun) b))
    (for ([instr (in-list (core-block-instrs+term blk))])
      (define ids (remove-duplicates
                   (append (instr-reads instr) (instr-writes instr))))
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
(define (build-interference-adj fun live [exclude-bits #f])
  (define n (live-info-nvregs live))
  (define cfg (live-info-cfg live))
  (define adj (make-vector n '()))
  (define (included? v)
    (or (not exclude-bits) (not (bits-member? exclude-bits v))))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live
     fun live b (void)
     (lambda (pos instr before after acc)
       (define writes0 (instr-writes-bits n instr))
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
            (filter (lambda (v) (not (member v all))) (bits->ids live-after)))
          (add-clique! adj all)
          (add-bipartite! adj all live*)
          acc]
         [else
          (define ds (bits->ids writes))
          (add-clique! adj ds)
          (add-bipartite! adj ds (bits->ids live-after))
          acc]))))
  (for/list ([xs (in-vector adj)]) xs))

;; mov dst, src pairs are soft coalescing hints, never constraints.
(define (collect-move-hints fun)
  (define out
    (for/fold ([acc '()]) ([instr (in-list (core-fun-instrs fun))])
      (cond
        [(eq? (core-instr-op instr) 'mov)
         (define args (core-instr-args instr))
         (define dst (car args))
         (define src (cadr args))
         (cond
           [(and (core-operand-vreg? dst)
                 (core-operand-vreg? src)
                 (not (= (core-operand-vreg-id dst)
                         (core-operand-vreg-id src))))
            (cons (list (core-operand-vreg-id dst)
                        (core-operand-vreg-id src))
                  acc)]
           [else acc])]
        [else acc])))
  (remove-duplicates (reverse out)))

(define (interference fun live)
  (define n (live-info-nvregs live))
  (define forced-list (live-info-call-live live))
  (define forced (ids->bits n forced-list))
  (define fixed (function-fixed fun))
  (define fixed-ids (map car fixed))
  (define fixed-bits (ids->bits n fixed-ids))
  (define adj-list (build-interference-adj fun live forced))
  (define spillable
    (for/list ([v (in-range n)]
               #:unless (or (bits-member? forced v)
                            (bits-member? fixed-bits v)))
      v))
  (make-ra-problem n
                   (length allocation-registers)
                   allocation-registers
                   adj-list
                   fixed
                   '()
                   forced-list
                   spillable
                   fixed-ids
                   (interference-cost fun live)
                   (collect-move-hints fun)))
