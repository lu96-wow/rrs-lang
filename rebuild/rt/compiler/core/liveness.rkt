#lang racket/base

;; Liveness for core IR.
;;
;; Public result is explicit s-exp data:
;;
;;   (live-info
;;     (nvregs n)
;;     (live-in  (bits ... ...))          ; index = block id
;;     (live-out (bits ... ...))
;;     (call-live (vreg-id ...))          ; union of call barrier-live sets
;;     (barrier-sites ((pos kind (v ...)) ...)) ; kind = call | tailcall | asm
;;     (dead-pure (pos ...)))             ; pure ops with dead single result
;;
;; Per-instruction live-before/live-after are derived on demand by
;; `fold-block-live`; they are not stored.  The constructor has no optional
;; fields so every stage artifact is complete and printable.

(provide live-info?
         make-live-info
         live-info-nvregs
         live-info-live-in
         live-info-live-out
         live-info-call-live
         live-info-call-live-bits
         live-info-barrier-sites
         live-info-dead-pure
         barrier-sites/profile
         dead-pure-sites/profile
         live-in-bits
         live-out-bits
         liveness/profile
         block-use-def/profile
         fold-block-live/profile
         live-before-at/profile
         live-after-at/profile
         live-before-after-vectors/profile
         verify-live-info/profile)

(require racket/list
         "../common/sexp.rkt"
         racket/match
         "../common/diagnostic.rkt"
         "ir.rkt"
         "cfg.rkt"
         "bitset.rkt"
         "schema.rkt"
         "profile.rkt")


(define (live-info? x) (tagged-list? x 'live-info))
(define (make-live-info n live-in live-out call-live barrier-sites dead-pure)
  (list 'live-info
        (list 'nvregs n)
        (list 'live-in live-in)
        (list 'live-out live-out)
        (list 'call-live call-live)
        (list 'barrier-sites barrier-sites)
        (list 'dead-pure dead-pure)))
(define (live-info-nvregs i) (tagged-field i 'nvregs))
(define (live-info-live-in i) (tagged-field i 'live-in))
(define (live-info-live-out i) (tagged-field i 'live-out))
(define (live-info-call-live i) (tagged-field i 'call-live))
(define (live-info-call-live-bits i)
  (ids->bits (live-info-nvregs i) (live-info-call-live i)))
(define (live-info-barrier-sites i)
  (tagged-field i 'barrier-sites))
(define (live-info-dead-pure i)
  (tagged-field i 'dead-pure))
(define (live-in-bits i b) (list-ref (live-info-live-in i) b))
(define (live-out-bits i b) (list-ref (live-info-live-out i) b))

;; ---------------------------------------------------------------------------
;; block use/def

(define (block-use-def/profile profile fun n b)
  (define blk (core-fun-block fun b))
  (define-values (use def _seen)
    (for/fold ([use (bits-empty n)] [def (bits-empty n)] [seen (bits-empty n)])
              ([instr (in-list (core-block-instrs+term blk))])
      (define r (instr-reads-bits profile n instr))
      (define w (instr-writes-bits profile n instr))
      (values (bits-union use (bits-diff r seen))
              (bits-union def w)
              (bits-union seen w))))
  (values use def))

;; ---------------------------------------------------------------------------
;; dataflow

(define (dataflow profile fun cfg n)
  (define nblocks (cfg-nblocks cfg))
  (define-values (use-vec def-vec)
    (let ([u (make-vector nblocks)] [d (make-vector nblocks)])
      (for ([b (in-range nblocks)])
        (define-values (ub db) (block-use-def/profile profile fun n b))
        (vector-set! u b ub)
        (vector-set! d b db))
      (values u d)))
  (define in-vec (make-vector nblocks (bits-empty n)))
  (define out-vec (make-vector nblocks (bits-empty n)))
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
(define (fold-block-live/profile profile fun cfg info b seed proc)
  (define n (live-info-nvregs info))
  (define blk (core-fun-block fun b))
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
         (define r (instr-reads-bits profile n instr))
         (define w (instr-writes-bits profile n instr))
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
(define (block-at-position cfg pos)
  (for/first ([id (in-range (cfg-nblocks cfg))]
              #:when (and (>= pos (cfg-block-first cfg id))
                          (< pos (cfg-block-end cfg id))))
    id))

(define (live-at-position who profile fun cfg info pos after?)
  (define b (block-at-position cfg pos))
  (unless b
    (raise-arguments-error who "position out of range" "pos" pos))
  (fold-block-live/profile profile
   fun cfg info b #f
   (lambda (p instr before after acc)
     (if (= p pos) (if after? after before) acc))))

(define (live-before-at/profile profile fun cfg info pos)
  (live-at-position 'live-before-at profile fun cfg info pos #f))

(define (live-after-at/profile profile fun cfg info pos)
  (live-at-position 'live-after-at profile fun cfg info pos #t))

(define (live-before-after-vectors/profile profile fun cfg live)
  (define npos
    (for/fold ([m 0]) ([b (in-range (cfg-nblocks cfg))])
      (max m (cfg-block-end cfg b))))
  (define before-v (make-vector npos #f))
  (define after-v (make-vector npos #f))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live/profile profile
     fun cfg live b (void)
     (lambda (pos instr before after acc)
       (vector-set! before-v pos before)
       (vector-set! after-v pos after)
       acc)))
  (values before-v after-v npos))

;; ---------------------------------------------------------------------------
;; barrier sites / call-live
;;
;; A barrier site records the vregs that are live across an instruction whose
;; side effects/clobbers invalidate register contents.  Kinds are `call` (all
;; candidate registers are clobbered), `safepoint` (a profile-declared barrier
;; point; live value/ptr vregs must be materialized in frame slots), `tailcall`,
;; and `asm`.  The `call-live` union includes both call and safepoint sites so
;; the forced spill allocator gives safepoints the same home-slot guarantee;
;; `spill-plan` consumes per-site information for local register caching.

(define (barrier-kind profile op)
  (cond
    [(eq? op 'asm) 'asm]
    [(eq? op 'trap) 'tailcall]
    [else
     (define spec (profile-op profile op))
     (and spec (op-spec-barrier spec))]))

;; Collect barrier sites, dead-pure positions, and the call-live union in one
;; backward pass over all blocks.
(define (collect-annotations profile fun cfg info0)
  (define n (live-info-nvregs info0))
  (define-values (sites dead call-live)
    (let ([state
           (for/fold ([state (list '() '() (bits-empty n))])
                     ([b (in-range (cfg-nblocks cfg))])
      (fold-block-live/profile profile
       fun cfg info0 b state
       (lambda (pos instr before after acc)
         (match-define (list sites dead call-bits) acc)
         (define op (core-instr-op instr))
         (define kind (barrier-kind profile op))
         (define after-defs (bits-diff after (instr-writes-bits profile n instr)))
         (define sites*
           (if kind
               (cons (list pos kind (bits->ids after-defs)) sites)
               sites))
         (define call*
           (if (memq kind '(call safepoint))
               (bits-union call-bits after-defs)
               call-bits))
         (define dead*
           (cond
             [(op-pure? profile op)
              (define writes (instr-writes profile instr))
              (if (and (= (length writes) 1)
                       (not (bits-member? after (car writes))))
                  (cons pos dead)
                  dead)]
             [else dead]))
         (list sites* dead* call*))))])
      (values (car state) (cadr state) (caddr state))))
  (values (sort sites < #:key car)
          (sort (remove-duplicates dead) <)
          call-live))

(define (barrier-sites/profile profile fun cfg info0)
  (define-values (sites _dead _call) (collect-annotations profile fun cfg info0))
  sites)

(define (dead-pure-sites/profile profile fun cfg info0)
  (define-values (_sites dead _call) (collect-annotations profile fun cfg info0))
  dead)

(define (compute-call-live/profile profile fun cfg info0)
  (define-values (_sites _dead call) (collect-annotations profile fun cfg info0))
  call)

(define (liveness/profile profile fun cfg)
  (define n (core-fun-nvregs fun))
  (define-values (in-vec out-vec use-vec def-vec) (dataflow profile fun cfg n))
  (define info0 (make-live-info n
                                (for/list ([b (in-vector in-vec)]) b)
                                (for/list ([b (in-vector out-vec)]) b)
                                '() '() '()))
  (define-values (sites dead call-live)
    (collect-annotations profile fun cfg info0))
  (make-live-info n
                  (live-info-live-in info0)
                  (live-info-live-out info0)
                  (bits->ids call-live)
                  sites
                  dead))

(define (verify-live-info/profile profile fun cfg info)
  (define ds-rev '())
  (define (add! msg form)
    (set! ds-rev (cons (make-diagnostic 'liveness msg form) ds-rev)))

  (define entry (cfg-entry cfg))
  (unless (bits-empty? (live-in-bits info entry))
    (add! "entry block has live-in vregs"
          (list 'block (cfg-block-label cfg entry)
                (bits->ids (live-in-bits info entry)))))

  (for ([b (in-range (cfg-nblocks cfg))])
    (define-values (use def) (block-use-def/profile profile fun (live-info-nvregs info) b))
    (define expected
      (bits-union use (bits-diff (live-out-bits info b) def)))
    (unless (bits=? expected (live-in-bits info b))
      (add! "live-in does not match block use/def"
            (list 'block (cfg-block-label cfg b)))))

  (define-values (expected-sites expected-dead expected-call-bits)
    (collect-annotations profile fun cfg info))
  (define expected-call-live (bits->ids expected-call-bits))
  (unless (equal? expected-call-live (live-info-call-live info))
    (add! "call-live set does not match backward scan"
          (list 'expected expected-call-live
                'got (live-info-call-live info))))
  (unless (equal? expected-sites (live-info-barrier-sites info))
    (add! "barrier sites do not match backward scan"
          (list 'expected expected-sites
                'got (live-info-barrier-sites info))))
  (unless (equal? expected-dead (live-info-dead-pure info))
    (add! "dead-pure positions do not match backward scan"
          (list 'expected expected-dead
                'got (live-info-dead-pure info))))
  (reverse ds-rev))
