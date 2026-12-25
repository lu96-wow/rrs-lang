#lang racket/base

;; Scheme LIR block-level CFG liveness with integer bitsets and per-item live
;; boundaries (S2).  Only vregs participate in liveness; frame slots/globals/
;; memory are represented by effects in analyzer.rkt.  Entry live-in is empty
;; because lowering emits explicit sl-param definitions in the entry block.

(provide
 (struct-out liveness-result)
 analyze-liveness
 liveness-block-label
 liveness-block-index
 liveness-block-live-in
 liveness-block-live-out
 liveness-item-count
 liveness-term-index
 liveness-item-live-in
 liveness-item-live-out
 liveness-item-info
 liveness-successors
 liveness-predecessors
 liveness-rpo
 liveness-entry-live-in
 safepoint-live-vregs
 liveness-site-live-vregs

 ;; integer bitset helpers (reused by regalloc/assign/optimize/tests)
 bitset-empty?
 bitset-from-ids
 bitset-from-range
 bitset-member?
 bitset-members
 bitset-count
 bitset-union
 bitset-intersect
 bitset-diff
 bitset-union-all)

(require racket/list
         "lir.rkt"
         "analyzer.rkt")

(struct liveness-result
  (function
   block-index
   successors
   predecessors
   block-use
   block-def
   block-live-in
   block-live-out
   item-count
   item-live-in
   item-live-out
   item-info
   rpo)
  #:transparent)

;; ---------------------------------------------------------------------------
;; integer bitsets (bit i = vreg i)

(define (bitset-empty? b) (zero? b))

(define (bitset-from-ids ids)
  (for/fold ([b 0]) ([id (in-list ids)])
    (unless (and (exact-nonnegative-integer? id))
      (error 'scheme-liveness "invalid vreg id: ~s" id))
    (bitwise-ior b (arithmetic-shift 1 id))))

(define (bitset-member? b id)
  (and (>= id 0)
       (not (zero? (bitwise-and b (arithmetic-shift 1 id))))))

(define (bitset-from-range n)
  (if (<= n 0) 0 (sub1 (arithmetic-shift 1 n))))

(define (bitset-members b)
  (define max-id (integer-length b))
  (for/list ([id (in-range max-id)]
             #:when (bitset-member? b id))
    id))

(define (bitset-count b)
  (let loop ([x b] [n 0])
    (if (zero? x)
        n
        (loop (bitwise-and x (sub1 x)) (add1 n)))))

(define (bitset-union a b) (bitwise-ior a b))
(define (bitset-intersect a b) (bitwise-and a b))
(define (bitset-diff a b) (bitwise-and a (bitwise-not b)))

(define (bitset-union-all bs)
  (for/fold ([acc 0]) ([b (in-list bs)])
    (bitwise-ior acc b)))

;; ---------------------------------------------------------------------------
;; CFG construction

(define (check-function-shape! fn)
  (define nvregs (sl-function-nvregs fn))
  (unless (and (exact-nonnegative-integer? nvregs) (>= nvregs 0))
    (error 'scheme-liveness "function ~a has invalid nvregs ~s"
           (sl-function-id fn) nvregs))
  (define blocks (sl-function-blocks fn))
  (when (zero? (vector-length blocks))
    (error 'scheme-liveness "function ~a has no blocks" (sl-function-id fn)))
  (define seen (make-hash))
  (for ([b (in-vector blocks)] [i (in-naturals)])
    (define label (sl-block-label b))
    (when (hash-has-key? seen label)
      (error 'scheme-liveness "function ~a has duplicate block label ~a"
             (sl-function-id fn) label))
    (hash-set! seen label i)
    (unless (sl-terminator? (sl-block-term b))
      (error 'scheme-liveness "block ~a does not end in a terminator" label))
    (for ([inst (in-vector (sl-block-instrs b))])
      (unless (sl-instruction? inst)
        (error 'scheme-liveness "block ~a contains non-instruction ~s" label inst))))
  seen)

(define (validate-info-vregs! info nvregs who)
  (define (check-id v what)
    (unless (and (exact-nonnegative-integer? v) (< v nvregs))
      (error 'scheme-liveness "~a ~a out-of-range vreg ~a" who what v)))
  (for ([v (in-list (sl-info-uses info))]) (check-id v "uses"))
  (for ([v (in-list (sl-info-defs info))]) (check-id v "defines"))
  (for ([v (in-list (sl-info-all-vregs info))]) (check-id v "mentions")))

(define (build-cfg fn block-index)
  (define blocks (sl-function-blocks fn))
  (define n (vector-length blocks))
  (define succs (make-vector n '()))
  (define preds-rev (make-vector n '()))
  (for ([b (in-vector blocks)] [i (in-naturals)])
    (define labels (sl-term-succ-labels (sl-block-term b)))
    (define ids
      (remove-duplicates
       (for/list ([l (in-list labels)])
         (hash-ref block-index l
                   (lambda ()
                     (error 'liveness
                            "function ~a targets unknown block label ~a"
                            (sl-function-id fn) l))))))
    (vector-set! succs i ids)
    (for ([s (in-list ids)])
      (vector-set! preds-rev s (cons i (vector-ref preds-rev s)))))
  (define preds
    (for/vector ([ps (in-vector preds-rev)])
      (sort (remove-duplicates ps) <)))
  (values succs preds))

(define (compute-rpo succs)
  (define n (vector-length succs))
  (define visited (make-vector n #f))
  (define rpo-reachable '())
  (define (dfs i)
    (unless (vector-ref visited i)
      (vector-set! visited i #t)
      (for ([s (in-list (vector-ref succs i))])
        (dfs s))
      ;; Consing on finish yields reverse postorder (entry first).
      (set! rpo-reachable (cons i rpo-reachable))))
  (dfs 0)
  ;; Keep unreachable blocks in deterministic original order after reachable
  ;; blocks so diagnostic/test iteration is stable.
  (define unreachable
    (for/list ([i (in-range n)] #:unless (vector-ref visited i)) i))
  (list->vector (append rpo-reachable unreachable)))

;; ---------------------------------------------------------------------------
;; liveness fixpoint

(define (compute-block-use-def fn)
  (define blocks (sl-function-blocks fn))
  (define nvregs (sl-function-nvregs fn))
  (define n (vector-length blocks))
  (define uses (make-vector n 0))
  (define defs (make-vector n 0))
  (define all-info (make-vector n #f))
  (define item-counts (make-vector n 0))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (sl-block-instrs b))
    (define term (sl-block-term b))
    (define m (vector-length instrs))
    (vector-set! item-counts bi m)
    (define item-infos (make-vector (add1 m) #f))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (define info (analyze-sl-instr inst))
      (validate-info-vregs! info nvregs
                            (format "instruction in block ~a" (sl-block-label b)))
      (vector-set! item-infos ii info))
    (define term-info (analyze-sl-term term))
    (validate-info-vregs! term-info nvregs
                          (format "terminator in block ~a" (sl-block-label b)))
    (vector-set! item-infos m term-info)
    (vector-set! all-info bi item-infos)
    (define use 0)
    (define def 0)
    (for ([info (in-vector item-infos)])
      (define ub (bitset-from-ids (sl-info-uses info)))
      (define db (bitset-from-ids (sl-info-defs info)))
      (set! use (bitwise-ior use (bitset-diff ub def)))
      (set! def (bitwise-ior def db)))
    (vector-set! uses bi use)
    (vector-set! defs bi def))
  (values uses defs all-info item-counts))

(define (compute-fixpoint n succs uses defs rpo)
  (define live-in (make-vector n 0))
  (define live-out (make-vector n 0))
  ;; Backward dataflow: visit successors before predecessors by walking reverse
  ;; postorder instead of relying on physical block layout order.
  (define order (reverse (vector->list rpo)))
  (let loop ()
    (define changed? #f)
    (for ([bi (in-list order)])
      (define out
        (for/fold ([acc 0]) ([s (in-list (vector-ref succs bi))])
          (bitwise-ior acc (vector-ref live-in s))))
      (define in
        (bitwise-ior (vector-ref uses bi)
                     (bitset-diff out (vector-ref defs bi))))
      (unless (= out (vector-ref live-out bi))
        (vector-set! live-out bi out)
        (set! changed? #t))
      (unless (= in (vector-ref live-in bi))
        (vector-set! live-in bi in)
        (set! changed? #t)))
    (when changed? (loop)))
  (values live-in live-out))

(define (compute-item-boundaries fn all-info item-counts block-live-out)
  (define blocks (sl-function-blocks fn))
  (define n (vector-length blocks))
  (define ins (make-vector n #f))
  (define outs (make-vector n #f))
  (for ([bi (in-range n)])
    (define m (vector-ref item-counts bi))
    (define item-infos (vector-ref all-info bi))
    (define live-in (make-vector (add1 m) 0))
    (define live-out (make-vector (add1 m) 0))
    (define live (vector-ref block-live-out bi))
    (for ([j (in-range m -1 -1)])
      (define info (vector-ref item-infos j))
      (define ub (bitset-from-ids (sl-info-uses info)))
      (define db (bitset-from-ids (sl-info-defs info)))
      (vector-set! live-out j live)
      (define in (bitwise-ior ub (bitset-diff live db)))
      (vector-set! live-in j in)
      (set! live in))
    (vector-set! ins bi live-in)
    (vector-set! outs bi live-out))
  (values ins outs))

(define (analyze-liveness fn)
  (unless (sl-function? fn)
    (error 'scheme-liveness "expected sl-function, got ~s" fn))
  (define block-index (check-function-shape! fn))
  (define-values (succs preds) (build-cfg fn block-index))
  (define rpo (compute-rpo succs))
  (define-values (block-use block-def all-info item-counts)
    (compute-block-use-def fn))
  (define n (vector-length (sl-function-blocks fn)))
  (define-values (block-live-in block-live-out)
    (compute-fixpoint n succs block-use block-def rpo))
  (define-values (item-live-in item-live-out)
    (compute-item-boundaries fn all-info item-counts block-live-out))
  (liveness-result fn
                   block-index
                   succs
                   preds
                   block-use
                   block-def
                   block-live-in
                   block-live-out
                   item-counts
                   item-live-in
                   item-live-out
                   all-info
                   rpo))

;; ---------------------------------------------------------------------------
;; public queries

(define (liveness-block-label result block-idx)
  (sl-block-label
   (vector-ref (sl-function-blocks (liveness-result-function result)) block-idx)))

(define (liveness-block-index result label)
  (hash-ref (liveness-result-block-index result) label
            (lambda () (error 'scheme-liveness "unknown block label ~a" label))))

(define (liveness-block-live-in result block-idx)
  (vector-ref (liveness-result-block-live-in result) block-idx))

(define (liveness-block-live-out result block-idx)
  (vector-ref (liveness-result-block-live-out result) block-idx))

(define (liveness-item-count result block-idx)
  (vector-ref (liveness-result-item-count result) block-idx))

(define (liveness-term-index result block-idx)
  (vector-ref (liveness-result-item-count result) block-idx))

(define (liveness-item-live-in result block-idx item-idx)
  (vector-ref (vector-ref (liveness-result-item-live-in result) block-idx)
              item-idx))

(define (liveness-item-live-out result block-idx item-idx)
  (vector-ref (vector-ref (liveness-result-item-live-out result) block-idx)
              item-idx))

(define (liveness-item-info result block-idx item-idx)
  (vector-ref (vector-ref (liveness-result-item-info result) block-idx)
              item-idx))

(define (liveness-successors result block-idx)
  (vector-ref (liveness-result-successors result) block-idx))

(define (liveness-predecessors result block-idx)
  (vector-ref (liveness-result-predecessors result) block-idx))

(define (liveness-rpo result)
  (liveness-result-rpo result))

(define (liveness-entry-live-in result)
  (liveness-block-live-in result 0))

;; Explicit safepoint live-vreg contract (design/scheme-gc.md §3.2/§7.3):
;;   - call sites keep values live after the call, excluding the call's own
;;     defs (the return value is written by the caller after return);
;;   - alloc slow-stub sites additionally keep their source operands, because
;;     header/field initialization reads them after the GC helper returns.
(define (safepoint-live-vregs info live-out)
  (unless (and (sl-info? info) (sl-info-safepoint? info))
    (error 'scheme-liveness "safepoint-live-vregs expects safepoint sl-info"))
  (define live-bits (bitset-diff live-out (bitset-from-ids (sl-info-defs info))))
  (define live
    (if (or (sl-info-alloc? info) (sl-info-capture? info))
        (bitset-union live-bits (bitset-from-ids (sl-info-uses info)))
        live-bits))
  (bitset-members live))

(define (liveness-site-live-vregs result block-idx item-idx)
  (define info (liveness-item-info result block-idx item-idx))
  (define live-out (liveness-item-live-out result block-idx item-idx))
  (safepoint-live-vregs info live-out))
