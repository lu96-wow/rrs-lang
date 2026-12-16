#lang racket/base

;; Spill homes: allocation + live-info + weighted moves -> spill-map.
;;
;;   (spill-map
;;     (slots ((slot id type kind name) ...))     ; newly created home slots
;;     (homes ((vreg slot-id) ...))               ; vreg -> home slot id
;;     (remat ((vreg const-operand) ...)))
;;
;; Rules:
;; - spill slots are assigned after the function's existing slots;
;; - a spilled scalar parameter may reuse its incoming param slot as home when
;;   that slot has no other reference/escape;
;; - non-interfering spilled vregs of the same (size align) class may share a
;;   slot, preferring move-related homes;
;; - a spilled vreg whose unique definition is a pure `const` is rematerialized
;;   instead of occupying a slot.
;;
;; `spill-slots` requires explicit cfg, live-info and weighted moves; there is no
;; "no-live" fallback mode in the main flow.

(provide spill-map?
         make-spill-map
         spill-map-slots
         spill-map-homes
         spill-map-slot-of
         spill-map-slot-id-of
         spill-map-new-slots
         spill-map-remat
         spill-map-remat-of
         spill-map-remat-vregs
         spill-slots
         append-spill-slots)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "schema.rkt"
         "types.rkt"
         "allocate.rkt"
         "interference.rkt")


(define (spill-map? x) (tagged-list? x 'spill-map))
(define (make-spill-map slots homes remat)
  (list 'spill-map
        (list 'slots slots)
        (list 'homes homes)
        (list 'remat remat)))
(define (spill-map-slots m) (tagged-field m 'slots))
(define (spill-map-homes m) (tagged-field m 'homes))
(define (spill-map-remat m) (tagged-field m 'remat))

(define (spill-map-slot-id-of m v)
  (define p (assv v (spill-map-homes m)))
  (and p (cadr p)))

(define (spill-map-slot-of m v)
  (define id (spill-map-slot-id-of m v))
  (and id
       (findf (lambda (sl) (= id (core-slot-id sl)))
              (spill-map-slots m))))

(define (spill-map-remat-of m v)
  (define p (assv v (spill-map-remat m)))
  (and p (cadr p)))

(define (spill-map-remat-vregs m)
  (map car (spill-map-remat m)))

(define (spill-map-new-slots m)
  (sort (remove-duplicates (spill-map-slots m) equal?)
        < #:key core-slot-id))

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

(define (slot-class-compatible? slot ty)
  ;; Same size and alignment can share a spill slot even if signedness differs:
  ;; every materialized access still carries the vreg's own type.
  (define st (core-slot-type slot))
  (and (type-scalar? st)
       (type-scalar? ty)
       (equal? (list (type-size st) (type-align st))
               (list (type-size ty) (type-align ty)))))

(define (build-move-neighbor-map n moves)
  (define h (make-hash))
  (define (add! a b)
    (when (< a n)
      (hash-set! h a (cons b (hash-ref h a '())))))
  (for ([m (in-list moves)])
    (define a (car m))
    (define b (cadr m))
    (add! a b)
    (add! b a))
  h)

;; ---------------------------------------------------------------------------
;; parameter-slot home reuse
;;
;; A scalar parameter is loaded once from its incoming param slot.  If that
;; slot is not mentioned anywhere else in the function (no store/lea/address
;; escape), it is safe to use the parameter slot itself as the vreg's spill
;; home: the callee owns its copy of the parameter slot in its own frame.

(define (entry-param-homes fun)
  (define params (core-fun-params fun))
  (define param-slot-ids
    (for/list ([p (in-list params)]) (core-param-slot p)))
  (define slot-by-id (make-hash))
  (for ([sl (in-list (core-fun-slots fun))])
    (hash-set! slot-by-id (core-slot-id sl) sl))
  (define counts (make-hash))
  (define load-vreg (make-hash))
  (for ([instr (in-list (core-fun-instrs fun))])
    (for ([arg (in-list (core-instr-args instr))])
      (when (core-operand-slot? arg)
        (define id (core-operand-slot-id arg))
        (hash-set! counts id (add1 (hash-ref counts id 0)))))
    (when (eq? (core-instr-op instr) 'load)
      (define ltype (instr-arg instr 0))
      (define dst (instr-arg instr 1))
      (define addr (instr-arg instr 2))
      (define off (instr-arg instr 3))
      (when (and (core-operand-vreg? dst)
                 (core-operand-slot? addr)
                 (core-operand-imm? off)
                 (= 0 (core-operand-imm-value off)))
        (define sid (core-operand-slot-id addr))
        (when (member sid param-slot-ids)
          (define old (hash-ref load-vreg sid #f))
          (hash-set! load-vreg sid
                     (list (core-operand-vreg-id dst) ltype))))))
  (define homes (make-hash))
  (for ([p (in-list params)])
    (define sid (core-param-slot p))
    (define sv (hash-ref load-vreg sid #f))
    (define sl (hash-ref slot-by-id sid #f))
    (when (and sv
               (= 1 (hash-ref counts sid 0))
               sl
               (slot-class-compatible? sl (core-slot-type sl))
               (slot-class-compatible? sl (cadr sv)))
      (hash-set! homes (car sv) sl)))
  homes)

(define (scheme-kind-of v)
  (and (memq v '(value ptr raw)) v))

(define (scheme-spill-slot-kind fun v)
  (and (core-fun-scheme? fun)
       (let* ([vr (core-fun-vreg-by-id fun v)]
              [k (and vr (core-vreg-kind vr))])
         (and (scheme-kind-of k) k))))

(define (spill-slots fun cfg allocation live moves)
  (define n (core-fun-nvregs fun))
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
             ;; Scheme value/ptr vregs must keep a frame home so live-maps can
             ;; name them precisely; only raw scalars may rematerialize.
             (not (memq (scheme-spill-slot-kind fun v) '(value ptr)))
             (remat-const-operand (car vdefs))))
      (if remat-op
          (values (cons (list v remat-op) remat) slot-vs)
          (values remat (cons v slot-vs)))))
  (define slot-vregs (reverse slot-vregs-rev))
  (define remat-entries (sort (reverse remat-rev) < #:key car))

  ;; full interference graph (forced nodes included) so non-interfering
  ;; spilled vregs can share home slots
  (define adj-vec (list->vector (build-interference-adj fun cfg live)))

  (define assigned (make-hash))
  (define param-homes (entry-param-homes fun))
  (define move-map (build-move-neighbor-map n moves))
  (define created-rev '())
  (define next-id next-id0)
  (for ([v (in-list slot-vregs)])
    (define vr (core-fun-vreg-by-id fun v))
    (define ty (core-vreg-type vr))
    (define neighbors
      (if adj-vec (vector-ref adj-vec v) '()))
    (define used-ids (neighbor-slot-ids assigned neighbors))
    (define move-slots
      (for/list ([other (in-list (hash-ref move-map v '()))]
                 #:when (hash-has-key? assigned other))
        (hash-ref assigned other)))
    (define want-kind (scheme-spill-slot-kind fun v))
    (define allowed?
      (lambda (s)
        (and (slot-class-compatible? s ty)
             (or (not want-kind)
                 (eq? (core-slot-kind s) want-kind))
             (not (member (core-slot-id s) used-ids)))))
    (define reusable
      (or (findf allowed? move-slots)
          (findf allowed? (reverse created-rev))))
    (define param-home
      (let ([ph (hash-ref param-homes v #f)])
        (and ph (allowed? ph) ph)))
    (define chosen
      (or param-home
          reusable
          (let ([s (make-core-slot next-id ty
                                   (or want-kind 'spill)
                                   (or (core-vreg-name vr) 'spill))])
            (set! next-id (add1 next-id))
            (set! created-rev (cons s created-rev))
            s)))
    (hash-set! assigned v chosen))

  (define slot-defs
    (sort (remove-duplicates created-rev equal?) < #:key core-slot-id))
  (define home-entries
    (for/list ([v (in-list slot-vregs)])
      (list v (core-slot-id (hash-ref assigned v)))))
  (make-spill-map slot-defs home-entries remat-entries))

(define (append-spill-slots fun spill-map)
  (define existing-ids (map core-slot-id (core-fun-slots fun)))
  (core-fun-with-slots
   fun
   (append (core-fun-slots fun)
           (filter (lambda (sl)
                     (not (member (core-slot-id sl) existing-ids)))
                   (spill-map-new-slots spill-map)))))
