#lang racket/base

;; Pre-RA frame plan for the srt backend (24B scheme frame header).
;;
;; Original frame slots keep their offsets; one 8-byte home slot per vreg is
;; appended after them.  Call/asm-live values are forced to slots so code size
;; is independent of register allocation.  Relaxation scratch pvregs are
;; register-only and never consume a frame slot.

(provide (struct-out srt-pre-frame-plan)
         build-srt-pre-frame-plan
         srt-pre-frame-home-offset
         srt-pvreg-for-vreg
         srt-vreg-id-of-pvreg)

(require racket/list
         racket/set
         racket/vector
         "../../compiler/common/api.rkt"
         "../../compiler/lang/rt/diagnostic.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../../compiler/backend/rt/frame.rkt"
         "../../compiler/backend/rt/liveness.rkt"
         "../../compiler/backend/rt/analyzer.rkt"
         "../../compiler/backend/rv64-prelayout/ir.rkt"
         "frame.rkt")

(struct srt-pre-frame-plan
  (function
   frame-layout
   original-slot-count
   home-slot-ids
   home-offsets
   forced-slot-ids
   fn-key)
  #:transparent)

(define (srt-pre-frame-home-offset plan vid)
  (vector-ref (srt-pre-frame-plan-home-offsets plan) vid))

(define (srt-pvreg-for-vreg plan vid)
  (pvreg (list 'srt-vreg (srt-pre-frame-plan-fn-key plan) vid)))

(define (srt-vreg-id-of-pvreg pv)
  (define id (pvreg-id pv))
  (and (list? id)
       (= (length id) 3)
       (eq? (first id) 'srt-vreg)
       (let ([vid (third id)])
         (and (exact-nonnegative-integer? vid) vid))))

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
      (lir-slot (+ base i) 'spill 'b64 8 8
                (format "vreg_home~a" i) loc)))
  (define extended
    (lir-function (lir-function-name fn)
                  (lir-function-nparams fn)
                  (lir-function-ret-type fn)
                  nvregs
                  (vector-append old-slots home-slots)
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

(define (build-srt-pre-frame-plan fn liveness fn-key)
  (define nvregs (lir-function-nvregs fn))
  (define graph (build-lir-interference fn liveness nvregs))
  (define-values (colors num-colors)
    (color-interference-graph graph nvregs))
  (define-values (extended base)
    (extend-function-with-home-slots fn num-colors))
  (define fl (build-srt-frame-layout extended))
  (define offsets (frame-layout-slot-offsets fl))
  (define home-slot-ids
    (for/vector ([v (in-range nvregs)])
      (+ base (vector-ref colors v))))
  (define home-offsets
    (for/vector ([sid (in-vector home-slot-ids)])
      (vector-ref offsets sid)))
  (define forced (call-clobbered-live-ids fn liveness))
  (srt-pre-frame-plan extended fl base home-slot-ids home-offsets forced fn-key))
