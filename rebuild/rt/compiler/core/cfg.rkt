#lang racket/base

;; CFG derived from a core function.
;;
;; Block ids are dense and follow the core block layout order:
;;
;;   (cfg
;;     (entry id)
;;     (labels ((label id) ...))
;;     (blocks ((id label succs preds depth) ...))
;;     (rpo (id ...))
;;     (positions ((id first end) ...)))   ; end exclusive
;;
;; The CFG is read-only.  It never rewrites core IR.

(provide cfg?
         build-cfg
         make-cfg
         cfg-entry
         cfg-labels
         cfg-blocks
         cfg-rpo
         cfg-positions
         cfg-nblocks
         cfg-label->id
         cfg-block
         cfg-block-label
         cfg-block-succs
         cfg-block-preds
         cfg-block-depth
         cfg-block-first
         cfg-block-end
         cfg-block-pos-count)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "schema.rkt")


(define (cfg? x) (tagged-list? x 'cfg))
(define (make-cfg entry labels blocks rpo positions)
  (list 'cfg (list 'entry entry) (list 'labels labels)
        (list 'blocks blocks) (list 'rpo rpo) (list 'positions positions)))
(define (cfg-entry c) (tagged-field c 'entry))
(define (cfg-labels c) (tagged-field c 'labels))
(define (cfg-blocks c) (tagged-field c 'blocks))
(define (cfg-rpo c) (tagged-field c 'rpo))
(define (cfg-positions c) (tagged-field c 'positions))
(define (cfg-nblocks c) (length (cfg-blocks c)))

(define (cfg-label->id c label)
  (define p (assoc label (cfg-labels c)))
  (and p (cadr p)))

(define (cfg-block c id) (list-ref (cfg-blocks c) id))
(define (cfg-block-label c id) (list-ref (cfg-block c id) 1))
(define (cfg-block-succs c id) (list-ref (cfg-block c id) 2))
(define (cfg-block-preds c id) (list-ref (cfg-block c id) 3))
(define (cfg-block-depth c id) (list-ref (cfg-block c id) 4))
(define (cfg-block-first c id) (list-ref (list-ref (cfg-positions c) id) 1))
(define (cfg-block-end c id) (list-ref (list-ref (cfg-positions c) id) 2))
(define (cfg-block-pos-count c id) (- (cfg-block-end c id) (cfg-block-first c id)))

;; ---------------------------------------------------------------------------
;; successors

(define (term-targets t)
  (case (core-instr-op t)
    [(jump) (list (instr-arg t 0))]
    [(brz brnz) (list (instr-arg t 1) (instr-arg t 2))]
    [(ret tailcall tailcall-ptr tailcall-app tailcall-app-list trap) '()]
    [else
     (raise-arguments-error 'cfg "block does not end in a terminator"
                            "term" t)]))

;; ---------------------------------------------------------------------------
;; construction

(define (successors-by-id blocks id-of)
  (for/vector ([b (in-list blocks)])
    (define labels (term-targets (core-block-term b)))
    (sort (remove-duplicates (for/list ([l (in-list labels)]) (id-of l)))
          <)))

(define (predecessors-by-id succs n)
  (define preds-rev (make-vector n '()))
  (for ([from (in-range n)])
    (for ([to (in-list (vector-ref succs from))])
      (vector-set! preds-rev to
                   (cons from (vector-ref preds-rev to)))))
  (for/vector ([xs (in-vector preds-rev)])
    (sort (remove-duplicates xs) <)))

;; reverse postorder from entry
(define (compute-rpo entry-id succs n fun)
  (define seen (make-vector n #f))
  (define post-rev '())
  (define (dfs v)
    (unless (vector-ref seen v)
      (vector-set! seen v #t)
      (for ([s (in-list (vector-ref succs v))])
        (dfs s))
      (set! post-rev (cons v post-rev))))
  (dfs entry-id)
  (define rpo (reverse post-rev))
  (unless (= (length rpo) n)
    (raise-arguments-error 'cfg "unreachable block in core function"
                           "fun" (core-fun-label fun)
                           "reachable" (length rpo)
                           "blocks" n))
  rpo)

;; natural loop depth (0 new, 1 on stack, 2 done)
(define (compute-loop-depths entry-id succs preds n)
  (define depth (make-vector n 0))
  (define state (make-vector n 0))
  (define back-edges-rev '())
  (define (loop-dfs v)
    (vector-set! state v 1)
    (for ([s (in-list (vector-ref succs v))])
      (case (vector-ref state s)
        [(1) (set! back-edges-rev (cons (cons v s) back-edges-rev))]
        [(2) (void)]
        [else (loop-dfs s)]))
    (vector-set! state v 2))
  (loop-dfs entry-id)
  ;; Multiple back edges to the same header belong to one loop; their natural
  ;; loop bodies are unioned and the depth is incremented once per header, not
  ;; once per back edge.
  (define back-edges (reverse back-edges-rev))
  (define headers (remove-duplicates (map cdr back-edges)))
  (for ([header (in-list headers)])
    (define froms (for/list ([be (in-list back-edges)]
                             #:when (= (cdr be) header))
                    (car be)))
    (define body (make-hash))
    (hash-set! body header #t)
    (define work (filter (lambda (v) (not (= v header))) froms))
    (let walk ()
      (unless (null? work)
        (define v (car work))
        (set! work (cdr work))
        (unless (hash-has-key? body v)
          (hash-set! body v #t)
          (for ([p (in-list (vector-ref preds v))])
            (unless (or (= p header) (hash-has-key? body p))
              (set! work (cons p work))))
          (walk))))
    (for ([v (in-hash-keys body)])
      (vector-set! depth v (add1 (vector-ref depth v)))))
  depth)

(define (block-positions blocks)
  (define-values (positions-rev _next-pos)
    (for/fold ([ps '()] [next-pos 0])
              ([b (in-list blocks)] [id (in-naturals)])
      (define count (length (core-block-instrs+term b)))
      (values (cons (list id next-pos (+ next-pos count)) ps)
              (+ next-pos count))))
  (reverse positions-rev))

(define (build-cfg fun)
  (define blocks (core-fun-blocks fun))
  (define n (length blocks))
  (define labels
    (for/list ([b (in-list blocks)] [id (in-naturals)])
      (list (core-block-label b) id)))
  (define label->id (make-hash))
  (for ([p (in-list labels)])
    (hash-set! label->id (car p) (cadr p)))
  (define (id-of label)
    (or (hash-ref label->id label #f)
        (raise-arguments-error 'cfg "unknown block label" "label" label)))

  (define entry-id (id-of (core-fun-entry fun)))
  (define succs (successors-by-id blocks id-of))
  (define preds (predecessors-by-id succs n))
  (define rpo (compute-rpo entry-id succs n fun))
  (define depth (compute-loop-depths entry-id succs preds n))
  (define positions (block-positions blocks))

  (make-cfg entry-id
            labels
            (for/list ([b (in-list blocks)] [id (in-naturals)])
              (list id (core-block-label b)
                    (vector-ref succs id)
                    (vector-ref preds id)
                    (vector-ref depth id)))
            rpo
            positions))
