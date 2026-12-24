#lang racket/base

;; Srt frame layout (scheme 24B frame header).
;;
;; Srt reuses the raw backend's LIR slot record and frame-layout record types
;; from compiler/backend/rt/frame.rkt, but owns its frame header convention:
;;   sfp+0   return_pc
;;   sfp+8   parent_offset
;;   sfp+16  return_gc_info (zero for srt-internal calls)
;; Parameter slots start at offset 24; remaining slots follow in dense slot-id
;; order with natural alignment and the frame size is 16-byte aligned.
;;
;; This lives entirely in compiler-scheme/srt so compiler/ (rt) keeps its raw
;; 16B frame ABI and emit path unchanged.

(provide build-srt-frame-layout
         srt-frame-slot-offset-of
         srt-frame-source-param-offset
         srt-frame-sret-slot-id
         srt-frame-sret-offset)

(require racket/list
         racket/vector
         "../../compiler/abi/api.rkt"
         "../../compiler/common/api.rkt"
         "../../compiler/lang/rt/types.rkt"
         "../../compiler/lang/rt/diagnostic.rkt"
         "../../compiler/backend/rt/frame.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../abi/scheme.rkt")

(define current-srt-frame-loc (make-parameter #f))

(define (srt-frame-error fmt . args)
  (rt-error 'srt-frame (apply format fmt args)
            (or (current-srt-frame-loc) (origin 'srt-frame 'unknown #f))))

(define (align-up* n a)
  (let ([a (max 1 a)])
    (* a (quotient (+ n a -1) a))))

(define (power-of-two? n)
  (and (exact-integer? n) (> n 0) (= (bitwise-and n (sub1 n)) 0)))

(define (srt-frame-slot-offset-of fl sid)
  (unless (and (exact-nonnegative-integer? sid)
               (< sid (vector-length (frame-layout-slot-offsets fl))))
    (srt-frame-error "slot ~a out of range for function ~a"
                     sid (frame-layout-name fl)))
  (vector-ref (frame-layout-slot-offsets fl) sid))

(define (srt-frame-source-param-offset fl index)
  (define params (frame-layout-params fl))
  (unless (and (exact-nonnegative-integer? index)
               (< index (vector-length params)))
    (srt-frame-error "param ~a out of range for function ~a"
                     index (frame-layout-name fl)))
  (frame-param-offset (vector-ref params index)))

(define (srt-frame-sret-slot-id fl) (frame-layout-sret-slot-id fl))
(define (srt-frame-sret-offset fl) (frame-layout-sret-offset fl))

(define (build-srt-frame-layout lf)
  (unless (lir-function? lf)
    (srt-frame-error "expected lir-function, got ~s" lf))
  (parameterize ([current-srt-frame-loc
                  (or (lir-function-loc lf)
                      (origin 'srt-frame 'function #f))])
    (build-srt-frame-layout/impl lf)))

(define (build-srt-frame-layout/impl lf)
  (define fname (lir-function-name lf))
  (define slots (lir-function-slots lf))
  (define nslots (vector-length slots))
  (define nparams (lir-function-nparams lf))
  (when (> nparams nslots)
    (srt-frame-error "function ~a has ~a params but only ~a slots"
                     fname nparams nslots))
  (define header-bytes abi-scheme-frame-header-bytes)
  (define offsets (make-vector nslots #f))
  (define cursor header-bytes)
  (define laid (make-vector nslots #f))

  (define (layout-slot! sid)
    (unless (and (exact-nonnegative-integer? sid) (< sid nslots))
      (srt-frame-error "function ~a invalid slot id ~a" fname sid))
    (when (vector-ref laid sid)
      (srt-frame-error "function ~a slot ~a laid out twice" fname sid))
    (define s (vector-ref slots sid))
    (define size (lir-slot-size s))
    (define align (lir-slot-align s))
    (unless (and (exact-integer? size) (>= size 0))
      (srt-frame-error "function ~a slot ~a invalid size ~s" fname sid size))
    (unless (power-of-two? align)
      (srt-frame-error "function ~a slot ~a invalid align ~s" fname sid align))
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
        (srt-frame-error "function ~a slot ~a must be a param slot" fname i))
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
      (srt-frame-error "function ~a aggregate return has no sret slot" fname))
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
  (when (> size #x7fffffff)
    (srt-frame-error "function ~a frame size ~a exceeds 31-bit limit"
                     fname size))
  (frame-layout fname size abi-frame-alignment
                header-bytes
                all-frame-slots
                (list->vector param-infos)
                offsets
                sret-sid sret-off))
