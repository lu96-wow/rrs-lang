#lang racket/base

;; asm vreg -> 通用 alloc-node。
;;
;; 这一层认识 asm-region 的 checked 数据，但节点本身是 regalloc 的
;; alloc-node；统一图着色与 spill 原语由 regalloc 提供。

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
         "../liveness/api.rkt"
         "../regalloc/api.rkt"
         "prepare.rkt"
         "region-model.rkt"
         "spill-plan.rkt")

(define (asm-bind-map prep)
  (for*/hash ([i (in-list (asm-preparation-order prep))]
              [b (in-list (ar-checked-region-binds
                           (hash-ref (asm-preparation-checked prep) i)))])
    (values (asm-vreg (ar-checked-region-id
                       (hash-ref (asm-preparation-checked prep) i))
                      (ar-bind-name b))
            b)))

(define (asm-node-key v)
  (format "a:~a:~a" (asm-vreg-asm-id v) (asm-vreg-name v)))

(define (asm-node-forbidden ranges positions)
  (define forbidden (make-hash))
  (for ([r (in-list ranges)])
    (for ([pos (in-range (car r) (add1 (cdr r)))])
      (for ([p (in-hash-keys (minstr-clobbers (vector-ref positions pos)))])
        (hash-set! forbidden p #t))))
  forbidden)

(define (count-use name xs)
  (for/sum ([x (in-list xs)] #:when (eq? x name)) 1))

(define (bind-spill-cost cr b name coalesce?)
  (define instrs (ar-checked-region-instrs cr))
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
  (+ (* 2 reads) (* 2 writes) boundary (if coalesce? 4 0)))

(define (build-asm-nodes prep intervals positions candidates)
  (cond
    [(not prep) '()]
    [else
     (append*
      (for/list ([i (in-list (asm-preparation-order prep))])
        (define cr (hash-ref (asm-preparation-checked prep) i))
        (define fixed-by-name
          (for/hash ([f (in-list (ar-checked-region-fixed cr))])
            (values (ar-fixed-name f) (canonical-preg (ar-fixed-preg f)))))
        (for/list ([b (in-list (ar-checked-region-binds cr))])
          (define name (ar-bind-name b))
          (define v (asm-vreg (ar-checked-region-id cr) name))
          (define li (hash-ref intervals v #f))
          (define ranges (if li (live-interval-ranges li) '()))
          (define source (ar-bind-source b))
          (define fixed (hash-ref fixed-by-name name #f))
          (define coalesce
            (and (not fixed)
                 (memq (ar-bind-mode b) '(out inout))
                 (slot? source)
                 (hash-has-key? candidates source)
                 source))
          (define cand
            (remove-duplicates
             (if coalesce
                 (append slot-registers asm-region-registers)
                 (append asm-region-registers slot-registers))))
          (alloc-node v v ranges cand fixed
                      (asm-node-forbidden ranges positions)
                      coalesce
                      (bind-spill-cost cr b name (and coalesce #t))
                      #t
                      (asm-node-key v)))))]))

(define (asm-node-index nodes)
  (for/fold ([h (make-hash)]) ([n (in-list nodes)])
    (define v (node-var n))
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

(define (coalesce-map prep nodes candidates fixed)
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
  (for/fold ([out (make-hash)]) ([n (in-list nodes)])
    (define slot (hash-ref coalesce n #f))
    (define c (and slot (hash-ref colors n #f)))
    (if (and slot c (memq c slot-registers) (not (hash-has-key? out slot)))
        (begin (hash-set! out slot c) out)
        out)))

(define (asm-spill-costs nodes)
  (for/hash ([n (in-list nodes)])
    (values n (node-spill-cost n))))

(define (build-asm-plans c slot-alloc layout prep m lv pos-of asm-colors)
  (define plans (make-hash))
  (for ([i (in-list (asm-preparation-order prep))])
    (define inner (hash-ref asm-colors i (hash)))
    (define spill-targets
      (for/hash ([(name target) (in-hash inner)] #:when (slot? target))
        (values name target)))
    (unless (zero? (hash-count spill-targets))
      (define cr (hash-ref (asm-preparation-checked prep) i))
      (hash-set! plans i
                 (build-asm-spill-plan c slot-alloc layout i cr inner
                                       spill-targets m lv pos-of))))
  plans)

(define (choose-asm-colors nodes colors prep c)
  (cond
    [(not prep) (values (make-hash) (bir-code-layout c))]
    [else
     (define bind-map (asm-bind-map prep))
     (define spilled
       (for/list ([n (in-list nodes)] #:when (not (hash-ref colors n #f)))
         n))
     (define temp-spills
       (sort
        (for/list ([n (in-list spilled)]
                   #:when (not (slot? (ar-bind-source
                                       (hash-ref bind-map (node-var n))))))
          n)
        string<?
        #:key node-key))
     (define slot-ranges (make-vector 0 '()))
     (define slot-of (make-hash))
     (for ([n (in-list temp-spills)])
       (define rs (node-ranges n))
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
     (for ([n (in-list nodes)])
       (define c0 (hash-ref colors n #f))
       (define v (node-var n))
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
