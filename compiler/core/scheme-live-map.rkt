#lang racket/base

;; Scheme slot liveness and exact per-safepoint/return-point live maps.
;;
;; Input is final scheme core IR (materialized: no vregs).  We run ordinary
;; backward liveness over explicit frame slots, then emit a `live-map` for:
;;   - every `safepoint` (kind = safepoint)
;;   - every `call` / `call-ptr` / `app` return label (kind = return-point)
;;
;; For a return point, the caller frame must retain only slots live across the
;; call (`live-after - call-written-slots`): the call result has not been
;; stored into the frame yet while the callee runs.
;;
;; Only slots whose kind is `value` or `ptr` enter a live mask.  Raw slots and
;; dead slots are never selected, even if they still contain stale words.
;;
;; The printed s-exp shapes are frozen in design/scheme-core-ir.md §4.2–§4.3.

(provide scheme-slot-reads/writes
         scheme-slot-liveness
         scheme-live-maps-for-fun
         scheme-code-desc-for-fun
         scheme-live-map-live-slots)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "schema.rkt"
         "cfg.rkt"
         "bitset.rkt")

;; ---------------------------------------------------------------------------
;; slot reads/writes for one final instruction

(define (slot-id-of x)
  (and (core-operand-slot? x) (core-operand-slot-id x)))

(define (read-value-role? role)
  (memq role '(value target mem-value state)))

(define (write-value-role? role)
  (memq role '(dst dst-mem state)))

(define (record-slot! ids-box operand)
  (define id (slot-id-of operand))
  (when id
    (set-box! ids-box (cons id (unbox ids-box)))))

(define (scheme-slot-reads/writes instr)
  ;; Returns (values read-slot-ids write-slot-ids), deduplicated in source
  ;; operand order.
  (define op (core-instr-op instr))
  (define args (core-instr-args instr))
  (define nargs (length args))
  (define reads (box '()))
  (define writes (box '()))
  (define (record-role-args!)
    (for ([arg (in-list args)] [pos (in-naturals)])
      (define role (instr-role op pos nargs))
      (cond
        [(read-value-role? role) (record-slot! reads arg)]
        [(write-value-role? role) (record-slot! writes arg)]
        [else (void)])))
  (case op
    [(asm)
     ;; Final asm contains raw native instructions only.
     (void)]
    [(resume-point)
     ;; (resume-point dst-slot): writes the resume value slot from machine rv.
     (when (>= nargs 1) (record-slot! writes (car args)))]
    [(load)
     ;; (load type dst addr off): addr slot is read, dst slot written.
     (when (>= nargs 3) (record-slot! reads (list-ref args 2)))
     (when (>= nargs 2) (record-slot! writes (list-ref args 1)))]
    [(store)
     ;; (store type addr off value): addr slot is written, value slot read.
     (when (>= nargs 2) (record-slot! writes (list-ref args 1)))
     (when (>= nargs 4) (record-slot! reads (list-ref args 3)))]
    [(copy-bytes)
     (when (>= nargs 1)
       (record-slot! writes (list-ref args 0))
       (record-slot! reads (list-ref args 0)))
     (when (>= nargs 2) (record-slot! reads (list-ref args 1)))]
    [(zero-bytes)
     (when (>= nargs 1) (record-slot! writes (list-ref args 0)))]
    [(lea)
     ;; Taking a slot address is not a value liveness use.  v1 scheme does not
     ;; let stack addresses escape; only the dst slot can be written.
     (when (>= nargs 1) (record-slot! writes (list-ref args 0)))]
    [else (record-role-args!)])
  (values (remove-duplicates (reverse (unbox reads)))
          (remove-duplicates (reverse (unbox writes)))))

;; ---------------------------------------------------------------------------
;; backward liveness over frame slots

(define (block-slot-use-def fun n block-id)
  (define blk (core-fun-block fun block-id))
  (for/fold ([use (bits-empty n)]
             [def (bits-empty n)]
             [seen (bits-empty n)])
            ([instr (in-list (core-block-instrs+term blk))])
    (define-values (read-ids write-ids) (scheme-slot-reads/writes instr))
    (define read-bits (ids->bits n read-ids))
    (define write-bits (ids->bits n write-ids))
    (values (bits-union use (bits-diff read-bits seen))
            (bits-union def write-bits)
            (bits-union seen write-bits))))

(define (slot-liveness-dataflow fun cfg n)
  (define nblocks (cfg-nblocks cfg))
  (define use-v (make-vector nblocks (bits-empty n)))
  (define def-v (make-vector nblocks (bits-empty n)))
  (for ([b (in-range nblocks)])
    (define-values (use def _seen) (block-slot-use-def fun n b))
    (vector-set! use-v b use)
    (vector-set! def-v b def))

  (define in-v (make-vector nblocks (bits-empty n)))
  (define out-v (make-vector nblocks (bits-empty n)))
  (define (successor-union b)
    (for/fold ([acc (bits-empty n)]) ([s (in-list (cfg-block-succs cfg b))])
      (bits-union acc (vector-ref in-v s))))
  (let loop ([work (reverse (cfg-rpo cfg))])
    (cond
      [(null? work) (values in-v out-v)]
      [else
       (define b (car work))
       (define out* (successor-union b))
       (define in* (bits-union (vector-ref use-v b)
                               (bits-diff out* (vector-ref def-v b))))
       (define changed? (not (bits=? in* (vector-ref in-v b))))
       (vector-set! out-v b out*)
       (vector-set! in-v b in*)
       (loop (if changed?
                 (remove-duplicates
                  (append (cfg-block-preds cfg b) (cdr work)))
                 (cdr work)))])))

;; Public summary shape:
;;   (scheme-slot-liveness
;;     (nslots n)
;;     (live-in  (bits ...))
;;     (live-out (bits ...)))
(define (scheme-slot-liveness fun cfg)
  (define n (length (core-fun-slots fun)))
  (define-values (in-v out-v) (slot-liveness-dataflow fun cfg n))
  (list 'scheme-slot-liveness
        (list 'nslots n)
        (list 'live-in (for/list ([b (in-vector in-v)]) b))
        (list 'live-out (for/list ([b (in-vector out-v)]) b))))

(define (scheme-slot-liveness-live-out liveness)
  (tagged-field liveness 'live-out))

;; ---------------------------------------------------------------------------
;; live-map descriptors

(define (scannable-slot-kind? kind)
  (memq kind '(value ptr)))

(define (slot-kind-table fun)
  (for/hash ([s (in-list (core-fun-slots fun))])
    (values (core-slot-id s) (core-slot-kind s))))

(define (filter-scannable-mask fun mask)
  ;; Returns (values scannable-mask scannable-ids).
  (define kinds (slot-kind-table fun))
  (define ids
    (for/list ([id (in-list (bits->ids mask))]
               #:when (scannable-slot-kind? (hash-ref kinds id #f)))
      id))
  (values (ids->bits (bits-n mask) ids) ids))

(define (point-instruction? instr)
  (memq (core-instr-op instr)
        '(safepoint call call-ptr app app-list boundary-call resume-point)))

(define (point-kind+label instr block-label)
  (define op (core-instr-op instr))
  (define args (core-instr-args instr))
  (case op
    [(safepoint) (values 'safepoint (car args))]
    [(call call-ptr app app-list boundary-call) (values 'return-point (last args))]
    [(resume-point) (values 'return-point block-label)]
    [else (values #f #f)]))

(define (layout-size-of layout)
  (tagged-field layout 'size))

(define (make-live-map-descriptor fun layout point-label kind mask live-ids)
  (list 'live-map
        (list 'frame-size (layout-size-of layout))
        (list 'frame-layout (scheme-frame-layout-label (core-fun-label fun)))
        (list 'slots (length (core-fun-slots fun)))
        (list 'live-mask mask)
        (list 'live-slots live-ids)
        (list 'point (scheme-point-label (core-fun-label fun) point-label))
        (list 'kind kind)))

;; Returns ((point-label live-map-descriptor) ...) in deterministic code order.
(define (scheme-live-maps-for-fun fun layout)
  (define cfg (build-cfg fun))
  (define nslots (length (core-fun-slots fun)))
  (define liveness (scheme-slot-liveness fun cfg))
  (define out-list (scheme-slot-liveness-live-out liveness))

  (define points
    (append*
     (for/list ([block-id (in-range (cfg-nblocks cfg))])
       (define blk (core-fun-block fun block-id))
       (define instrs (core-block-instrs+term blk))
       (define-values (found _live-in)
         (let loop ([rev-instrs (reverse instrs)]
                    [pos (sub1 (cfg-block-end cfg block-id))]
                    [live-after (list-ref out-list block-id)]
                    [found '()])
           (cond
             [(null? rev-instrs) (values found live-after)]
             [else
              (define instr (car rev-instrs))
              (define-values (read-ids write-ids)
                (scheme-slot-reads/writes instr))
              (define read-bits (ids->bits nslots read-ids))
              (define write-bits (ids->bits nslots write-ids))
              (define live-before
                (bits-union read-bits (bits-diff live-after write-bits)))
              (define found*
                (if (point-instruction? instr)
                    (let-values ([(kind label)
                                  (point-kind+label
                                   instr (core-block-label blk))])
                      (define raw-mask
                        (if (eq? kind 'safepoint)
                            live-after
                            (bits-diff live-after write-bits)))
                      (define-values (mask ids)
                        (filter-scannable-mask fun raw-mask))
                      (define lm (make-live-map-descriptor
                                  fun layout label kind mask ids))
                      (cons (list pos label lm) found))
                    found))
              (loop (cdr rev-instrs) (sub1 pos) live-before found*)])))
       found)))

  (map (lambda (entry) (list (cadr entry) (caddr entry)))
       (sort points < #:key car)))

(define (scheme-live-map-live-slots lm)
  (tagged-field lm 'live-slots))

;; Code-desc s-exp (printable view; emit encodes it as rodata words).
(define (scheme-code-desc-for-fun fun layout live-maps)
  (define meta (core-fun-scheme-meta fun))
  (define n-param
    (if meta (core-scheme-meta-n-param meta) (length (core-fun-params fun))))
  (define n-env (if meta (core-scheme-meta-n-env meta) 0))
  (define arity (if meta (core-scheme-arity-info meta) (list 0 n-param)))
  (list 'code-desc
        (list 'entry (core-fun-label fun))
        (list 'name (core-fun-name fun))
        (list 'frame-size (layout-size-of layout))
        (list 'frame-layout-label (scheme-frame-layout-label (core-fun-label fun)))
        (list 'n-param n-param)
        (list 'n-env n-env)
        (list 'arity-flags (car arity))
        (list 'required-arity (cadr arity))
        (list 'live-maps
              (for/list ([entry (in-list live-maps)])
                (define point-label (car entry))
                (list point-label
                      (scheme-live-map-label (core-fun-label fun) point-label))))
        (list 'flags '())))
