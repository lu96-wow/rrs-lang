#lang racket/base

;; Pre-RA frame planning for the rt backend.
;;
;; The pre-emitter must know a fixed frame size before layout, but register
;; allocation may later spill any ordinary vreg.  We therefore reserve one
;; 8-byte home slot per vreg, appended after the original frame slots:
;;
;;   original slot IDs 0..base-1     unchanged offsets
;;   home slot for vreg v           base + v
;;
;; Spilled vregs use their reserved home slot; register-home vregs simply do
;; not use it.  Call-live/safepoint-live values are forced to these slots so
;; no allocation-dependent save/restore list or slot count can affect code
;; layout.  Relaxation scratch pvregs are register-only and never use a frame
;; slot.

(provide (struct-out pre-frame-plan)
         build-pre-frame-plan
         pre-frame-home-offset
         pvreg-for-vreg
         vreg-id-of-pvreg)

(require racket/list
         racket/set
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "../rt/ir.rkt"
         "../rt/frame.rkt"
         "../rt/liveness.rkt"
         "../rt/analyzer.rkt"
         "ir.rkt")

(struct pre-frame-plan
  (function          ; lir-function extended with home slots
   frame-layout      ; frame-layout of extended function
   original-slot-count
   home-slot-ids     ; vector vreg-id -> slot id
   home-offsets      ; vector vreg-id -> byte offset
   forced-slot-ids   ; sorted list of vreg ids forced to slots
   fn-key)            ; unique key for pvreg namespacing
  #:transparent)

(define (pre-frame-home-offset plan vid)
  (vector-ref (pre-frame-plan-home-offsets plan) vid))

(define (pvreg-for-vreg plan vid)
  (pvreg (list 'vreg (pre-frame-plan-fn-key plan) vid)))

(define (vreg-id-of-pvreg pv)
  (define id (pvreg-id pv))
  (and (list? id)
       (= (length id) 3)
       (eq? (first id) 'vreg)
       (let ([vid (third id)]) (and (exact-nonnegative-integer? vid) vid))))

(define (make-home-slot id loc)
  (lir-slot id 'spill 'b64 8 8 (format "vreg_home~a" id) loc))

(define (build-lir-interference fn liveness nvregs)
  (define graph (make-vector nvregs 0))
  (define (add-edge! a b)
    (unless (= a b)
      (vector-set! graph a
                   (bitwise-ior (vector-ref graph a)
                                (arithmetic-shift 1 b)))
      (vector-set! graph b
                   (bitwise-ior (vector-ref graph b)
                                (arithmetic-shift 1 a)))))
  (define nblocks (vector-length (lir-function-blocks fn)))
  (for ([bi (in-range nblocks)])
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (define live-out (liveness-item-live-out liveness bi ii))
      (define defs (inst-info-defs info))
      (define defs-bits
        (for/fold ([b 0]) ([d (in-list defs)])
          (bitwise-ior b (arithmetic-shift 1 d))))
      (define live-or-defs (bitwise-ior live-out defs-bits))
      (for ([d (in-list defs)])
        (define rest
          (bitwise-and live-or-defs
                       (bitwise-not (arithmetic-shift 1 d))))
        (for ([n (in-list (bitset-members rest))])
          (add-edge! d n)))))
  graph)

(define (color-interference-graph graph nvregs)
  (define order
    (sort (for/list ([v (in-range nvregs)]) v)
          (lambda (a b)
            (define da (bitset-count (vector-ref graph a)))
            (define db (bitset-count (vector-ref graph b)))
            (if (= da db) (< a b) (> da db)))))
  (define colors (make-vector nvregs #f))
  (define max-color -1)
  (for ([v (in-list order)])
    (define occupied
      (for/set ([n (in-list (bitset-members (vector-ref graph v)))]
                #:when (vector-ref colors n))
        (vector-ref colors n)))
    (define c
      (for/first ([c (in-naturals)] #:unless (set-member? occupied c)) c))
    (vector-set! colors v c)
    (set! max-color (max max-color c)))
  (values colors (add1 max-color)))

(define (extend-function-with-home-slots fn num-home-slots)
  (define old-slots (lir-function-slots fn))
  (define base (vector-length old-slots))
  (define nvregs (lir-function-nvregs fn))
  (define loc (lir-function-loc fn))
  (define home-slots
    (for/vector ([i (in-range num-home-slots)])
      (make-home-slot (+ base i) loc)))
  (define new-slots
    (vector-append old-slots home-slots))
  (define extended
    (lir-function (lir-function-name fn)
                  (lir-function-nparams fn)
                  (lir-function-ret-type fn)
                  nvregs
                  new-slots
                  (lir-function-sret-param? fn)
                  (lir-function-blocks fn)
                  loc))
  (values extended base))

(define (call-clobbered-live-ids fn liveness)
  (define blocks (lir-function-blocks fn))
  (define out (make-hash))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (lir-block-instrs b))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (when (or (lir-call? inst) (lir-call-ptr? inst) (lir-asm? inst))
        (define live (liveness-call-live-bitset liveness bi ii))
        (for ([id (in-list (bitset-members live))])
          (hash-set! out id #t)))))
  (sort (hash-keys out) <))

(define (build-pre-frame-plan fn liveness fn-key)
  (define nvregs (lir-function-nvregs fn))
  (define graph (build-lir-interference fn liveness nvregs))
  (define-values (colors num-colors)
    (color-interference-graph graph nvregs))
  (define-values (extended base)
    (extend-function-with-home-slots fn num-colors))
  (define fl (build-frame-layout extended))
  (define offsets (frame-layout-slot-offsets fl))
  (define home-slot-ids
    (for/vector ([v (in-range nvregs)])
      (+ base (vector-ref colors v))))
  (define home-offsets
    (for/vector ([sid (in-vector home-slot-ids)])
      (vector-ref offsets sid)))
  (define forced (call-clobbered-live-ids fn liveness))
  (pre-frame-plan extended fl base home-slot-ids home-offsets forced fn-key))
