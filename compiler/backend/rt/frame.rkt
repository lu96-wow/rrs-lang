#lang racket/base

;; Explicit byte-offset frame layout for rt raw frames.
;;
;; Frame header (16 bytes):
;;   sfp+0  return address
;;   sfp+8  parent frame segment offset (0 in first frame of a segment)
;;
;; Parameter area starts at offset 16 in source signature order; each source
;; parameter uses its natural size/align (aggregate parameters occupy full
;; size bytes).  The hidden sret pointer (if present) follows source params at
;; 8-byte alignment.  All remaining slots are laid out in dense slot-id order
;; with natural alignment.  Final frame size is 16-byte aligned.

(provide (struct-out frame-slot)
         (struct-out frame-param)
         (struct-out frame-layout)
         build-frame-layout
         frame-slot-offset-of
         frame-source-param-offset
         frame-sret-slot-id
         frame-sret-offset)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt")

(define current-frame-loc (make-parameter #f))

(define (frame-error fmt . args)
  (rt-error 'rt-frame (apply format fmt args)
            (or (current-frame-loc) (origin 'rt-frame 'unknown #f))))

(struct frame-slot (id kind offset size align type name) #:transparent)
(struct frame-param (index slot-id offset width align type kind) #:transparent)
(struct frame-layout
  (name size align header-size slots params slot-offsets sret-slot-id sret-offset)
  #:transparent)

(define (frame-slot-offset-of fl sid)
  (unless (and (exact-nonnegative-integer? sid)
               (< sid (vector-length (frame-layout-slot-offsets fl))))
    (frame-error "slot ~a out of range for function ~a"
           sid (frame-layout-name fl)))
  (vector-ref (frame-layout-slot-offsets fl) sid))

(define (frame-source-param-offset fl index)
  (define params (frame-layout-params fl))
  (unless (and (exact-nonnegative-integer? index)
               (< index (vector-length params)))
    (frame-error "param ~a out of range for function ~a"
           index (frame-layout-name fl)))
  (frame-param-offset (vector-ref params index)))

(define (frame-sret-slot-id fl) (frame-layout-sret-slot-id fl))
(define (frame-sret-offset fl) (frame-layout-sret-offset fl))

(define (align-up* n a)
  (let ([a (max 1 a)])
    (* a (quotient (+ n a -1) a))))

(define (power-of-two? n)
  (and (exact-integer? n) (> n 0) (= (bitwise-and n (sub1 n)) 0)))

(define (build-frame-layout lf)
  (unless (lir-function? lf)
    (frame-error "expected lir-function, got ~s" lf))
  (parameterize ([current-frame-loc
                  (or (lir-function-loc lf)
                      (origin 'rt-frame 'function #f))])
    (build-frame-layout/impl lf)))

(define (build-frame-layout/impl lf)
  (define fname (lir-function-name lf))
  (define slots (lir-function-slots lf))
  (define nslots (vector-length slots))
  (define nparams (lir-function-nparams lf))
  (when (> nparams nslots)
    (frame-error "function ~a has ~a params but only ~a slots"
           fname nparams nslots))
  (define offsets (make-vector nslots #f))
  (define cursor abi-frame-header-bytes)
  (define laid (make-vector nslots #f))

  (define (layout-slot! sid)
    (unless (and (exact-nonnegative-integer? sid) (< sid nslots))
      (frame-error "function ~a invalid slot id ~a" fname sid))
    (when (vector-ref laid sid)
      (frame-error "function ~a slot ~a laid out twice" fname sid))
    (define s (vector-ref slots sid))
    (define size (lir-slot-size s))
    (define align (lir-slot-align s))
    (unless (and (exact-integer? size) (>= size 0))
      (frame-error "function ~a slot ~a invalid size ~s" fname sid size))
    (unless (power-of-two? align)
      (frame-error "function ~a slot ~a invalid align ~s" fname sid align))
    (set! cursor (align-up* cursor align))
    (vector-set! offsets sid cursor)
    (vector-set! laid sid #t)
    (set! cursor (+ cursor size))
    (define offset (vector-ref offsets sid))
    (frame-slot sid (lir-slot-kind s) offset size align
                (lir-slot-type s) (lir-slot-name s)))

  ;; 1. Source parameter area, in source order (slot ids 0..nparams-1).
  (define param-infos
    (for/list ([i (in-range nparams)])
      (define s (vector-ref slots i))
      (unless (eq? (lir-slot-kind s) 'param)
        (frame-error "function ~a slot ~a must be a param slot" fname i))
      (define fs (layout-slot! i))
      (define ty (lir-slot-type s))
      (define kind
        (cond
          [(rt-aggregate-type? ty) 'aggregate]
          [else 'raw]))
      (frame-param i (lir-slot-id s) (frame-slot-offset fs)
                   (lir-slot-size s) (lir-slot-align s) ty kind)))

  ;; 2. Hidden sret slot follows source parameters.
  (define sret-sid #f)
  (define sret-off #f)
  (when (lir-function-sret-param? lf)
    (define cand
      (for/first ([s (in-vector slots)]
                  #:when (eq? (lir-slot-kind s) 'sret))
        s))
    (unless cand
      (frame-error "function ~a aggregate return has no sret slot" fname))
    (set! sret-sid (lir-slot-id cand))
    (define fs (layout-slot! sret-sid))
    (set! sret-off (frame-slot-offset fs)))

  ;; 3. Remaining slots in dense id order.
  (define all-frame-slots
    (for/vector ([sid (in-range nslots)])
      (if (vector-ref laid sid)
          (let ([s (vector-ref slots sid)])
            (frame-slot sid (lir-slot-kind s) (vector-ref offsets sid)
                        (lir-slot-size s) (lir-slot-align s)
                        (lir-slot-type s) (lir-slot-name s)))
          (layout-slot! sid))))

  (define size (align-up* cursor abi-frame-alignment))
  ;; Guard against absurd layouts that cannot be represented as frame sizes.
  (when (> size #x7fffffff)
    (frame-error "function ~a frame size ~a exceeds 31-bit limit" fname size))
  (frame-layout fname size abi-frame-alignment
                abi-frame-header-bytes
                all-frame-slots
                (list->vector param-infos)
                offsets
                sret-sid sret-off))
