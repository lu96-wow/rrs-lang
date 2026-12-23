#lang racket/base

;; Explicit frame slot allocation and slot classes.

(provide (struct-out frame-builder)
         make-frame-builder
         frame-alloc-slot!
         frame-slot-offset
         frame-param-offset
         finish-frame-builder
         frame-desc-from-slot-classes
         frame-desc
         frame-desc?
         frame-desc-size frame-desc-nparams frame-desc-used-slots
         frame-desc-capacity frame-desc-slot-classes
         frame-desc->datum)

(require racket/vector
         "../../abi/api.rkt"
         "metadata.rkt")

(define frame-header-bytes abi-frame-header-bytes)
(define word-bytes riscv64-word-bytes)

(define (frame-slot-offset index)
  (unless (and (exact-nonnegative-integer? index))
    (raise-argument-error 'frame-slot-offset "exact-nonnegative-integer?" index))
  (+ frame-header-bytes (* word-bytes index)))

(define (frame-param-offset index)
  (frame-slot-offset index))

(struct frame-builder
  (nparams capacity next-slot classes)   ; classes is a mutable vector
  #:mutable)

(define (make-frame-builder nparams capacity)
  (unless (and (exact-nonnegative-integer? nparams)
               (exact-nonnegative-integer? capacity)
               (<= nparams capacity))
    (raise-argument-error 'make-frame-builder
                          "nparams <= capacity nonnegative integers"
                          (list nparams capacity)))
  (frame-builder nparams capacity nparams
                 (make-vector capacity 'raw)))

(define (frame-alloc-slot! fb class)
  (unless (frame-builder? fb)
    (raise-argument-error 'frame-alloc-slot! "frame-builder?" fb))
  (unless (abi-slot-class? class)
    (raise-argument-error 'frame-alloc-slot! "abi-slot-class?" class))
  (define idx (frame-builder-next-slot fb))
  (define cap (frame-builder-capacity fb))
  (when (>= idx cap)
    (error 'frame-alloc-slot! "frame slot capacity exhausted (~a)" cap))
  (vector-set! (frame-builder-classes fb) idx class)
  (set-frame-builder-next-slot! fb (add1 idx))
  idx)

(define (finish-frame-builder fb frame-size)
  (unless (frame-builder? fb)
    (raise-argument-error 'finish-frame-builder "frame-builder?" fb))
  (define used (frame-builder-next-slot fb))
  (define cap (frame-builder-capacity fb))
  (define classes (make-vector used 'raw))
  (vector-copy! classes 0 (frame-builder-classes fb) 0 used)
  (frame-desc frame-size
              (frame-builder-nparams fb)
              used
              cap
              classes))

(define (frame-desc-from-slot-classes frame-size nparams slot-classes)
  (unless (and (exact-nonnegative-integer? frame-size)
               (exact-nonnegative-integer? nparams)
               (vector? slot-classes))
    (raise-argument-error 'frame-desc-from-slot-classes
                          "frame-size, nparams, slot-classes"
                          (list frame-size nparams slot-classes)))
  (define used (vector-length slot-classes))
  (when (< used nparams)
    (raise-argument-error 'frame-desc-from-slot-classes
                          "slot-classes covering all parameter slots"
                          (list nparams used)))
  (for ([c (in-vector slot-classes)])
    (unless (abi-slot-class? c)
      (raise-argument-error 'frame-desc-from-slot-classes
                            "abi-slot-class?" c)))
  (frame-desc frame-size nparams used used (vector-copy slot-classes)))
