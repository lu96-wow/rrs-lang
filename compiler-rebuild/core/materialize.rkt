#lang racket/base

;; Materialize: final core IR with no vregs.
;;
;; Every block is walked backwards with the liveness recurrence.  For each
;; instruction, operand roles decide whether a spilled vreg becomes a load to
;; scratch, a store from scratch, or a direct slot operand.  Inserted load/store
;; instructions always use physical registers, never new vregs.

(provide materialize-fun
         materialize
         final-fun-no-vregs?)

(require racket/list
         "ir.rkt"
         "bitset.rkt"
         "schema.rkt"
         "liveness.rkt"
         "allocate.rkt"
         "spill.rkt"
         "registers.rkt")

(define (vector-set-default! v i x)
  (when (< i (vector-length v))
    (vector-set! v i x)))

(define (make-lookup n alist value-key)
  (define v (make-vector n #f))
  (for ([entry (in-list alist)])
    (vector-set-default! v (car entry) (value-key entry)))
  v)

(define (spilled-bits allocation n)
  (ids->bits n (allocation-spilled allocation)))

(define (initial-busy instr colors before after)
  (define busy (instr-literal-pregs instr))
  (for ([x (in-list (append (bits->ids before) (bits->ids after)))])
    (define c (vector-ref colors x))
    (when c (set! busy (cons c busy))))
  busy)

(define (choose-scratch busy)
  (define s (findf (lambda (r) (not (memq r busy))) spill-scratch-registers))
  (unless s
    (raise-arguments-error 'materialize
                           "no spill scratch left for instruction"
                           "busy" busy))
  s)

(define (slot-of! spill-slot v)
  (or (vector-ref spill-slot v)
      (raise-arguments-error 'materialize
                             "spilled vreg has no spill slot"
                             "vreg" v)))

(define (type-of! types v)
  (or (vector-ref types v)
      (raise-arguments-error 'materialize "vreg has no type" "vreg" v)))

;; Rewrite one instruction.  Returns (pre ... instr' post ...).
(define (rewrite-instr instr colors types spilled spill-slot n before after)
  (define op (core-instr-op instr))
  (define src (core-instr-src instr))
  (define args (core-instr-args instr))
  (define nargs (length args))
  (define busy0 (initial-busy instr colors before after))
  (define-values (new-args pres posts busy)
    (for/fold ([args* '()] [pre '()] [post '()] [busy busy0])
              ([arg (in-list args)] [pos (in-naturals)])
      (define role (instr-role op pos nargs))
      (define-values (arg* pre* post* busy*)
        (rewrite-arg op src arg role colors types spilled spill-slot n busy))
      (values (append args* (list arg*))
              (append pre pre*)
              (append post post*)
              busy*)))
  (append pres
          (list (cons op (cons src new-args)))
          posts))

(define (rewrite-arg op src arg role colors types spilled spill-slot n busy)
  (define (spilled-vreg? id) (bits-member? spilled id))
  (cond
    [(not (core-operand-vreg? arg))
     (values arg '() '() busy)]
    [else
     (define v (core-operand-vreg-id arg))
     (define spilled? (spilled-vreg? v))
     (define color (vector-ref colors v))
     (case role
       [(dst)
        (cond
          [spilled?
           (define scratch (choose-scratch busy))
           (define ty (type-of! types v))
           (define sl (slot-of! spill-slot v))
           (values (core-p scratch)
                   '()
                   (list (core-instr 'store src ty (core-s sl) (core-i 0)
                                     (core-p scratch)))
                   (cons scratch busy))]
          [color (values (core-p color) '() '() busy)]
          [else (raise-arguments-error 'materialize
                                       "dst vreg has no colour"
                                       "vreg" v)])]
       [(dst-mem)
        (cond
          [spilled?
           (define sl (slot-of! spill-slot v))
           (values (core-s sl) '() '() busy)]
          [color (values (core-p color) '() '() busy)]
          [else (raise-arguments-error 'materialize
                                       "dst-mem vreg has no colour"
                                       "vreg" v)])]
       [(value addr)
        (cond
          [spilled?
           (define scratch (choose-scratch busy))
           (define ty (type-of! types v))
           (define sl (slot-of! spill-slot v))
           (values (core-p scratch)
                   (list (core-instr 'load src ty (core-p scratch)
                                     (core-s sl) (core-i 0)))
                   '()
                   (cons scratch busy))]
          [color (values (core-p color) '() '() busy)]
          [else (raise-arguments-error 'materialize
                                       "value vreg has no colour"
                                       "vreg" v)])]
       [(mem-value)
        (cond
          [spilled?
           (define sl (slot-of! spill-slot v))
           (values (core-s sl) '() '() busy)]
          [color (values (core-p color) '() '() busy)]
          [else (raise-arguments-error 'materialize
                                       "mem-value vreg has no colour"
                                       "vreg" v)])]
       [else
        ;; A vreg in a non-vreg position is a schema/IR error.
        (raise-arguments-error 'materialize
                               "vreg operand in non-value role"
                               "op" op "role" role "arg" arg)])]))

(define (rewrite-block fun live colors types spilled spill-slot n b)
  (define blk (list-ref (core-fun-blocks fun) b))
  (define chunks
    (fold-block-live
     fun live b '()
     (lambda (pos instr before after acc)
       (cons (rewrite-instr instr colors types spilled spill-slot n
                            before after)
             acc))))
  (define all (append* chunks))
  (unless (pair? all)
    (raise-arguments-error 'materialize "empty block" "block" b))
  (define term (last all))
  (define instrs (drop-right all 1))
  (make-core-block (core-block-label blk) instrs term (core-block-src blk)))

(define (materialize-fun fun live allocation spill-map)
  (define n (core-fun-nvregs fun))
  (define colors (make-lookup n (allocation-colors allocation) cadr))
  (define types
    (let ([v (make-vector n #f)])
      (for ([vr (in-list (core-fun-vregs fun))])
        (vector-set! v (core-vreg-id vr) (core-vreg-type vr)))
      v))
  (define spilled (spilled-bits allocation n))
  (define spill-slot
    (let ([v (make-vector n #f)])
      (for ([entry (in-list (spill-map-slots spill-map))])
        (vector-set! v (car entry) (core-slot-id (cadr entry))))
      v))
  (define blocks
    (for/list ([b (in-range (length (core-fun-blocks fun)))])
      (rewrite-block fun live colors types spilled spill-slot n b)))
  (define with-slots (append-spill-slots fun spill-map))
  (core-fun-with-blocks (core-fun-with-vregs with-slots '()) blocks))

(define (materialize fun live allocation spill-map)
  (materialize-fun fun live allocation spill-map))

(define (final-fun-no-vregs? fun)
  (and (null? (core-fun-vregs fun))
       (for/and ([instr (in-list (core-fun-instrs fun))])
         (for/and ([arg (in-list (core-instr-args instr))])
           (not (core-operand-vreg? arg))))))
