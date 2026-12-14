#lang racket/base

;; Liveness for core IR.
;;
;; Public result is deliberately small:
;;
;;   (live-info
;;     (cfg cfg)
;;     (nvregs n)
;;     (live-in  (bits ... ...))     ; index = block id
;;     (live-out (bits ... ...))
;;     (call-live (vreg-id ...)))
;;
;; Per-instruction live-before/live-after are not stored.  Consumers use
;; `fold-block-live`, which walks a block backwards with the same recurrence.
;; This keeps the pass boundary printable and avoids O(P) live-set tables.

(provide live-info?
         make-live-info
         live-info-cfg
         live-info-nvregs
         live-info-live-in
         live-info-live-out
         live-info-call-live
         live-info-call-live-bits
         live-in-bits
         live-out-bits
         liveness
         block-use-def
         fold-block-live
         live-before-at
         live-after-at
         verify-live-info)

(require racket/list
         "../common/diagnostic.rkt"
         "ir.rkt"
         "cfg.rkt"
         "bitset.rkt"
         "schema.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(define (live-info? x) (tagged? x 'live-info))
(define (make-live-info cfg n live-in live-out call-live)
  (list 'live-info
        (list 'cfg cfg)
        (list 'nvregs n)
        (list 'live-in live-in)
        (list 'live-out live-out)
        (list 'call-live call-live)))
(define (field x key) (cadr (assq key (cdr x))))
(define (live-info-cfg i) (field i 'cfg))
(define (live-info-nvregs i) (field i 'nvregs))
(define (live-info-live-in i) (field i 'live-in))
(define (live-info-live-out i) (field i 'live-out))
(define (live-info-call-live i) (field i 'call-live))
(define (live-info-call-live-bits i)
  (ids->bits (live-info-nvregs i) (live-info-call-live i)))
(define (live-in-bits i b) (list-ref (live-info-live-in i) b))
(define (live-out-bits i b) (list-ref (live-info-live-out i) b))

;; ---------------------------------------------------------------------------
;; block use/def

(define (block-use-def fun n b)
  (define blk (list-ref (core-fun-blocks fun) b))
  (define-values (use def _seen)
    (for/fold ([use (bits-empty n)] [def (bits-empty n)] [seen (bits-empty n)])
              ([instr (in-list (core-block-instrs+term blk))])
      (define r (instr-reads-bits n instr))
      (define w (instr-writes-bits n instr))
      (values (bits-union use (bits-diff r seen))
              (bits-union def w)
              (bits-union seen w))))
  (values use def))

;; ---------------------------------------------------------------------------
;; dataflow

(define (dataflow fun cfg n)
  (define B (cfg-nblocks cfg))
  (define-values (use-vec def-vec)
    (let ([u (make-vector B)] [d (make-vector B)])
      (for ([b (in-range B)])
        (define-values (ub db) (block-use-def fun n b))
        (vector-set! u b ub)
        (vector-set! d b db))
      (values u d)))
  (define in-vec (make-vector B (bits-empty n)))
  (define out-vec (make-vector B (bits-empty n)))
  (define (succ-union b)
    (for/fold ([acc (bits-empty n)]) ([s (in-list (cfg-block-succs cfg b))])
      (bits-union acc (vector-ref in-vec s))))
  (define (enqueue work preds)
    (remove-duplicates (append preds work)))
  (let loop ([work (reverse (cfg-rpo cfg))])
    (cond
      [(null? work) (values in-vec out-vec use-vec def-vec)]
      [else
       (define b (car work))
       (define out* (succ-union b))
       (define in* (bits-union (vector-ref use-vec b)
                               (bits-diff out* (vector-ref def-vec b))))
       (define changed? (not (bits=? in* (vector-ref in-vec b))))
       (vector-set! out-vec b out*)
       (vector-set! in-vec b in*)
       (loop (if changed?
                 (enqueue (cdr work) (cfg-block-preds cfg b))
                 (cdr work)))])))

;; ---------------------------------------------------------------------------
;; backward fold

;; proc : pos instr before after acc -> acc
;; The fold visits instructions from the end of the block to the beginning.
(define (fold-block-live fun info b seed proc)
  (define cfg (live-info-cfg info))
  (define n (live-info-nvregs info))
  (define blk (list-ref (core-fun-blocks fun) b))
  (define instrs (core-block-instrs+term blk))
  (define first (cfg-block-first cfg b))
  (define end (cfg-block-end cfg b))
  (unless (= (length instrs) (- end first))
    (raise-arguments-error 'fold-block-live
                           "block position count mismatch"
                           "block" b
                           "instrs" (length instrs)
                           "positions" (- end first)))
  (define-values (result live)
    (let loop ([rev (reverse instrs)] [pos (sub1 end)]
               [live (live-out-bits info b)] [acc seed])
      (cond
        [(null? rev) (values acc live)]
        [else
         (define instr (car rev))
         (define after live)
         (define r (instr-reads-bits n instr))
         (define w (instr-writes-bits n instr))
         (define before (bits-union r (bits-diff after w)))
         (loop (cdr rev) (sub1 pos) before
               (proc pos instr before after acc))])))
  (unless (bits=? live (live-in-bits info b))
    (raise-arguments-error 'fold-block-live
                           "backward fold did not reach live-in"
                           "block" b
                           "expect" (bits->ids (live-in-bits info b))
                           "got" (bits->ids live)))
  result)

;; Convenience views for tests/diagnostics.  They are O(block size); the hot
;; paths use `fold-block-live` directly.
(define (live-before-at fun info pos)
  (define cfg (live-info-cfg info))
  (define b (for/first ([id (in-range (cfg-nblocks cfg))]
                        #:when (and (>= pos (cfg-block-first cfg id))
                                    (< pos (cfg-block-end cfg id))))
            id))
  (unless b (raise-arguments-error 'live-before-at "position out of range" "pos" pos))
  (fold-block-live
   fun info b #f
   (lambda (p instr before after acc)
     (if (= p pos) before acc))))

(define (live-after-at fun info pos)
  (define cfg (live-info-cfg info))
  (define b (for/first ([id (in-range (cfg-nblocks cfg))]
                        #:when (and (>= pos (cfg-block-first cfg id))
                                    (< pos (cfg-block-end cfg id))))
            id))
  (unless b (raise-arguments-error 'live-after-at "position out of range" "pos" pos))
  (fold-block-live
   fun info b #f
   (lambda (p instr before after acc)
     (if (= p pos) after acc))))

;; ---------------------------------------------------------------------------
;; call-live

(define (compute-call-live fun info0)
  (define n (live-info-nvregs info0))
  (define cfg (live-info-cfg info0))
  (for/fold ([acc (bits-empty n)]) ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live
     fun info0 b acc
     (lambda (pos instr before after acc)
       (if (eq? (core-instr-op instr) 'call)
           (bits-union acc (bits-diff after (instr-writes-bits n instr)))
           acc)))))

(define (liveness fun cfg)
  (define n (core-fun-nvregs fun))
  (define-values (in-vec out-vec use-vec def-vec) (dataflow fun cfg n))
  (define info0 (make-live-info cfg n
                                (for/list ([b (in-vector in-vec)]) b)
                                (for/list ([b (in-vector out-vec)]) b)
                                '()))
  (define call-live-bits (compute-call-live fun info0))
  (make-live-info cfg n
                  (live-info-live-in info0)
                  (live-info-live-out info0)
                  (bits->ids call-live-bits)))

(define (verify-live-info fun info)
  (define ds '())
  (define cfg (live-info-cfg info))
  (define entry (cfg-entry cfg))
  (unless (bits-empty? (live-in-bits info entry))
    (set! ds (cons (make-diagnostic
                    'liveness
                    "entry block has live-in vregs"
                    (list 'block (cfg-block-label cfg entry)
                          (bits->ids (live-in-bits info entry))))
                   ds)))
  (for ([b (in-range (cfg-nblocks cfg))])
    (define-values (use def) (block-use-def fun (live-info-nvregs info) b))
    (define expected
      (bits-union use (bits-diff (live-out-bits info b) def)))
    (unless (bits=? expected (live-in-bits info b))
      (set! ds (cons (make-diagnostic
                      'liveness
                      "live-in does not match block use/def"
                      (list 'block (cfg-block-label cfg b)))
                     ds))))
  (define expected-call-live
    (bits->ids (compute-call-live fun info)))
  (unless (equal? expected-call-live (live-info-call-live info))
    (set! ds (cons (make-diagnostic
                    'liveness
                    "call-live set does not match backward scan"
                    (list 'expected expected-call-live
                          'got (live-info-call-live info)))
                   ds)))
  (reverse ds))
