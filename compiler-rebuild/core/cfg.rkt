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
         cfg-block-pos-count
         cfg-successors
         cfg-term-successors)

(require racket/list
         "ir.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(define (cfg? x) (tagged? x 'cfg))
(define (make-cfg entry labels blocks rpo positions)
  (list 'cfg (list 'entry entry) (list 'labels labels)
        (list 'blocks blocks) (list 'rpo rpo) (list 'positions positions)))
(define (cfg-entry c) (cadr (assq 'entry (cdr c))))
(define (cfg-labels c) (cadr (assq 'labels (cdr c))))
(define (cfg-blocks c) (cadr (assq 'blocks (cdr c))))
(define (cfg-rpo c) (cadr (assq 'rpo (cdr c))))
(define (cfg-positions c) (cadr (assq 'positions (cdr c))))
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
    [(jump) (list (list-ref (core-instr-args t) 0))]
    [(brz brnz) (list (list-ref (core-instr-args t) 1)
                      (list-ref (core-instr-args t) 2))]
    [(ret tailcall) '()]
    [else
     (raise-arguments-error 'cfg "block does not end in a terminator"
                            "term" t)]))

(define (cfg-term-successors c t)
  (for/list ([label (in-list (term-targets t))])
    (or (cfg-label->id c label)
        (raise-arguments-error 'cfg "unknown branch target"
                               "label" label))))

(define (cfg-successors c id)
  (cfg-block-succs c id))

;; ---------------------------------------------------------------------------
;; construction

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

  (define entry-label (core-fun-entry fun))
  (define entry-id (id-of entry-label))

  ;; Raw successors by block id.
  (define succ-labels
    (for/vector ([b (in-list blocks)])
      (term-targets (core-block-term b))))
  (define succs
    (for/vector ([ls (in-vector succ-labels)])
      (sort (remove-duplicates
             (for/list ([l (in-list ls)]) (id-of l)))
            <)))

  ;; preds, reverse and canonical (ascending, no duplicates).
  (define preds
    (let ([v (make-vector n '())])
      (for ([from (in-range n)])
        (for ([to (in-list (vector-ref succs from))])
          (vector-set! v to (cons from (vector-ref v to)))))
      (for/vector ([xs (in-vector v)])
        (sort (remove-duplicates xs) <))))

  ;; reverse postorder from entry.
  (define seen (make-vector n #f))
  (define post '())
  (define (dfs v)
    (unless (vector-ref seen v)
      (vector-set! seen v #t)
      (for ([s (in-list (vector-ref succs v))]) (dfs s))
      (set! post (cons v post))))
  (dfs entry-id)
  (define rpo (reverse post))
  (unless (= (length rpo) n)
    (raise-arguments-error 'cfg "unreachable block in core function"
                           "fun" (core-fun-label fun)
                           "reachable" (length rpo)
                           "blocks" n))

  ;; natural loop depth
  (define depth (make-vector n 0))
  (define state (make-vector n 0))       ; 0 new, 1 on stack, 2 done
  (define back-edges '())
  (define (loop-dfs v)
    (vector-set! state v 1)
    (for ([s (in-list (vector-ref succs v))])
      (case (vector-ref state s)
        [(1) (set! back-edges (cons (cons v s) back-edges))]
        [(2) (void)]
        [else (loop-dfs s)]))
    (vector-set! state v 2))
  (loop-dfs entry-id)
  (for ([be (in-list (reverse back-edges))])
    (define from (car be))
    (define header (cdr be))
    (define body (make-hash))
    (hash-set! body header #t)
    (define work (if (= from header) '() (list from)))
    (let walk ()
      (unless (null? work)
        (define v (car work))
        (set! work (cdr work))
        (unless (hash-has-key? body v)
          (hash-set! body v #t)
          (for ([p (in-list (vector-ref preds v))])
            (unless (or (= p header) (hash-has-key? body p))
              (set! work (cons p work)))))))
    (for ([v (in-hash-keys body)])
      (vector-set! depth v (add1 (vector-ref depth v)))))

  ;; positions
  (define positions '())
  (define next-pos 0)
  (for ([b (in-list blocks)] [id (in-naturals)])
    (define count (length (core-block-instrs+term b)))
    (set! positions (cons (list id next-pos (+ next-pos count)) positions))
    (set! next-pos (+ next-pos count)))

  (make-cfg entry-id
            labels
            (for/list ([b (in-list blocks)] [id (in-naturals)])
              (list id (core-block-label b)
                    (vector-ref succs id)
                    (vector-ref preds id)
                    (vector-ref depth id)))
            rpo
            (reverse positions)))
