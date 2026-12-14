#lang racket/base

;; Register allocation: ra-problem -> allocation.
;;
;; Chaitin-style simplify/select on integer vreg ids.  The allocator does not
;; know core IR, liveness, slots, or types.  Forced (call-live) nodes have
;; already been removed from the graph by `interference`.

(provide allocation?
         make-allocation
         allocation-colors
         allocation-spilled
         allocation-forced
         allocation-stats
         allocate)

(require racket/list
         racket/vector
         "../common/diagnostic.rkt"
         "ir.rkt"
         "bitset.rkt"
         "interference.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (allocation? x) (tagged? x 'allocation))
(define (make-allocation colors spilled forced stats)
  (list 'allocation
        (list 'colors colors)
        (list 'spilled spilled)
        (list 'forced forced)
        (list 'stats stats)))
(define (allocation-colors a) (field a 'colors))
(define (allocation-spilled a) (field a 'spilled))
(define (allocation-forced a) (field a 'forced))
(define (allocation-stats a) (field a 'stats))

;; ---------------------------------------------------------------------------

(define (min-degree-node remaining degree)
  (for/fold ([best #f]) ([v (in-list (bits->ids remaining))])
    (cond
      [(not best) v]
      [else
       (define dv (vector-ref degree v))
       (define db (vector-ref degree best))
       (cond
         [(< dv db) v]
         [(> dv db) best]
         [(< v best) v]
         [else best])])))

(define (better-victim? a b degree cost)
  (cond
    [(not b) #t]
    [else
     (define ca (vector-ref cost a))
     (define cb (vector-ref cost b))
     (cond
       [(< ca cb) #t]
       [(> ca cb) #f]
       [(> (vector-ref degree a) (vector-ref degree b)) #t]
       [(< (vector-ref degree a) (vector-ref degree b)) #f]
       [(< a b) #t]
       [else #f])]))

(define (choose-victim remaining degree cost spillable)
  (for/fold ([best #f]) ([v (in-list (bits->ids remaining))])
    (if (and (bits-member? spillable v)
             (better-victim? v best degree cost))
        v
        best)))

(define (remove-node remaining degree adj v)
  (define rem* (bits-remove remaining v))
  (define deg* (vector-copy degree))
  (for ([nbr (in-list (vector-ref adj v))])
    (when (bits-member? rem* nbr)
      (vector-set! deg* nbr (sub1 (vector-ref deg* nbr)))))
  (values rem* deg*))

(define (initial-degree remaining fixed adj)
  (define deg (make-vector (vector-length adj) 0))
  (for ([v (in-list (bits->ids remaining))])
    (vector-set! deg v
                 (for/sum ([nbr (in-list (vector-ref adj v))])
                   (if (or (bits-member? remaining nbr)
                           (bits-member? fixed nbr))
                       1
                       0))))
  deg)

;; ---------------------------------------------------------------------------
;; simplify

(define (simplify remaining degree adj cost spillable k stack spilled diags)
  (cond
    [(bits-empty? remaining) (values stack spilled diags)]
    [else
     (define v (min-degree-node remaining degree))
     (cond
       [(< (vector-ref degree v) k)
        (define-values (rem* deg*) (remove-node remaining degree adj v))
        (simplify rem* deg* adj cost spillable k (cons v stack) spilled diags)]
       [else
        (define victim (choose-victim remaining degree cost spillable))
        (cond
          [victim
           (define-values (rem* deg*) (remove-node remaining degree adj victim))
           (simplify rem* deg* adj cost spillable k stack
                     (cons victim spilled) diags)]
          [else
           (values stack spilled
                   (cons (make-diagnostic
                          'allocate
                          "unspillable vregs remain and no colour is available"
                          (list 'vregs (bits->ids remaining)))
                         diags))])])]))

;; ---------------------------------------------------------------------------
;; select

(define (bad-colours adj colors forbidden v)
  (define bad '())
  (for ([nbr (in-list (vector-ref adj v))])
    (define c (vector-ref colors nbr))
    (when c (set! bad (cons c bad))))
  (for ([c (in-list (vector-ref forbidden v))])
    (set! bad (cons c bad)))
  bad)

(define (hint-colours moves colors v)
  ;; moves : ((v1 v2 weight) ...), sorted/preferred by descending weight.
  (define out
    (for/list ([m (in-list moves)])
      (define a (car m))
      (define b (cadr m))
      (define w (caddr m))
      (define other (cond
                      [(= v a) b]
                      [(= v b) a]
                      [else #f]))
      (and other (< other (vector-length colors))
           (let ([c (vector-ref colors other)]) (and c (cons c w))))))
  (define weighted (filter values out))
  (map car
       (sort weighted
             (lambda (x y)
               (cond
                 [(> (cdr x) (cdr y)) #t]
                 [(< (cdr x) (cdr y)) #f]
                 [else #f])))))

(define (select stack adj colors candidates forbidden moves)
  (for/fold ([colors colors] [diags '()]) ([v (in-list stack)])
    (define bad (bad-colours adj colors forbidden v))
    (define hint
      (findf (lambda (c) (and (memq c candidates) (not (memq c bad))))
             (hint-colours moves colors v)))
    (define pick (or hint (findf (lambda (c) (not (memq c bad))) candidates)))
    (cond
      [pick
       (define c* (vector-copy colors))
       (vector-set! c* v pick)
       (values c* diags)]
      [else
       (values colors
               (cons (make-diagnostic
                      'allocate
                      "vreg has no free candidate register"
                      (list 'vreg v 'bad bad))
                     diags))])))

;; ---------------------------------------------------------------------------
;; entry

(define (allocate p)
  (define n (ra-problem-nvregs p))
  (define k (ra-problem-k p))
  (define candidates (ra-problem-candidates p))
  (define adj (list->vector (ra-problem-adj p)))
  (define fixed (ra-problem-fixed p))
  (define forbidden-list (ra-problem-forbidden p))
  (define moves (ra-problem-moves p))
  (define forced-list (ra-problem-forced p))
  (define spillable-list (ra-problem-spillable p))
  (define cost-list (ra-problem-cost p))

  (define colors (make-vector n #f))
  (define forbidden (make-vector n '()))
  (define fixed-bits (bits-empty n))
  (define forced-bits (ids->bits n forced-list))
  (define diags '())

  (for ([fv (in-list fixed)])
    (define v (car fv))
    (define c (cadr fv))
    (vector-set! colors v c)
    (set! fixed-bits (bits-add fixed-bits v))
    (when (bits-member? forced-bits v)
      (set! diags (cons (make-diagnostic 'allocate
                                         "forced-spill vreg is precoloured"
                                         (list 'vreg v))
                        diags))))

  (for ([fb (in-list forbidden-list)])
    (vector-set! forbidden (car fb) (cadr fb)))

  (for ([fv (in-list fixed)])
    (define v (car fv))
    (define c (cadr fv))
    (when (memq c (vector-ref forbidden v))
      (set! diags (cons (make-diagnostic 'allocate
                                         "fixed colour is forbidden"
                                         (list 'vreg v 'colour c))
                        diags)))
    (for ([nbr (in-list (vector-ref adj v))])
      (when (and (bits-member? fixed-bits nbr)
                 (eq? c (vector-ref colors nbr)))
        (set! diags (cons (make-diagnostic 'allocate
                                           "two fixed neighbours share a colour"
                                           (list 'vreg v 'neighbour nbr 'colour c))
                          diags)))))

  (define remaining
    (bits-diff (bits-diff (bits-full n) forced-bits) fixed-bits))
  (define spillable (ids->bits n spillable-list))
  (define degree (initial-degree remaining fixed-bits adj))
  (define-values (stack spilled simplify-diags)
    (simplify remaining degree adj
              (list->vector cost-list)
              spillable k '() '() diags))
  (define-values (colors* select-diags)
    (select stack adj colors candidates forbidden moves))
  (define spilled* (sort (remove-duplicates (append forced-list (reverse spilled))) <))
  (define colors-alist
    (for/list ([v (in-range n)] #:when (vector-ref colors* v))
      (list v (vector-ref colors* v))))
  (values
   (make-allocation colors-alist
                    spilled*
                    forced-list
                    (list (list 'k k)
                          (list 'nodes n)
                          (list 'colored (length colors-alist))
                          (list 'spilled (length spilled*))))
   (reverse (append simplify-diags select-diags))))
