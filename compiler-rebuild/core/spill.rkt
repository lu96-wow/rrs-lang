#lang racket/base

;; Spill-slot assignment.
;;
;; One spilling vreg gets one slot in v1.  The slot list is explicit data;
;; materialize never creates slots and frame layout only assigns offsets.

(provide spill-map?
         make-spill-map
         spill-map-slots
         spill-map-slot-of
         spill-map-slot-id-of
         spill-map-new-slots
         spill-slots
         append-spill-slots)

(require racket/list
         "ir.rkt"
         "allocate.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (spill-map? x) (tagged? x 'spill-map))
(define (make-spill-map slots) (list 'spill-map (list 'slots slots)))
(define (spill-map-slots m) (field m 'slots))

(define (spill-map-slot-of m v)
  (define p (assv v (spill-map-slots m)))
  (and p (cadr p)))

(define (spill-map-slot-id-of m v)
  (define s (spill-map-slot-of m v))
  (and s (core-slot-id s)))

(define (spill-map-new-slots m)
  (map cadr (spill-map-slots m)))

(define (spill-slots fun allocation)
  (define existing (core-fun-slots fun))
  (define next-id
    (if (null? existing)
        0
        (add1 (apply max (map core-slot-id existing)))))
  (let loop ([vs (allocation-spilled allocation)] [next next-id] [out '()])
    (cond
      [(null? vs)
       (make-spill-map (reverse out))]
      [else
       (define v (car vs))
       (define vr (core-fun-vreg-by-id fun v))
       (unless vr
         (raise-arguments-error 'spill-slots
                                "spilled vreg is not in the function"
                                "vreg" v))
       (define slot (make-core-slot next (core-vreg-type vr) 'spill
                                    (or (core-vreg-name vr) 'spill)))
       (loop (cdr vs) (add1 next) (cons (list v slot) out))])))

(define (append-spill-slots fun spill-map)
  (core-fun-with-slots fun
                       (append (core-fun-slots fun)
                               (spill-map-new-slots spill-map))))
