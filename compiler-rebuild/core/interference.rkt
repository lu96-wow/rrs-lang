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
                         forced spillable unspillable cost)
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
        (list 'cost cost)))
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

(define (interference fun live)
  (define n (live-info-nvregs live))
  (define cfg (live-info-cfg live))
  (define forced-list (live-info-call-live live))
  (define forced (ids->bits n forced-list))
  (define adj (make-vector n '()))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live
     fun live b (void)
     (lambda (pos instr before after acc)
       (define d (bits-diff (instr-writes-bits n instr) forced))
       (define l (bits-diff after forced))
       (define ds (bits->ids d))
       (add-clique! adj ds)
       (add-bipartite! adj ds (bits->ids l))
       acc)))
  (define adj-list (for/list ([xs (in-vector adj)]) xs))
  (define spillable
    (for/list ([v (in-range n)] #:unless (bits-member? forced v)) v))
  (make-ra-problem n
                   (length allocation-registers)
                   allocation-registers
                   adj-list
                   '()
                   '()
                   forced-list
                   spillable
                   '()
                   (interference-cost fun live)))
