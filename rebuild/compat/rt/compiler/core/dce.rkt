#lang racket/base

;; Dead pure-instruction elimination (profile-driven).

(provide remove-dead-pure/profile
         eliminate-dead-pure/profile)

(require racket/list
         "ir.rkt"
         "cfg.rkt"
         "liveness.rkt")

(define (remove-dead-pure/profile profile fun cfg live)
  (define dead-list (live-info-dead-pure live))
  (cond
    [(null? dead-list) fun]
    [else
     (define dead (for/hash ([pos (in-list dead-list)]) (values pos #t)))
     (define blocks
       (for/list ([b (in-list (core-fun-blocks fun))]
                  [id (in-naturals)])
         (define first (cfg-block-first cfg id))
         (define instrs
           (for/list ([instr (in-list (core-block-instrs b))]
                      [pos (in-naturals first)]
                      #:unless (hash-has-key? dead pos))
             instr))
         (define term (core-block-term b))
         (make-core-block (core-block-label b) instrs term (core-block-src b))))
     (core-fun-with-blocks fun blocks)]))

(define (eliminate-dead-pure/profile profile fun)
  (let loop ([f fun])
    (define cfg (build-cfg f))
    (define live (liveness/profile profile f cfg))
    (cond
      [(null? (live-info-dead-pure live)) f]
      [else (loop (remove-dead-pure/profile profile f cfg live))])))
