#lang racket/base

;; asm vreg 在统一分配图中的节点、约束和 spill slot。
;;
;; 这一层认识 asm-region 的 checked 数据；slot.rkt 只负责图的通用着色/槽 home。

(provide build-asm-nodes
         asm-node-index
         asm-fixed-map
         coalesce-map
         coalesce-preferred
         asm-spill-costs
         asm-node-forbidden
         build-asm-plans
         choose-asm-colors
         asm-bind-map)

(require racket/list
         racket/match
         racket/vector
         "../common/api.rkt"
         "../core/api.rkt"
         "../liveness/machine-view.rkt"
         "../asm-region/prepare.rkt"
         "../asm-region/region-model.rkt"
         "node.rkt"
         "spill-plan.rkt")

(define (build-asm-nodes prep intervals)
  (cond
    [(not prep) '()]
    [else
     (append*
      (for/list ([i (in-list (asm-preparation-order prep))])
        (define cr (hash-ref (asm-preparation-checked prep) i))
        (for/list ([b (in-list (ar-checked-region-binds cr))])
          (define v (asm-vreg (ar-checked-region-id cr) (ar-bind-name b)))
          (define li (hash-ref intervals v #f))
          (asm-node v (if li (live-interval-ranges li) '())))))]))

(define (asm-node-index nodes)
  (for/fold ([h (make-hash)]) ([n (in-list nodes)] #:when (asm-node? n))
    (define v (asm-node-vreg n))
    (define id (asm-vreg-asm-id v))
    (define by-name
      (hash-ref h id
                (lambda ()
                  (define hh (make-hash))
                  (hash-set! h id hh)
                  hh)))
    (hash-set! by-name (asm-vreg-name v) n)
    h))

(define (asm-fixed-map prep nodes)
  (cond
    [(not prep) (hash)]
    [else
     (define idx (asm-node-index nodes))
     (for/fold ([fixed (make-hash)]) ([i (in-list (asm-preparation-order prep))])
       (define cr (hash-ref (asm-preparation-checked prep) i))
       (define by-name (hash-ref idx (ar-checked-region-id cr) (make-hash)))
       (for/fold ([fixed fixed]) ([f (in-list (ar-checked-region-fixed cr))])
         (define n (hash-ref by-name (ar-fixed-name f) #f))
         (when n (hash-set! fixed n (canonical-preg (ar-fixed-preg f))))
         fixed))]))

(define (asm-bind-map prep)
  (for*/hash ([i (in-list (asm-preparation-order prep))]
              [b (in-list (ar-checked-region-binds
                           (hash-ref (asm-preparation-checked prep) i)))])
    (values (asm-vreg (ar-checked-region-id
                       (hash-ref (asm-preparation-checked prep) i))
                      (ar-bind-name b))
            b)))

(define (coalesce-map c prep nodes candidates fixed)
  (cond
    [(not prep) (hash)]
    [else
     (define idx (asm-node-index nodes))
     (for/fold ([out (make-hash)]) ([i (in-list (asm-preparation-order prep))])
       (define cr (hash-ref (asm-preparation-checked prep) i))
       (define by-name (hash-ref idx (ar-checked-region-id cr) (make-hash)))
       (for/fold ([out out]) ([b (in-list (ar-checked-region-binds cr))])
         (define name (ar-bind-name b))
         (define n (hash-ref by-name name #f))
         (cond
           [(and n
                 (memq (ar-bind-mode b) '(out inout))
                 (slot? (ar-bind-source b))
                 (hash-has-key? candidates (ar-bind-source b))
                 (not (hash-has-key? fixed n)))
            (hash-set! out n (ar-bind-source b))
            out]
           [else out])))]))

(define (coalesce-preferred nodes coalesce colors)
  (for/fold ([out (make-hash)]) ([n (in-list nodes)] #:when (asm-node? n))
    (define slot (hash-ref coalesce n #f))
    (define c (and slot (hash-ref colors n #f)))
    (if (and slot c (memq c slot-registers) (not (hash-has-key? out slot)))
        (begin (hash-set! out slot c) out)
        out)))

(define (count-use name xs)
  (for/sum ([x (in-list xs)] #:when (eq? x name)) 1))

(define (asm-spill-costs nodes prep coalesce)
  (define bind-map (and prep (asm-bind-map prep)))
  (for/hash ([n (in-list nodes)] #:when (asm-node? n))
    (define v (asm-node-vreg n))
    (define b (and bind-map (hash-ref bind-map v #f)))
    (define i (and prep (hash-ref (asm-preparation-by-id prep)
                                  (asm-vreg-asm-id v) #f)))
    (define cr (and i (hash-ref (asm-preparation-checked prep) i)))
    (define name (asm-vreg-name v))
    (define instrs (if cr (ar-checked-region-instrs cr) '()))
    (define reads
      (for/sum ([ins (in-list instrs)])
        (count-use name (ar-instr-reads ins))))
    (define writes
      (for/sum ([ins (in-list instrs)])
        (count-use name (ar-instr-writes ins))))
    (define boundary
      (if b
          (case (ar-bind-mode b)
            [(inout) 4]
            [(in out) 2]
            [else 0])
          0))
    (define coalesce-bonus (if (hash-has-key? coalesce n) 4 0))
    (values n (+ (* 2 reads) (* 2 writes) boundary coalesce-bonus))))

(define (asm-node-forbidden node positions)
  (define forbidden (make-hash))
  (for ([r (in-list (asm-node-ranges node))])
    (for ([pos (in-range (car r) (add1 (cdr r)))])
      (for ([p (in-hash-keys (minstr-clobbers (vector-ref positions pos)))])
        (hash-set! forbidden p #t))))
  forbidden)

(define (build-asm-plans c prep m lv pos-of asm-colors)
  (cond
    [(not asm-colors) #f]
    [else
     (define plans (make-hash))
     (for ([i (in-list (asm-preparation-order prep))])
       (define inner (hash-ref asm-colors i (hash)))
       (define spill-targets
         (for/hash ([(name target) (in-hash inner)] #:when (slot? target))
           (values name target)))
       (unless (zero? (hash-count spill-targets))
         (define cr (hash-ref (asm-preparation-checked prep) i))
         (hash-set! plans i
                    (build-asm-spill-plan c i cr inner spill-targets m lv pos-of))))
     (and (positive? (hash-count plans)) plans)]))

(define (choose-asm-colors nodes colors prep c)
  (cond
    [(not prep) (values #f (bir-code-layout c))]
    [else
     (define bind-map (asm-bind-map prep))
     (define spilled
       (for/list ([n (in-list nodes)] #:when (and (asm-node? n)
                                                  (not (hash-ref colors n #f))))
         n))
     (define temp-spills
       (sort
        (for/list ([n (in-list spilled)]
                   #:when (not (slot? (ar-bind-source
                                       (hash-ref bind-map (asm-node-vreg n))))))
          n)
        string<?
        #:key node-key))
     (define slot-ranges (make-vector 0 '()))
     (define slot-of (make-hash))
     (for ([n (in-list temp-spills)])
       (define rs (asm-node-ranges n))
       (define idx
         (for/first ([used (in-vector slot-ranges)]
                     [i (in-naturals)]
                     #:unless (ranges-overlap? rs used))
           i))
       (cond
         [idx
          (vector-set! slot-ranges idx
                       (append rs (vector-ref slot-ranges idx)))
          (hash-set! slot-of n idx)]
         [else
          (define i (vector-length slot-ranges))
          (set! slot-ranges (vector-append slot-ranges (vector rs)))
          (hash-set! slot-of n i)]))
     (define new-slot-count (vector-length slot-ranges))
     (define-values (layout* fresh)
       (frame-layout-add-raw-slots (bir-code-layout c) new-slot-count))
     (define out
       (for/hash ([i (in-list (asm-preparation-order prep))])
         (values i (make-hash))))
     (for ([n (in-list nodes)] #:when (asm-node? n))
       (define c0 (hash-ref colors n #f))
       (define v (asm-node-vreg n))
       (define i (hash-ref (asm-preparation-by-id prep)
                           (asm-vreg-asm-id v)))
       (define target
         (cond
           [c0 c0]
           [else
            (define b (hash-ref bind-map v))
            (define source (ar-bind-source b))
            (if (slot? source)
                source
                (list-ref fresh (hash-ref slot-of n)))]))
       (define h
         (hash-ref out i
                   (lambda ()
                     (define hh (make-hash))
                     (hash-set! out i hh)
                     hh)))
       (hash-set! h (asm-vreg-name v) target))
     (values out layout*)]))
