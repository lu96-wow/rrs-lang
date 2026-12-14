#lang racket/base

;; Reference / barrier-save / move weights (Chez np-weight-references! /
;; record-call-live! / $add-move! analogue, expressed as pure s-exp data).
;;
;;   (weights
;;     (ref   ((v weight) ...))        ; index = vreg id, ascending
;;     (save  ((v weight) ...))        ; call-live occurrences, weight = 2*block-weight
;;     (moves ((v1 v2 weight) ...)))   ; sorted by weight desc, then ids
;;
;; Weights use the same loop-depth scale as interference: 4^min(depth, 5).
;; They drive spill-plan segment priority and document the cross-call cost; the
;; allocator's victim choice keeps using the existing ref-only cost for stable
;; colouring results.

(provide weights?
         make-weights
         weights-ref
         weights-save
         weights-moves
         weights-ref-of
         weights-save-of
         block-weight
         compute-weights)

(require racket/list
         racket/match
         "ir.rkt"
         "bitset.rkt"
         "schema.rkt"
         "cfg.rkt"
         "liveness.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (weights? x) (tagged? x 'weights))
(define (make-weights ref save moves)
  (list 'weights
        (list 'ref ref)
        (list 'save save)
        (list 'moves moves)))
(define (weights-ref w) (field w 'ref))
(define (weights-save w) (field w 'save))
(define (weights-moves w) (field w 'moves))

(define (weights-ref-of w v)
  (define row (assv v (weights-ref w)))
  (if row (cadr row) 0))
(define (weights-save-of w v)
  (define row (assv v (weights-save w)))
  (if row (cadr row) 0))

(define (block-weight depth)
  (expt 4 (min depth 5)))

(define (compute-weights fun live)
  (define cfg (live-info-cfg live))
  (define n (live-info-nvregs live))
  (define npos
    (for/fold ([m 0]) ([b (in-range (cfg-nblocks cfg))])
      (max m (cfg-block-end cfg b))))

  (define pos-weight (make-vector npos 0))
  (define ref (make-vector n 0))
  (define save (make-vector n 0))
  (define move-weights (make-hash))

  (for ([b (in-range (cfg-nblocks cfg))])
    (define w (block-weight (cfg-block-depth cfg b)))
    (define first (cfg-block-first cfg b))
    (define blk (list-ref (core-fun-blocks fun) b))
    (for ([instr (in-list (core-block-instrs+term blk))]
          [pos (in-naturals first)])
      (vector-set! pos-weight pos w)
      (define touched
        (bits->ids
         (bits-union (instr-reads-bits n instr)
                     (instr-writes-bits n instr))))
      (for ([v (in-list touched)])
        (vector-set! ref v (+ (vector-ref ref v) w)))
      (when (eq? (core-instr-op instr) 'mov)
        (define args (core-instr-args instr))
        (define dst (car args))
        (define src (cadr args))
        (when (and (core-operand-vreg? dst)
                   (core-operand-vreg? src)
                   (not (= (core-operand-vreg-id dst)
                           (core-operand-vreg-id src))))
          (define a (core-operand-vreg-id dst))
          (define b (core-operand-vreg-id src))
          (define key (list (min a b) (max a b)))
          (hash-set! move-weights key
                     (+ (hash-ref move-weights key 0) 2))))))

  ;; save-weight: v in a call barrier site gets 2 * block-weight(call).
  (for ([site (in-list (live-info-barrier-sites live))])
    (match-define (list pos kind vs) site)
    (when (eq? kind 'call)
      (define w (* 2 (if (and (< pos npos)) (vector-ref pos-weight pos) 1)))
      (for ([v (in-list vs)])
        (vector-set! save v (+ (vector-ref save v) w)))))

  (define ref-list
    (for/list ([v (in-range n)])
      (list v (vector-ref ref v))))
  (define save-list
    (for/list ([v (in-range n)])
      (list v (vector-ref save v))))
  (define moves
    (sort (for/list ([(key w) (in-hash move-weights)])
            (list (car key) (cadr key) w))
          (lambda (a b)
            (cond
              [(> (caddr a) (caddr b)) #t]
              [(< (caddr a) (caddr b)) #f]
              [(< (car a) (car b)) #t]
              [(> (car a) (car b)) #f]
              [(< (cadr a) (cadr b)) #t]
              [else #f]))))
  (make-weights ref-list save-list moves))
