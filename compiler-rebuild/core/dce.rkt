#lang racket/base

;; Dead pure-instruction elimination.
;;
;; `liveness` marks a pure instruction dead when its single vreg result is not
;; live after it.  Removing such instructions can expose a new chain of dead
;; pure defs, so `eliminate-dead-pure` iterates to a fixed point before the
;; real liveness/weights/interference pipeline run.
;;
;; Pure ops live in `schema.rkt` (`op-pure?`): const/mov/binop/cmp/norm/lea.
;; Loads, globals, stores, copies, asm, calls and control are never removed.

(provide dead-pure?
         remove-dead-pure
         eliminate-dead-pure)

(require racket/list
         "ir.rkt"
         "cfg.rkt"
         "liveness.rkt")

(define (dead-pure? fun live)
  (pair? (live-info-dead-pure live)))

(define (remove-dead-pure fun live)
  (define dead-list (live-info-dead-pure live))
  (cond
    [(null? dead-list) fun]
    [else
     (define dead (list->set dead-list))
     (define cfg (live-info-cfg live))
     (define blocks
       (for/list ([b (in-list (core-fun-blocks fun))]
                  [id (in-naturals)])
         (define first (cfg-block-first cfg id))
         (define instrs
           (for/list ([instr (in-list (core-block-instrs b))]
                      [pos (in-naturals first)]
                      #:unless (set-member? dead pos))
             instr))
         (define term (core-block-term b))
         ;; Pure ops are never terminators, so the terminator is retained.
         (make-core-block (core-block-label b) instrs term (core-block-src b))))
     (core-fun-with-blocks fun blocks)]))

(define (eliminate-dead-pure fun)
  (let loop ([f fun] [fuel 64])
    (cond
      [(zero? fuel) f]
      [else
       (define cfg (build-cfg f))
       (define live (liveness f cfg))
       (cond
         [(null? (live-info-dead-pure live)) f]
         [else (loop (remove-dead-pure f live) (sub1 fuel))])])))

;; Small local set helper to avoid depending on racket/set for one use.
(define (list->set xs)
  (let ([h (make-hash)])
    (for ([x (in-list xs)]) (hash-set! h x #t))
    h))
(define (set-member? h x) (hash-has-key? h x))
