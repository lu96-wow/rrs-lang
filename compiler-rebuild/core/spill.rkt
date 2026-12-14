#lang racket/base

;; Spill map: allocation -> slot-backed spilled vregs + rematerialized vregs.
;;
;;   (spill-map
;;     (slots ((vreg (slot id type kind name)) ...))
;;     (remat ((vreg const-operand) ...)))
;;
;; - slot ids start after the function's existing slots;
;; - non-interfering spilled vregs of the same type may share a slot when
;;   live-info is supplied (spill-slot reuse);
;; - a spilled vreg whose unique definition is a pure `const` is rematerialized
;;   instead of occupying a slot.

(provide spill-map?
         make-spill-map
         spill-map-slots
         spill-map-slot-of
         spill-map-slot-id-of
         spill-map-new-slots
         spill-map-remat
         spill-map-remat-of
         spill-map-remat-vregs
         spill-slots
         append-spill-slots)

(require racket/list
         "ir.rkt"
         "schema.rkt"
         "allocate.rkt"
         "interference.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (spill-map? x) (tagged? x 'spill-map))
(define (make-spill-map slots [remat '()])
  (list 'spill-map (list 'slots slots) (list 'remat remat)))
(define (spill-map-slots m) (field m 'slots))
(define (spill-map-remat m)
  (define row (assq 'remat (cdr m)))
  (if row (cadr row) '()))

(define (spill-map-slot-of m v)
  (define p (assv v (spill-map-slots m)))
  (and p (cadr p)))

(define (spill-map-slot-id-of m v)
  (define s (spill-map-slot-of m v))
  (and s (core-slot-id s)))

(define (spill-map-remat-of m v)
  (define p (assv v (spill-map-remat m)))
  (and p (cadr p)))

(define (spill-map-remat-vregs m)
  (map car (spill-map-remat m)))

(define (spill-map-new-slots m)
  (define slots (remove-duplicates (map cadr (spill-map-slots m))))
  (sort slots < #:key core-slot-id))

;; ---------------------------------------------------------------------------
;; rematerialization classification

(define (defs-by-vreg fun)
  (define n (core-fun-nvregs fun))
  (define defs (make-vector n '()))
  (for ([instr (in-list (core-fun-instrs fun))])
    (for ([v (in-list (instr-writes instr))])
      (when (< v n)
        (vector-set! defs v (cons instr (vector-ref defs v))))))
  defs)

;; Only pure const operands are rematerialized: integer, global address, code
;; address.  The defining instruction must be the vreg's unique definition.
(define (remat-const-operand instr)
  (and (eq? (core-instr-op instr) 'const)
       (let* ([args (core-instr-args instr)]
              [dst (car args)]
              [val (cadr args)])
         (and (core-operand-vreg? dst)
              (or (core-operand-imm? val)
                  (core-operand-global? val)
                  (core-operand-code? val))
              val))))

(define (asm-bound-vregs fun)
  (remove-duplicates
   (append*
    (for/list ([instr (in-list (core-fun-instrs fun))]
               #:when (eq? (core-instr-op instr) 'asm))
      (map cadr (core-asm-bind instr))))))

;; ---------------------------------------------------------------------------
;; slot assignment

(define (neighbor-slot-ids assigned neighbors)
  (for/fold ([acc '()]) ([nbr (in-list neighbors)])
    (define s (hash-ref assigned nbr #f))
    (if s (cons (core-slot-id s) acc) acc)))

(define (spill-slots fun allocation [live #f])
  (define existing (core-fun-slots fun))
  (define next-id0
    (if (null? existing)
        0
        (add1 (apply max (map core-slot-id existing)))))
  (define spilled
    (sort (remove-duplicates (allocation-spilled allocation)) <))
  (define defs (defs-by-vreg fun))
  (define asm-bound (asm-bound-vregs fun))

  (define-values (remat-rev slot-vregs-rev)
    (for/fold ([remat '()] [slot-vs '()]) ([v (in-list spilled)])
      (define vr (core-fun-vreg-by-id fun v))
      (unless vr
        (raise-arguments-error 'spill-slots
                               "spilled vreg is not in the function"
                               "vreg" v))
      (define vdefs (vector-ref defs v))
      (define remat-op
        (and (= (length vdefs) 1)
             (not (member v asm-bound))
             (remat-const-operand (car vdefs))))
      (if remat-op
          (values (cons (list v remat-op) remat) slot-vs)
          (values remat (cons v slot-vs)))))
  (define slot-vregs (reverse slot-vregs-rev))
  (define remat-entries (sort (reverse remat-rev) < #:key car))

  (define adj
    (and live (pair? slot-vregs)
         (build-interference-adj fun live)))   ; full graph, forced included
  (define adj-vec (and adj (list->vector adj)))

  (define assigned (make-hash))
  (define created-rev '())
  (define next-id next-id0)
  (for ([v (in-list slot-vregs)])
    (define vr (core-fun-vreg-by-id fun v))
    (define ty (core-vreg-type vr))
    (define neighbors
      (if adj-vec (vector-ref adj-vec v) '()))
    (define used-ids (neighbor-slot-ids assigned neighbors))
    (define reusable
      (if live
          (for/first ([s (in-list (reverse created-rev))]
                      #:when (and (equal? (core-slot-type s) ty)
                                  (not (member (core-slot-id s) used-ids))))
            s)
          #f))
    (define chosen
      (or reusable
          (let ([s (make-core-slot next-id ty 'spill
                                   (or (core-vreg-name vr) 'spill))])
            (set! next-id (add1 next-id))
            (set! created-rev (cons s created-rev))
            s)))
    (hash-set! assigned v chosen))

  (define slot-entries
    (for/list ([v (in-list slot-vregs)])
      (list v (hash-ref assigned v))))
  (make-spill-map slot-entries remat-entries))

(define (append-spill-slots fun spill-map)
  (core-fun-with-slots fun
                       (append (core-fun-slots fun)
                               (spill-map-new-slots spill-map))))
